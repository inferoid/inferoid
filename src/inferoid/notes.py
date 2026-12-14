"""Meeting notes + private brain: installs the Inferoid Mac app and the notes model that fits this Mac.

The app records the call, transcribes it on the Mac, writes the notes with our fine-tuned model, and answers questions
across all saved meetings (its Ask tab), with the model running on the Mac.
"""
from __future__ import annotations

import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from pathlib import Path
from typing import Any

APP_ZIP = "Inferoid.zip"
APP_VERSION = "0.9.3"  # must match apps/notes/Info.plist; tests/test_notes.py checks it
# Default downloads: the app from this repo's GitHub release, the model from Hugging Face (pinned revision).
APP_BASE = f"https://github.com/inferoid/inferoid/releases/download/notes-v{APP_VERSION}"
HF_REPOS = {  # model -> (Hugging Face repo, pinned revision)
    "inferoid-notes-e4b": ("Inferoid/inferoid-notes-e4b", "ad96d9b87a0220a7c97b89e2b6d86207c0b4689d"),
    "inferoid-notes-e2b": ("Inferoid/inferoid-notes-e2b", "3b23ac154774fa26d62a104cce168a033cdce475"),
}
APP_NAME = "Inferoid.app"
OLD_APP_NAMES = ["Inferoid Notes.app"]  # before 0.6.0
PORT = 8090
LLAMA_RELEASE_TAG = "b13171"  # includes Qwen4 PLE conv change (PR #34164) and verified MTP speedups on M4
LLAMA_ARCHIVE = f"llama-{LLAMA_RELEASE_TAG}-bin-macos-arm64.tar.gz"
LLAMA_RELEASE = f"https://github.com/ggml-org/llama.cpp/releases/download/{LLAMA_RELEASE_TAG}"
LLAMA_ARCHIVE_SHA256 = "2aabc6be47f7287c30c734c6af2118a765b8e1db17bde84af3a34c134561d84b"
LLAMA_REPO = "unsloth/gemma-4-E4B-it-GGUF"
LLAMA_REVISION = "bfc15c382204943c3a8fff0c750b94ae2364d7a3"
LLAMA_BASE = "gemma-4-E4B-it-Q4_K_M.gguf"
LLAMA_BASE_URL = f"https://huggingface.co/{LLAMA_REPO}/resolve/{LLAMA_REVISION}"
LLAMA_BASE_SHA256 = "85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87"
# Qwen4 35B-A3B for 24 GB Macs (`--runtime qwen4`, opt-in while it is tested): Unsloth's 2-bit IQ2_M GGUF, pinned.
# Measured on a 24 GB M4: fits idle and during a call, 31 tok/s; a chat question after records already in the prompt
# cache starts in about 0.3 s. Its 11.5 GB per-layer table stays in CPU memory (-ot), and context checkpoints let
# llama-server reuse the records of a hybrid linear-attention model instead of reading them again.
QWEN4_REPO, QWEN4_REVISION = "unsloth/Qwen4-35B-A3B-GGUF", "3260a77d6f04ad2a5b227b1915b6a1d148140fad"
QWEN4_URL = f"https://huggingface.co/{QWEN4_REPO}/resolve/{QWEN4_REVISION}/UD-IQ2_M"
QWEN4_FILES = [  # (file, sha256); llama-server finds part 2 next to part 1
    ("Qwen4-35B-A3B-UD-IQ2_M-00001-of-00002.gguf", "8d1e8959bfc6d8311ddb67caf71b3334fccff0d74550abccf89b92babd1327cd"),
    ("Qwen4-35B-A3B-UD-IQ2_M-00002-of-00002.gguf", "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4"),
]
QWEN4_GB = 26.6
QWEN4_SERVER_ARGS = ["-ot", "per_layer_token_embd=CPU", "-ngl", "999", "-fa", "on", "--jinja",
                     "--ctx-checkpoints", "8", "--checkpoint-min-step", "1024", "--cache-ram", "0",
                     "--no-context-shift", "--reasoning", "off",
                     "--spec-type", "draft-mtp", "--spec-draft-n-max", "6", "--spec-draft-p-min", "0.65",
                     "--lora-init-without-apply"]
