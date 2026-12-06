import hashlib
import io
import json
import tarfile
from pathlib import Path

from inferoid import models, notes, setup


def _source(tmp_path, model="inferoid-notes-e4b", bad_sum=False):
    src = tmp_path / "src"
    src.mkdir()
    (src / notes.APP_ZIP).write_bytes(b"zip")
    with tarfile.open(src / f"{model}.tar", "w") as tar:
        data = b"{}"
        info = tarfile.TarInfo(f"{model}/config.json")
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
    sums = {n: hashlib.sha256((src / n).read_bytes()).hexdigest() for n in (notes.APP_ZIP, f"{model}.tar")}
    if bad_sum:
        sums[notes.APP_ZIP] = "0" * 64
    (src / "SHA256SUMS").write_text("".join(f"{h}  {n}\n" for n, h in sums.items()))
    return src


def _env(tmp_path, monkeypatch):
    monkeypatch.setenv("INFEROID_NOTES_HOME", str(tmp_path / "home"))
    monkeypatch.setenv("INFEROID_NOTES_ANY_OS", "1")


def _llama_source(tmp_path):
    src = tmp_path / "llama-src"
    src.mkdir()
    (src / notes.APP_ZIP).write_bytes(b"zip")
    archive = src / notes.LLAMA_ARCHIVE
    with tarfile.open(archive, "w") as tar:
        data = b"#!/bin/sh\n"
        info = tarfile.TarInfo(f"llama-{notes.LLAMA_RELEASE_TAG}/llama-server")
        info.size = len(data)
        info.mode = 0o755
        tar.addfile(info, io.BytesIO(data))
    (src / notes.LLAMA_BASE).write_bytes(b"gguf")
    (src / "SHA256SUMS").write_text(hashlib.sha256(b"zip").hexdigest() + "  Inferoid.zip\n")
    return src


def test_pick_by_memory():
    assert notes.pick({"ram_gb": 24})[0] == "inferoid-notes-e4b"
    assert notes.pick({"ram_gb": 16})[0] == "inferoid-notes-e4b"
    assert notes.pick({"ram_gb": 8})[0] == "inferoid-notes-e2b"
    assert notes.pick({"ram_gb": 4}) is None


def test_install_from_folder(tmp_path, monkeypatch):
    _env(tmp_path, monkeypatch)
    monkeypatch.setenv("INFEROID_NOTES_SOURCE", str(_source(tmp_path)))
    cmds, lines = [], []
    rc = notes.install({"ram_gb": 16}, lines.append, run=lambda c: cmds.append(c) or 0, apps_dir=tmp_path, python="/usr/bin/python3")
    assert rc == 0, lines
    cfg = notes.installed()
    assert cfg["model"] == "inferoid-notes-e4b" and cfg["port"] == 8090
    assert (tmp_path / "home" / "inferoid-notes-e4b" / "config.json").exists()
    assert any(c[:2] == ["ditto", "-x"] for c in cmds) and any("mlx-lm" in c for c in cmds)


def test_install_rejects_bad_checksum_and_missing_source(tmp_path, monkeypatch):
    _env(tmp_path, monkeypatch)
    lines = []
    monkeypatch.setenv("INFEROID_NOTES_SOURCE", str(_source(tmp_path, bad_sum=True)))
    assert notes.install({"ram_gb": 16}, lines.append, run=lambda c: 0, apps_dir=tmp_path) == 1
    assert "checksum" in lines[-1]
    assert notes.install({"ram_gb": 4}, lines.append) == 1 and "at least 8 GB" in lines[-1]


