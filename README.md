# Inferoid

**Meeting notes and a private assistant, written by an AI model that runs on your Mac.**

Inferoid records your calls, writes the notes when you hang up (summary, decisions, action items, open questions) and answers questions across all your past meetings, citing the meeting. The model runs on your Mac, inside a macOS sandbox with no internet access. Optional web search (off by default) sends only the search words

Measured on a 24 GB M4 Mac mini: notes are ready **23–52 s** after a 6–41 minute meeting, and chat's first word comes in **0.6–7.4 s** (20 questions over 8 meeting records).

Free, open source (AGPL-3.0). The app is signed and notarized by Apple.

## Install (Mac with Apple silicon)

Paste this into Terminal:

```sh
curl -LsSf https://astral.sh/uv/install.sh | sh     # uv: Astral's Python installer (skip if you have it)
export PATH="$HOME/.local/bin:$PATH"
uv tool install https://github.com/inferoid/inferoid/archive/refs/heads/main.zip
inferoid setup
```

`inferoid setup` checks your Mac's memory, shows what it will download and asks before it does. It installs the Inferoid app (from this repo's [releases](https://github.com/inferoid/inferoid/releases), checksum-verified) and the model that fits your Mac:

| Your Mac | Model | Download |
|---|---|---|
| 24 GB and up | **Qwen4 35B-A3B**, 2-bit (Alibaba, Apache-2.0). Prefer a US-made model? `inferoid add notes --runtime inkling` installs **Inkling 2 Mini** (Thinking Machines). [Compare the two](docs/models.md) | 26.6 GB |
| 16 GB | [inferoid-notes-e4b](https://huggingface.co/Inferoid/inferoid-notes-e4b): on 23 held-out synthetic business calls, 3.0 mistakes per call (Claude Opus 5.5: 3.2) | 3.9 GB |
| 8 GB | [inferoid-notes-e2b](https://huggingface.co/Inferoid/inferoid-notes-e2b): about twice as fast, about twice the mistakes | 2.5 GB |

Then open **Inferoid** from Applications. It lives in the menu bar.

## Where your data goes

- **Meetings, notes and chats** are kept in an AES-256 encrypted disk image on your Mac. Its key is in your Mac's Keychain.
- **The model** runs in a macOS sandbox that blocks connections to the internet and to other local servers.
- **The app goes online** to check GitHub for updates and, only if you turn it on, to search the web from chat. Web search is off by default.
- **No telemetry.** Read the code to check: [apps/notes](apps/notes) is the Mac app, [src/inferoid](src/inferoid) the installer.

## Screenshots

![Orbit: the people in your life, by how close they are](docs/screenshots/orbit.png)

| | |
|---|---|
| ![Projects: chats and files around one project](docs/screenshots/projects.png) | ![Routines: scheduled prompts like a morning brief](docs/screenshots/routines.png) |
| **Projects:** instructions, files and chats for one piece of work. | **Routines:** a morning brief and weekly reflection, run on your Mac. |
| ![Library: books saved by link, with covers](docs/screenshots/library-books.png) | ![Library: media, movies and videos](docs/screenshots/library-media.png) |
| **Library:** paste a link to a book, article or video; the assistant learns what you read and watch. | **Media:** movies, shows, YouTube, podcasts and talks in one place. |

## Everyday commands

```sh
inferoid models               # what is installed and loaded
inferoid add notes            # reinstall or switch the notes model
inferoid remove notes         # remove the app and model (your meetings stay)
inferoid uninstall            # remove everything inferoid installed (your meetings stay)
```

The app starts its model only when a meeting or a question needs it and stops it after 10 idle minutes.

## Also in this repo

- **[Coding with a local model](docs/coding.md):** keep going in Claude Code or Codex when you hit your limit (macOS, Linux, Windows through WSL2).
- **[Usage report](docs/usage-report.md):** where your Claude limit goes, and what a local model could take over.

Not in this repo: how we train the models (training data, recipes, evaluation sets) and the business edition. The models are free to download; each follows its base model's license.

## Development

```sh
pytest
ruff check .
```

Tests use synthetic fixture logs created in the test suite. Real session contents must never be copied into this repository.

## License

[GNU Affero General Public License v3.0](LICENSE).