# (model, minimum RAM GB, download GB, what to expect). Measured on 23 held-out calls, judged by two independent models.
MODELS = [
    ("inferoid-notes-e4b", 16, 3.9, "our best notes model: about as few mistakes as a frontier cloud model, ~40 s per call on a 24 GB M4"),
    ("inferoid-notes-e2b", 8, 2.5, "lighter model for 8 GB Macs: twice as fast, but about twice the mistakes of the E4B"),
]
MIN_RAM = MODELS[-1][1]
INKLING_MIN_RAM = 24  # same as brain.MIN_RAM_GB (brain imports this module)


def home() -> Path:
    return Path(os.environ.get("INFEROID_NOTES_HOME", Path.home() / "inferoid-notes"))


def pick(memory: dict[str, float]) -> tuple[str, int, float, str] | None:
    """The notes model for this much memory, or None under 8 GB."""
    ram = memory.get("ram_gb", 0.0)
    return next((m for m in MODELS if ram >= m[1] - 0.5), None)


COMPARE_URL = "https://github.com/inferoid/inferoid/blob/main/docs/models.md"


def free_disk_gb(path: Path) -> float:
    path.mkdir(parents=True, exist_ok=True)
    return shutil.disk_usage(path).free / 1e9


def inkling_tier(memory: dict[str, float]) -> bool:
    """24 GB+ Macs run one model for notes and chat: Qwen4 by default, Inkling 2 Mini with --runtime inkling
    (INFEROID_NOTES_GEMMA=1 keeps Gemma)."""
    return memory.get("ram_gb", 0.0) >= INKLING_MIN_RAM - 0.5 and not os.environ.get("INFEROID_NOTES_GEMMA")


def fit_line(memory: dict[str, float]) -> str:
    """One line for the setup menu: what notes would install on this machine."""
    if platform.system() != "Darwin" and not os.environ.get("INFEROID_NOTES_ANY_OS"):
        return "Mac only for now"
    if inkling_tier(memory):
        return (f"qwen4-35b-a3b ({QWEN4_GB:.1f} GB download): one model for notes and chat "
                "(or Inkling 2 Mini: inferoid add notes --runtime inkling)")
    m = pick(memory)
    if not m:
        return f"needs {MIN_RAM} GB of memory"
    return f"{m[0]} ({m[2]:.1f} GB download)"


def source(cfg: dict[str, Any] | None = None) -> str:
    """Override for where the app and model tars come from: a folder or an https:// base URL. Empty = the defaults
    (GitHub release + Hugging Face)."""
    return os.environ.get("INFEROID_NOTES_SOURCE") or (cfg or {}).get("notes_source", "")


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def fetch(src: str, name: str, dest: Path, attempts: int = 6) -> Path:
    """Copy `name` from a folder, or download it from a base URL, into `dest` (skips a file already there).
    Downloads survive a dropped or stalled connection: up to `attempts` tries, each resuming from the bytes already in
    the `.part` file (HTTP Range), so a timeout halfway through a 4.6 GB file does not start it over."""
    dest.mkdir(parents=True, exist_ok=True)
    target = dest / name
    if target.exists():
        return target
    tmp = target.with_suffix(target.suffix + ".part")
    if not src.startswith(("http://", "https://")):
        shutil.copyfile(Path(src).expanduser() / name, tmp)
        tmp.rename(target)
        return target
    url = src.rstrip("/") + "/" + name
    for attempt in range(attempts):
        have = tmp.stat().st_size if tmp.exists() else 0
        req = urllib.request.Request(url, headers={"Range": f"bytes={have}-"} if have else {})
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                if have and getattr(resp, "status", 200) != 206:   # server ignored Range: start over
                    have = 0
                total = have + int(resp.headers.get("Content-Length") or 0)
                done, shown = have, -1
                with tmp.open("ab" if have else "wb") as f:
                    while block := resp.read(1 << 20):
                        f.write(block)
                        done += len(block)
                        if total > (5 << 20) and sys.stderr.isatty() and (pct := done * 100 // total) != shown:
                            shown = pct
                            sys.stderr.write(f"\r    {done / 1e6:.0f} of {total / 1e6:.0f} MB ({pct}%)")
                if shown >= 0:
                    sys.stderr.write("\n")
                if total > have and done < total:   # the server closed early without an error
                    raise ConnectionError(f"{name}: got {done} of {total} bytes")
            break
        except urllib.error.HTTPError as exc:
            if exc.code == 416 and have:   # Range past the end: the .part file is already complete
                break
            if exc.code < 500 or attempt == attempts - 1:
                raise
        except OSError:                    # timeouts, resets, DNS hiccups
            if attempt == attempts - 1:
                raise
        if sys.stderr.isatty():
            sys.stderr.write(f"\n    connection dropped; resuming ({attempt + 2} of {attempts})\n")
        time.sleep(min(30, 2 ** attempt))
    tmp.rename(target)
    return target


def _sums(src: str, dest: Path, fetcher: Callable[[str, str, Path], Path]) -> dict[str, str]:
    try:
        text = fetcher(src, "SHA256SUMS", dest).read_text()
    except (OSError, ValueError):
        return {}
    return {parts[1].lstrip("*"): parts[0] for parts in (line.split() for line in text.splitlines()) if len(parts) == 2}


def _python() -> str:
    for name in ("python3.12", "python3.13", "python3.11", "python3"):
        exe = shutil.which(name)
        if exe:
            out = subprocess.run([exe, "-c", "import sys; print(sys.version_info >= (3, 10))"], check=False, capture_output=True, text=True).stdout
            if out.strip() == "True":
                return exe
    return ""


def _app_sum(fetcher: Callable[[str, str, Path], Path], dest: Path) -> dict[str, str]:
    """The release publishes Inferoid.zip.sha256 next to the zip."""
    text = fetcher(APP_BASE, APP_ZIP + ".sha256", dest).read_text().split()
    return {APP_ZIP: text[0]} if text else {}


def _checked_fetch(src: str, name: str, dest: Path, expected: str,
                   fetcher: Callable[[str, str, Path], Path]) -> Path:
    path = fetcher(src, name, dest)
    if _sha256(path) != expected:
        path.unlink(missing_ok=True)
        raise ValueError(f"{name} did not match its checksum")
    return path


def _llama_server(archive: Path, root: Path) -> Path:
    llama_root = root / "llama"
    existing = next(llama_root.glob("*/llama-server"), None) if llama_root.exists() else None
    if existing and existing.is_file():
        return existing
    llama_root.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive) as tar:
        tar.extractall(llama_root, filter="data")
    server = next(llama_root.glob("*/llama-server"), None)
    if not server or not server.is_file():
        raise ValueError(f"{archive.name} did not contain llama-server")
    return server