def test_install_default_pulls_release_app_and_hf_model(tmp_path, monkeypatch):
    _env(tmp_path, monkeypatch)
    monkeypatch.delenv("INFEROID_NOTES_SOURCE", raising=False)
    rel = tmp_path / "release"
    rel.mkdir()
    (rel / notes.APP_ZIP).write_bytes(b"zip")
    (rel / (notes.APP_ZIP + ".sha256")).write_text(hashlib.sha256(b"zip").hexdigest() + "  Inferoid.zip\n")
    urls = []

    def fetcher(src, name, dest):
        urls.append(src)
        return notes.fetch(str(rel), name, dest)

    def run(cmd):
        if "snapshot_download" in " ".join(cmd):
            assert "Inferoid/inferoid-notes-e2b" in cmd[-1]
            d = tmp_path / "home" / "inferoid-notes-e2b"
            d.mkdir(parents=True)
            (d / "config.json").write_text("{}")
        return 0

    lines = []
    assert notes.install({"ram_gb": 8}, lines.append, fetcher=fetcher, run=run, apps_dir=tmp_path, python="/usr/bin/python3") == 0, lines
    assert set(urls) == {notes.APP_BASE} and notes.installed()["model"] == "inferoid-notes-e2b"
    assert any("Hugging Face" in x for x in lines)


def test_install_llama_pins_server_and_base(tmp_path, monkeypatch):
    _env(tmp_path, monkeypatch)
    src = _llama_source(tmp_path)
    monkeypatch.setenv("INFEROID_NOTES_SOURCE", str(src))
    monkeypatch.setattr(notes, "LLAMA_ARCHIVE_SHA256", hashlib.sha256((src / notes.LLAMA_ARCHIVE).read_bytes()).hexdigest())
    monkeypatch.setattr(notes, "LLAMA_BASE_SHA256", hashlib.sha256((src / notes.LLAMA_BASE).read_bytes()).hexdigest())
    cmds = []

    def fetcher(source, name, dest):
        return notes.fetch(str(src), name, dest)

    assert notes.install({"ram_gb": 16}, lambda _: None, fetcher=fetcher, run=lambda cmd: cmds.append(cmd) or 0,
                         apps_dir=tmp_path, runtime="llama") == 0
    cfg = notes.installed()
    assert cfg["runtime"] == "llama" and cfg["port"] == 8090 and cfg["adapters"] == []
    assert cfg["server"].endswith(f"/llama-{notes.LLAMA_RELEASE_TAG}/llama-server") and cfg["base"].endswith(notes.LLAMA_BASE)
    assert not any("mlx-lm" in part for cmd in cmds for part in cmd)


def test_install_qwen4_writes_its_server_flags(tmp_path, monkeypatch):
    _env(tmp_path, monkeypatch)
    src = _llama_source(tmp_path)
    for name, _ in notes.QWEN4_FILES:
        (src / name).write_bytes(name.encode())
    monkeypatch.setenv("INFEROID_NOTES_SOURCE", str(src))
    monkeypatch.setattr(notes, "LLAMA_ARCHIVE_SHA256", hashlib.sha256((src / notes.LLAMA_ARCHIVE).read_bytes()).hexdigest())
    monkeypatch.setattr(notes, "QWEN4_FILES", [(n, hashlib.sha256(n.encode()).hexdigest()) for n, _ in notes.QWEN4_FILES])
    monkeypatch.setattr(notes, "free_disk_gb", lambda path: 5.0)

    def fetcher(source, name, dest):
        return notes.fetch(str(src), name, dest)

    lines = []
    assert notes.install({"ram_gb": 16}, lines.append, fetcher=fetcher, run=lambda cmd: 0, apps_dir=tmp_path,
                         runtime="qwen4") == 1 and "24 GB" in lines[-1]
    assert notes.install({"ram_gb": 24}, lines.append, fetcher=fetcher, run=lambda cmd: 0, apps_dir=tmp_path,
                         runtime="qwen4") == 1 and "disk space" in lines[-1]   # the disk-full case seen on a real Mac
    monkeypatch.setattr(notes, "free_disk_gb", lambda path: 100.0)
    from inferoid import brain
    brain.config_path().parent.mkdir(parents=True, exist_ok=True)
    brain.config_path().write_text("{}")   # an earlier Inkling install
    lines.clear()
    assert notes.install({"ram_gb": 24}, lines.append, fetcher=fetcher, run=lambda cmd: 0, apps_dir=tmp_path) == 0  # 24 GB default
    assert any(notes.COMPARE_URL in x for x in lines) and not brain.config_path().exists()
    cfg = notes.installed()
    assert cfg["runtime"] == "llama" and cfg["base"].endswith(notes.QWEN4_FILES[0][0])
    assert (Path(cfg["base"]).parent / notes.QWEN4_FILES[1][0]).exists()
    assert cfg["server_args"][:2] == ["-ot", "per_layer_token_embd=CPU"] and cfg["reasoning_effort"] == "off"


