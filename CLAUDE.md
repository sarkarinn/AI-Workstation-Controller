# CLAUDE.md

Guidance for Claude (and other coding agents) working in this repository. This repository is **public**: keep personal details, machine names, keys and private paths out of every file and commit.

## What AWC is

AI Workstation Controller: a Windows tray app (Windows PowerShell 5.1) that runs a private, local AI assistant. llama.cpp's llama-server, behind llama-swap (Windows, 127.0.0.1:11435, OpenAI-style API), runs the model; Open WebUI, SearXNG, the AWC tool server, two Linux "VMs" and optional modules run in Docker Desktop. Accessibility first: everything must be usable without code once installed, and every user-facing text is plain English.

Read `README.md` (users), `docs/DEVELOPMENT.md` (how it fits together, maturity table, next steps) and `docs/HISTORY-2026-12.md` (decisions and why) before changing behaviour.

## Layout

| Path | What |
|---|---|
| `AI-Workstation-Tray.ps1`, `Initialize-AI-Workstation.ps1`, `Launch-AI-Workstation.vbs` | Tray robot and launcher |
| `AWC-ControlPanel.ps1` | The one window: Status (a Start / Stop button per row), Wiring, Live activity, Toolbox, Health, Modules, Work orders |
| `Workstation-Service.ps1`, `Workstation-Monitor.ps1` | Start/stop, internet leases for VM tasks, Mark-of-the-Web on outputs |
| `Setup-AWC.cmd` / `Setup-AWC.ps1` | Install and repair; `-Verify` changes nothing |
| `Set-AWCWiring.ps1` + `wiring.json` + `stack/wiring/` | The plug board: pushes tools, prompts and limits into Open WebUI and OpenHands |
| `Set-AWCModule.ps1` + `modules/*.json` | Module manifests (install, detect, health, wires, `run` for Windows programs) |
| `Set-AWCVM.ps1`, `stack/vm/` | VM image, toolbox (`stack/vm/toolbox.txt`, the owner's list) and VM functions (`stack/vm/functions/`) |
| `stack/tools/server.py` | Tool server: OpenAPI for Open WebUI, MCP for OpenHands, image door |
| `stack/llama/` | Model engine: `Install-LlamaCpp.ps1` (pinned llama.cpp, llama-swap and models) and `llama-swap.yaml` (model settings) |
| `stack/memory/`, `stack/openhands/`, `stack/image/` | Mem0, OpenHands and Image maker recipes |
| `AWC-WorkOrders.ps1`, `harness/workorder.py`, `runtime/workorders/` | Work orders: the planning AI plans a small job, the local model builds it on a read-only view of a project (any program, not only Godot), a check decides, the owner approves. Briefs per project in `runtime/workorders/briefs/` (private, not committed) |
| `harness/` | Reliability harness: Godot tasks run many times against any OpenAI-style model and graded by headless Godot in Docker |
| `Test-AWCHealth.ps1`, `Update-AWC.ps1`, `Backup-AWC.ps1` | Health checks and fixes, pinned-digest updates with rollback, restic backups |
| `AWC-WindowsActions.ps1` | Windows actions, each behind an Allow / Deny window |

Never committed (Git-ignored): `config.json`, `stack/secrets/`, `runtime/`, `stack/memory/mem0-src/`, `stack/image/{bin,models}`, `stack/llama/{bin,models}`, `tools/restic/`.

## Commands

```powershell
.\Setup-AWC.cmd -Verify                         # check-only
.\Test-AWCHealth.ps1                            # health; -Json, -Full (model uses a tool), -Fix <id>
.\Set-AWCWiring.ps1 -Action Status|Apply|Repair|Test -Plug <wire>
.\Set-AWCModule.ps1 -Action List|Install|StartPrograms|StopPrograms -Id <module>
.\Set-AWCVM.ps1 -Action Rebuild                 # rebuild the VM image from the toolbox list
.\Backup-AWC.ps1 -Action Backup|List|Check|Restore
docker compose -f stack\compose.yaml --profile vm build
docker build -t awc-harness-godot:1.0 harness\godot   # once, for the harness
python -I harness\run.py --runs 20                  # reliability harness (see harness/README.md)
```

After editing PowerShell, check it parses: `[System.Management.Automation.Language.Parser]::ParseFile(...)`. After editing Python: `python -m py_compile` (and delete the `__pycache__` it leaves). A change to `stack/tools` or `stack/vm` only takes effect after rebuilding that image.

## Rules

- **Names are fixed:** "Persistent VM" and "Non-Persistent VM" (containers `awc-vm-persistent`, `awc-vm-nonpersistent`; tool value `vm='persistent'|'non-persistent'`), and "VM functions". Never "sandbox", "keeps files", "disposable" or "levers".
- **Keep containers, volumes and images.** Do not delete or prune any Docker container, volume, image or build cache without the owner's explicit yes, and back up live data first (`webui.before-*.db`, `*.before-awc-wiring`, `backups/`).
- **Never commit or push without the owner's explicit yes.** Before every push, scan the commits that will go up for keys, tokens, passwords, emails and personal paths.
- **No model identifiers** of the coding assistant in files or commit messages.
- **Secrets:** never print, log or copy `config.json` or `stack/secrets`. Do not mint Open WebUI tokens; change its settings through its database, with a backup first. Do not decrypt OpenHands secrets.
- **The graphics card is 8 GB.** Only `qwen3.5:9b` (Q4_K_M, chat, 32K context, q8_0 cache, vision projector kept on the CPU so every layer fits on the card) and `all-minilm:22m` (Mem0 embeddings, on the CPU) are kept; do not add other models unless asked. A larger context is slower. The Image maker has llama-swap unload the model first, so never make a picture while an OpenHands task runs.
- **No hidden heavy background work.** GPU-heavy tests (OpenHands runs, picture making) only when the task calls for them; other GPU jobs on the PC are started and stopped by the owner only.
- **Windows actions always ask first.** Never press Allow on the owner's behalf, and never sign in as another Windows user.
- **Pin and check downloads:** versions by tag, revision or digest, with SHA-256 checks (see `Install-ImageMaker.ps1`, `Backup-AWC.ps1`, `stack/.env`).
- **Fresh-PC reproducibility:** any change made on the running PC must also be in the repo and recreated by setup, a module install or the wiring. Setup must work from a GitHub ZIP with no Git installed.

## Conventions

- Windows PowerShell 5.1: no `&&`, `??` or ternaries. Run native tools that write to stderr (Docker) with `$ErrorActionPreference = 'Continue'` and check the exit code.
- Pipe text to native programs as UTF-8 without a BOM; decode with `utf-8-sig` in Python.
- Pass booleans to `-File` scripts as `'true'`/`'false'`, and long text through a temp file.
- Everything listens on 127.0.0.1 only.
- Mark maturity honestly in `docs/DEVELOPMENT.md` (Prototype / Functional / Validated, with the evidence) and record decisions in `docs/HISTORY-*.md`. Add a dated entry to `CHANGELOG.md` for user-visible changes.