def config_path() -> Path:
    return home() / "notes.json"


def installed() -> dict[str, Any] | None:
    try:
        return json.loads(config_path().read_text())
    except (OSError, ValueError):
        return None


def install(memory: dict[str, float], out: Callable[[str], None] = print, cfg: dict[str, Any] | None = None,
            fetcher: Callable[[str, str, Path], Path] = fetch, run: Callable[[list[str]], int] | None = None,
            apps_dir: Path | None = None, python: str | None = None, runtime: str = "mlx") -> int:
    """Download and install the app and the notes model. Returns 0 on success."""
    run = run or (lambda cmd: subprocess.call(cmd))
    if runtime not in {"mlx", "llama", "qwen4", "inkling"}:
        out("Runtime must be mlx, llama, qwen4 or inkling.")
        return 2
    if runtime == "inkling":   # Inkling 2 Mini on g13, the 24 GB+ alternative to Qwen4
        if not inkling_tier(memory):
            out("Inkling 2 Mini needs a Mac with at least 24 GB of memory.")
            return 1
        runtime = "mlx"
    elif runtime == "mlx" and inkling_tier(memory):   # 24 GB+ default: Qwen4
        runtime = "qwen4"
    qwen4 = runtime == "qwen4"
    if qwen4:
        runtime = "llama"
        if memory.get("ram_gb", 0.0) < 23.5:
            out("Qwen4 needs a Mac with at least 24 GB of memory.")
            return 1
    if platform.system() != "Darwin" and not os.environ.get("INFEROID_NOTES_ANY_OS"):
        out("The Inferoid app is a Mac app (Apple silicon). Windows and Linux are not supported yet.")
        return 1
    choice = pick(memory)
    if runtime == "llama" and memory.get("ram_gb", 0.0) < 15.5:
        out("The llama runtime needs at least 16 GB of memory for Gemma 4 E4B.")
        return 1
    if not choice:
        out(f"The Inferoid app needs at least {MIN_RAM} GB of memory; this machine has {memory.get('ram_gb', 0):.0f} GB.")
        return 1
    model, _, size, why = choice
    inkling = runtime == "mlx" and inkling_tier(memory)
    if inkling:
        model, size, why = ("inkling-2-mini", 13.0, "one model for notes and chat; on 23 held-out calls its notes had fewer "
                            "mistakes than our Gemma notes model (60 vs 67), and chat starts answering in about half a second")
    if runtime == "llama":
        model, size, why = "gemma-4-E4B-it-Q4_K_M", 5.0, "one Gemma 4 E4B GGUF base model with per-skill LoRA adapters"
    if qwen4:
        model, size, why = "qwen4-35b-a3b-iq2m", QWEN4_GB, "Qwen4 35B-A3B (2-bit) for notes and chat"
    src = source(cfg)
    root = home()
    downloads = root / "downloads"
    model_dir = root / model
    out(f"\nInstalling the Inferoid app with {model} ({size:.1f} GB): {why}.")
    try:
        if src:
            sums = _sums(src, downloads, fetcher)
            names = (APP_ZIP,) if runtime == "llama" or inkling else (APP_ZIP, f"{model}.tar")
        else:
            sums = _app_sum(fetcher, downloads)
            names = (APP_ZIP,)
        files = {}
        for name in names:
            out(f"  Downloading {name}…")
            files[name] = fetcher(src or APP_BASE, name, downloads)
            if name in sums and _sha256(files[name]) != sums[name]:
                files[name].unlink()
                out(f"  {name} did not match its checksum; deleted. Run the install again.")
                return 1
    except (OSError, ValueError) as exc:
        out(f"Download failed ({exc}). Check your connection and run: inferoid add notes")
        return 1

    if runtime == "mlx" and not inkling and src and not (model_dir / "config.json").exists():
        out("  Unpacking the model…")
        with tarfile.open(files[f"{model}.tar"]) as tar:
            tar.extractall(root, filter="data")

    venv = root / "venv"
    py = venv / "bin" / "python"
    if inkling:
        from . import brain
        if not brain.install_model(out, fetcher, run):
            return 1
    elif runtime == "llama":
        out(f"  Installing llama-server and the {'Qwen4 35B-A3B' if qwen4 else 'Gemma 4 E4B'} base…")
        if qwen4:
            have = [(root / model / name).stat().st_size if (root / model / name).exists() else 0 for name, _ in QWEN4_FILES]
            need_gb = QWEN4_GB - sum(have) / 1e9 + 1.0
            free_gb = free_disk_gb(root)
            if free_gb < need_gb:
                out(f"Not enough disk space: Qwen4 needs {need_gb:.0f} GB free, this Mac has {free_gb:.0f} GB. Free some space "
                    "and run: inferoid add notes (the download resumes where it stopped)")
                return 1
        try:
            archive = _checked_fetch(LLAMA_RELEASE, LLAMA_ARCHIVE, downloads, LLAMA_ARCHIVE_SHA256, fetcher)
            server = _llama_server(archive, root)
            if qwen4:
                parts = [_checked_fetch(QWEN4_URL, name, root / model, sha, fetcher) for name, sha in QWEN4_FILES]
                base = parts[0]
            else:
                base = _checked_fetch(LLAMA_BASE_URL, LLAMA_BASE, root / "llama", LLAMA_BASE_SHA256, fetcher)
        except (OSError, ValueError) as exc:
            out(f"Download failed ({exc}). Check your connection and run: inferoid add notes --runtime "
                f"{'qwen4' if qwen4 else 'llama'}")
            return 1
    elif not py.exists():
        uv = None if python else shutil.which("uv")
        out("  Installing the model server (mlx-lm). This takes 1-2 minutes…")
        if uv:  # uv brings its own Python: no Homebrew or system Python needed (macOS ships 3.9)
            ok = run([uv, "venv", "--python", "3.12", str(venv)]) == 0 and \
                run([uv, "pip", "install", "--python", str(py), "mlx-lm"]) == 0
        else:
            base = python or _python()
            if not base:
                out("Python 3.10 or newer is needed for the model server. Install uv (curl -LsSf https://astral.sh/uv/install.sh | sh) "
                    "or Python (brew install python@3.12), then run: inferoid add notes")
                return 1
            ok = run([base, "-m", "venv", str(venv)]) == 0 and run(
                [str(py), "-m", "pip", "install", "--disable-pip-version-check", "--progress-bar", "on", "mlx-lm"]) == 0
        if not ok:
            out(f"Installing mlx-lm failed. Try: {py} -m pip install mlx-lm")
            return 1
        if not (venv / "bin" / "python").exists() and uv:
            out(f"The model server environment was not created in {venv}.")
            return 1

    if runtime == "mlx" and not inkling and not (model_dir / "config.json").exists():
        repo, rev = HF_REPOS[model]
        out(f"  Downloading the model from Hugging Face ({repo})…")
        code = f"from huggingface_hub import snapshot_download; snapshot_download({repo!r}, revision={rev!r}, local_dir={str(model_dir)!r})"
        if run([str(py), "-c", code]) != 0:
            out(f"Downloading {repo} failed. Check your connection and run: inferoid add notes")
            return 1
    if runtime == "mlx" and not inkling and not (model_dir / "config.json").exists():
        out(f"  The model download did not contain {model}/config.json.")
        return 1

    apps = apps_dir or Path("/Applications")
    if not os.access(apps, os.W_OK):
        apps = Path.home() / "Applications"
        apps.mkdir(exist_ok=True)
    out(f"  Installing the app in {apps}…")
    for old in OLD_APP_NAMES:
        shutil.rmtree(apps / old, ignore_errors=True)
    if run(["ditto", "-x", "-k", str(files[APP_ZIP]), str(apps)]) != 0:
        out("Unzipping the app failed.")
        return 1

    if inkling:
        installed_config = {"runtime": "inkling", "model": model, "app": str(apps / APP_NAME)}
    elif runtime == "llama":
        installed_config = {"runtime": "llama", "server": str(server), "base": str(base), "port": PORT,
                            "adapters": [], "model": model, "app": str(apps / APP_NAME)}
        if qwen4:
            installed_config |= {"server_args": QWEN4_SERVER_ARGS, "reasoning_effort": "off", "display": "Qwen4 35B-A3B"}
            from . import brain
            if brain.config_path().exists():   # an Inkling brain.json would keep chat on Inkling
                brain.config_path().replace(brain.config_path().with_name("brain.json.inkling"))
    else:
        installed_config = {"model": model, "model_dir": str(model_dir), "python": str(py), "port": PORT,
                            "app": str(apps / APP_NAME)}
    config_path().write_text(json.dumps(installed_config, indent=2) + "\n")
    out(f"\nThe Inferoid app is installed ({apps / APP_NAME}).")
    out("  Open it, click Start meeting, and allow Microphone and System Audio Recording when macOS asks.")
    out("  The notes model starts by itself when a meeting starts and stops after 10 idle minutes.")
    out("  Ask tab: search all your meetings or ask a question; answers cite the meeting.")
    out("  Your meetings, notes and chats are kept in an encrypted vault on this Mac.")
    if qwen4:
        out("  Model: Qwen4 35B-A3B (Alibaba, Apache-2.0). Prefer a US-made model? Inkling 2 Mini (Thinking Machines):")
        out(f"  inferoid add notes --runtime inkling. Compare the two: {COMPARE_URL}")
    return 0