def test_cli_accepts_llama_runtime():
    from inferoid.cli import build_parser

    args = build_parser().parse_args(["add", "notes", "--runtime", "llama"])
    assert args.runtime == "llama"


def _setup_env(tmp_path, monkeypatch, ram=24.0):
    monkeypatch.setenv("INFEROID_HOME", str(tmp_path / "ihome"))
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path / "dotclaude"))
    monkeypatch.setenv("OLLAMA_CONTEXT_LENGTH", "65536")
    monkeypatch.setattr(setup, "machine_memory", lambda: {"ram_gb": ram, "wired_limit_gb": 0.0})
    monkeypatch.setattr(setup.shutil, "which", lambda name: "/usr/bin/" + name)
    monkeypatch.setattr(setup, "_ollama_models", lambda: set())


def test_setup_notes_only_skips_the_coding_steps(tmp_path, monkeypatch):
    _setup_env(tmp_path, monkeypatch, ram=8.0)
    called, lines = [], []
    rc = setup.run(tmp_path, answers={"workload": "1"}, out=lines.append,
                   notes_installer=lambda mem, out: called.append(mem["ram_gb"]) or 0)
    text = "\n".join(lines)
    assert rc == 0 and called == [8.0]
    assert "Which coding agent" not in text and "add a coding model" in text
    assert "under 24 GB" in text  # the coding option says what this 8 GB machine can do


def test_setup_notes_and_coding(tmp_path, monkeypatch):
    _setup_env(tmp_path, monkeypatch)
    called, lines = [], []
    rc = setup.run(tmp_path / "proj", answers={"workload": "2,1,3", "report": "n"}, out=lines.append, pull=lambda m: 0,
                   claude_version=lambda: "2.1.322", bin_dir=tmp_path / "bin", sandbox_checker=lambda: "verified",
                   notes_installer=lambda mem, out: called.append(1) or 0)
    text = "\n".join(lines)
    assert rc == 0 and called == [1]
    assert "run one at a time" in text and "Music is coming soon" in text
    assert "Inferoid app installed" in text and "Which coding agent" in text


def test_models_status_and_unload(tmp_path, monkeypatch):
    monkeypatch.setenv("INFEROID_NOTES_HOME", str(tmp_path))
    (tmp_path / "notes.json").write_text(json.dumps({"model": "inferoid-notes-e4b"}))
    (tmp_path / "server.pid").write_text("4242")

    def get(url):
        if url.endswith("/api/tags"):
            return {"models": [{"name": "ornith:20b", "size": 11e9}]}
        if url.endswith("/api/ps"):
            return {"models": [{"name": "ornith:20b", "size_vram": 12e9}]}
        return {"data": []}  # notes server answers

    text = "\n".join(models.status({"ram_gb": 24.0, "wired_limit_gb": 0.0}, get))
    assert "inferoid-notes-e4b" in text and "ornith:20b" in text and "Over budget" in text  # 6 + 12 GB > 16 GB
    posted, killed = [], []
    done = models.unload(get, post=lambda url, body: posted.append(body), kill=lambda pid, sig: killed.append(pid))
    assert posted == [{"model": "ornith:20b", "keep_alive": 0}] and killed == [4242]
    assert "stopped the notes model" in done and not (tmp_path / "server.pid").exists()


def test_catalog_jobs_and_add(tmp_path, monkeypatch):
    from inferoid import catalog
    _env(tmp_path, monkeypatch)
    assert list(catalog.JOBS) == setup.USES and "notes" in catalog.JOBS
    text = "\n".join(catalog.listing({"ram_gb": 8.0}))
    assert "inferoid-notes-e2b" in text and "coming soon" in text
    lines = []
    assert catalog.add("music", {"ram_gb": 24}, lines.append) == 1 and "coming soon" in lines[-1]
    assert catalog.add("coding", {"ram_gb": 24}, lines.append) == 1 and "inferoid setup" in lines[-1]
    assert catalog.add("nope", {"ram_gb": 24}, lines.append) == 2
    monkeypatch.setattr(notes, "install", lambda mem, out: 7)
    assert catalog.add("notes", {"ram_gb": 24}, lines.append) == 7  # routed to the notes installer


def test_remove_and_uninstall(tmp_path, monkeypatch):
    from inferoid import catalog, uninstall
    _env(tmp_path, monkeypatch)
    monkeypatch.setenv("INFEROID_HOME", str(tmp_path / "ihome"))
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path / "dotclaude"))
    (tmp_path / "ihome").mkdir()
    home = tmp_path / "home"
    home.mkdir()
    (home / "notes.json").write_text("{}")
    apps = tmp_path / "apps"
    (apps / notes.APP_NAME).mkdir(parents=True)
    ran, lines = [], []
    assert notes.uninstall(lines.append, run=lambda c: ran.append(c) or 0, apps_dirs=[apps]) == 0
    assert not home.exists() and not (apps / notes.APP_NAME).exists()
    assert ["defaults", "delete", "ai.inferoid.notes"] in ran and any(c[:2] == ["tccutil", "reset"] for c in ran)
    assert catalog.remove("music", lines.append) == 2
    monkeypatch.setattr(notes, "uninstall", lambda out: 0)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "claude-local").write_text("")
    assert uninstall.run(ask=lambda q: "n", out=lines.append) == 1
    assert uninstall.run(yes=True, out=lines.append, bin_dir=bin_dir) == 0
    assert not (tmp_path / "ihome").exists() and not (bin_dir / "claude-local").exists()
    assert "uv tool uninstall inferoid" in "\n".join(lines)


def test_setup_offers_coding_after_notes(tmp_path, monkeypatch):
    _setup_env(tmp_path, monkeypatch, ram=24.0)
    monkeypatch.setenv("INFEROID_NOTES_ANY_OS", "1")
    called, lines = [], []
    rc = setup.run(tmp_path, answers={"workload": "1", "add_coding": "n"}, out=lines.append,
                   notes_installer=lambda mem, out: called.append(1) or 0)
    text = "\n".join(lines)
    assert rc == 0 and called == [1] and "You're all set" in text and "Which coding agent" not in text
    assert setup.fitting_uses({"ram_gb": 24.0}) == ["notes", "coding"] and setup.fitting_uses({"ram_gb": 8.0}) == ["notes"]


def test_install_uses_uv_python_when_available(tmp_path, monkeypatch):
    _env(tmp_path, monkeypatch)
    monkeypatch.setenv("INFEROID_NOTES_SOURCE", str(_source(tmp_path)))
    monkeypatch.setattr(notes.shutil, "which", lambda name: "/opt/uv" if name == "uv" else None)
    cmds = []

    def run(cmd):
        cmds.append(cmd)
        if cmd[:2] == ["/opt/uv", "venv"]:
            (tmp_path / "home" / "venv" / "bin").mkdir(parents=True)
            (tmp_path / "home" / "venv" / "bin" / "python").write_text("")
        return 0

    assert notes.install({"ram_gb": 16}, lambda s: None, run=run, apps_dir=tmp_path) == 0
    assert cmds[0][:4] == ["/opt/uv", "venv", "--python", "3.12"] and cmds[1][:3] == ["/opt/uv", "pip", "install"]