def uninstall(out: Callable[[str], None] = print, run: Callable[[list[str]], int] | None = None,
              apps_dirs: list[Path] | None = None, kill: Callable[[int, int], None] = os.kill) -> int:
    """Remove the app, the notes model, its Python env and settings. Saved meetings (the vault) stay."""
    import signal

    def quiet(cmd: list[str]) -> int:
        return subprocess.call(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    run = run or quiet
    try:
        kill(int((home() / "server.pid").read_text().strip()), signal.SIGTERM)
        out("  Stopped the notes model.")
    except (OSError, ValueError):
        pass
    run(["pkill", "-x", "InferoidNotes"])
    for apps in apps_dirs or [Path("/Applications"), Path.home() / "Applications"]:
        for name in [APP_NAME, *OLD_APP_NAMES]:
            app = apps / name
            if app.exists():
                shutil.rmtree(app, ignore_errors=True)
                out(f"  Removed {app}")
    if home().exists():
        shutil.rmtree(home(), ignore_errors=True)
        out(f"  Removed {home()} (notes model, model server, settings)")
    run(["defaults", "delete", "ai.inferoid.notes"])
    for service in ("Microphone", "AudioCapture", "ScreenCapture"):
        run(["tccutil", "reset", service, "ai.inferoid.notes"])
    out("  Reset its Microphone and System Audio permissions.")
    out("  Your saved meetings stay in the encrypted vault (~/Library/Application Support/Inferoid Notes Vault.sparsebundle);"
        " reinstall to open them, or delete it to remove them.")
    return 0