def _brain_pack(tmp_path):
    import hashlib as h
    from inferoid import brain
    src = tmp_path / "pack"
    src.mkdir()
    sums = {}
    for name in brain.PACK_FILES:
        (src / name).write_bytes(name.encode())
        sums[name] = h.sha256(name.encode()).hexdigest()
    return src, sums


def test_brain_install_writes_config_for_the_app(tmp_path, monkeypatch):
    from inferoid import brain
    _env(tmp_path, monkeypatch)
    notes.home().mkdir(parents=True)
    notes.config_path().write_text("{}")
    src, sums = _brain_pack(tmp_path)
    monkeypatch.setattr(brain, "PACK_FILES", sums)
    monkeypatch.setattr(brain.shutil, "which", lambda name: "/usr/bin/uv" if name == "uv" else None)
    cmds, lines = [], []

    def run(cmd):
        cmds.append(cmd)
        if cmd[1] == "venv":
            g13 = brain.root() / "g13-venv" / "bin" / "g13"
            g13.parent.mkdir(parents=True, exist_ok=True)
            g13.write_text("#!/bin/sh\n")
        return 0

    rc = brain.install({"ram_gb": 24}, lines.append, fetcher=lambda _src, name, dest: notes.fetch(str(src), name, dest), run=run)
    assert rc == 0, lines
    cfg = brain.installed()
    assert cfg["runtime"] == "g13" and cfg["port"] == brain.PORT
    assert cfg["g13"].endswith("g13-venv/bin/g13")
    assert all((brain.root() / "inkling-g13-q3-bf16" / n).exists() for n in sums)
    assert any("g13 @ git+https://gitlab.com/karulab/g13-engine.git@c91c0180" in " ".join(c) for c in cmds)
    assert cfg["revision"] == brain.PACK_REVISION

    # A newer model version: files whose checksum changed are downloaded again, unchanged ones stay.
    stale = brain.root() / "inkling-g13-q3-bf16" / next(iter(sums))
    stale.write_text("old model bytes")
    rc = brain.install({"ram_gb": 24}, lines.append, fetcher=lambda _src, name, dest: notes.fetch(str(src), name, dest), run=run)
    assert rc == 0, lines
    assert notes._sha256(stale) == sums[stale.name]


def test_brain_install_refuses_small_macs_and_bad_downloads(tmp_path, monkeypatch):
    from inferoid import brain
    _env(tmp_path, monkeypatch)
    lines = []
    assert brain.install({"ram_gb": 16}, lines.append) == 1
    assert "at least 24 GB" in lines[-1]
    notes.home().mkdir(parents=True)
    notes.config_path().write_text("{}")
    src, sums = _brain_pack(tmp_path)
    sums["config.json"] = "0" * 64
    monkeypatch.setattr(brain, "PACK_FILES", sums)
    g13 = brain.root() / "g13-venv" / "bin" / "g13"
    g13.parent.mkdir(parents=True)
    g13.write_text("")
    rc = brain.install({"ram_gb": 32}, lines.append, fetcher=lambda _src, name, dest: notes.fetch(str(src), name, dest), run=lambda c: 0)
    assert rc == 1 and "checksum" in lines[-1]
    assert brain.installed() is None


def test_brain_uninstall_keeps_the_notes_app(tmp_path, monkeypatch):
    from inferoid import brain
    _env(tmp_path, monkeypatch)
    (brain.root() / "inkling-g13-q3-bf16").mkdir(parents=True)
    brain.config_path().write_text("{}")
    notes.config_path().write_text("{}")
    assert brain.uninstall(lambda _: None, kill=lambda *_: None) == 0
    assert not brain.root().exists() and brain.installed() is None and notes.installed() == {}


def test_install_24gb_macs_can_choose_inkling_as_their_one_model(tmp_path, monkeypatch):
    from inferoid import brain
    _env(tmp_path, monkeypatch)
    assert notes.fit_line({"ram_gb": 24}).startswith("qwen4-35b-a3b") and "--runtime inkling" in notes.fit_line({"ram_gb": 24})
    assert notes.fit_line({"ram_gb": 16}).startswith("inferoid-notes-e4b")
    src, sums = _brain_pack(tmp_path)
    monkeypatch.setattr(brain, "PACK_FILES", sums)
    monkeypatch.setattr(brain.shutil, "which", lambda name: "/usr/bin/uv" if name == "uv" else None)
    app = tmp_path / "app-src"
    app.mkdir()
    (app / notes.APP_ZIP).write_bytes(b"zip")
    (app / "SHA256SUMS").write_text(hashlib.sha256(b"zip").hexdigest() + "  Inferoid.zip\n")
    monkeypatch.setenv("INFEROID_NOTES_SOURCE", str(app))
    cmds, lines = [], []

    def run(cmd):
        cmds.append(cmd)
        if cmd[1] == "venv":
            g13 = brain.root() / "g13-venv" / "bin" / "g13"
            g13.parent.mkdir(parents=True, exist_ok=True)
            g13.write_text("")
        return 0

    def fetcher(src_, name, dest):
        return notes.fetch(str(src if name in sums else app), name, dest)

    assert notes.install({"ram_gb": 16}, lines.append, fetcher=fetcher, run=run, apps_dir=tmp_path, runtime="inkling") == 1
    rc = notes.install({"ram_gb": 24}, lines.append, fetcher=fetcher, run=run, apps_dir=tmp_path, runtime="inkling")
    assert rc == 0, lines
    assert notes.installed()["runtime"] == "inkling" and brain.installed()["runtime"] == "g13"
    assert not any("mlx-lm" in " ".join(c) for c in cmds)  # no Gemma notes model or its server on this tier
    assert not (notes.home() / "inferoid-notes-e4b").exists()
    monkeypatch.setenv("INFEROID_NOTES_GEMMA", "1")
    assert notes.fit_line({"ram_gb": 24}).startswith("inferoid-notes-e4b")


def test_fetch_resumes_a_dropped_download(tmp_path, monkeypatch):
    """A connection that dies halfway is retried with a Range request and the file finishes from where it stopped."""
    import http.server
    import threading

    body = bytes(range(256)) * 4096          # 1 MiB
    seen = []

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            rng = self.headers.get("Range")
            seen.append(rng)
            start = int(rng.split("=")[1].rstrip("-")) if rng else 0
            part = body[start:]
            self.send_response(206 if rng else 200)
            self.send_header("Content-Length", str(len(part)))
            self.end_headers()
            if len(seen) == 1:                  # first try: send 300 KB, then drop the connection
                self.wfile.write(part[:300_000])
                self.wfile.flush()
                self.connection.shutdown(2)
                return
            self.wfile.write(part)

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    monkeypatch.setattr(notes.time, "sleep", lambda s: None)
    try:
        path = notes.fetch(f"http://127.0.0.1:{srv.server_port}", "w.bin", tmp_path)
    finally:
        srv.shutdown()
    assert path.read_bytes() == body
    assert seen[0] is None and seen[1] == "bytes=300000-"
    assert not (tmp_path / "w.bin.part").exists()


def test_cli_installs_the_app_version_in_the_repo():
    """`inferoid add notes` downloads notes-v<APP_VERSION>: it must be the version this repo's app is released as."""
    import plistlib
    from pathlib import Path

    plist = Path(__file__).resolve().parents[1] / "apps" / "notes" / "Info.plist"
    assert notes.APP_VERSION == plistlib.loads(plist.read_bytes())["CFBundleShortVersionString"]
