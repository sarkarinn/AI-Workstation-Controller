# AI Workstation Controller

A lightweight **Windows system-tray controller** for a local AI workstation powered by **Ollama**, **Open WebUI**, and **SearXNG**.

> **Status: development beta candidate (3 November 2026).** The tray mascot, live inference activity, and resizable status window have been tested on the development machine. Intermittent tray exits and monitor-process lifecycle issues remain under investigation. This is **not yet a verified stable release**.

## Features

- Start and stop a configured native Windows Ollama server and two **existing** Docker containers (Open WebUI and SearXNG).
- Monitor service health through local HTTP checks.
- Show a Windows notification-area mascot reflecting service state and observed Ollama activity.
- Display a compact, resizable charcoal-grey status window with service indicators, mascot, and controls.
- Show approximate progress during start/stop operations.
- Open Open WebUI in the default browser.

The controller **does not install** Ollama or Docker Desktop, create Docker containers, or start Docker Desktop automatically.

## Requirements

- Windows 10 or 11, with **Windows PowerShell 5.1**.
- A working Ollama executable on Windows and an appropriate local model installation.
- Docker Desktop running, with **pre-created** Open WebUI and SearXNG containers.
- The Docker command available to PowerShell, and the configured container ports published on the host.
- Permission to start/stop the configured services.

This project has been tested on one Windows workstation; installation on a clean second machine has **not** yet been verified.

## Quick start

1. Download or clone this repository into a folder of your choice.
2. Copy **`config.example.json`** to **`config.json`** in that same folder.
3. Edit `config.json` to specify your actual Ollama executable, models directory, Docker container names and published ports. Do **not** commit your `config.json`.
4. Confirm that Docker Desktop is running and both containers already exist. Confirm Ollama can start normally on your computer.
5. Double-click **`Launch-AI-Workstation.vbs`** to launch the controller without a console window. Alternatively, from PowerShell in the project folder:

   ```powershell
   powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File ".\AI-Workstation-Tray.ps1"
   ```

6. Find the mascot in the Windows notification area. Open the status window and use its controls to manage services. Use **Exit controller** to close the tray without intentionally stopping the AI services.

**Note:** The launcher runs a local PowerShell script with a process-scoped execution-policy bypass. Inspect downloaded scripts before running them; do not globally weaken your PowerShell execution policy.

### Configuration example

The repository contains `config.example.json`. After copying it to `config.json`, replace the placeholder paths with paths on **your** computer. The example uses:

```json
{
  "ollama": {
    "executable": "C:\\Path\\To\\Ollama\\ollama.exe",
    "models": "C:\\Path\\To\\Ollama\\models",
    "host": "127.0.0.1",
    "port": 11434
  },
  "docker": {
    "webui_container": "open-webui",
    "searxng_container": "searxng"
  },
  "interface": {
    "webui_port": 3000,
    "searxng_port": 8080
  },
  "monitor": {
    "interval_seconds": 5
  }
}
```

The controller reads `config.json` from its own folder. `127.0.0.1` is a conservative local-only example binding; a Docker/container arrangement that requires cross-host access may need different networking. Binding Ollama to `0.0.0.0` can expose its API to other devices, depending on your firewall and network configuration.

## Project files

| File | Purpose |
|---|---|
| `AI-Workstation-Tray.ps1` | Tray application, status window, controls and mascot |
| `Workstation-Service.ps1` | Service start/stop operations |
| `Workstation-Monitor.ps1` | Health checks and Ollama activity observation |
| `Launch-AI-Workstation.vbs` | Script-relative, hidden-console launcher |
| `config.example.json` | Safe configuration template; copy to `config.json` |
| `icons/` | Twenty mascot `.ico` states |
| `Workstation-Activity.example.json` | Example of the activity JSON contract |
| `DEVELOPMENT.md` | Architecture and engineering notes |
| `CHANGELOG.md` | Milestones, test evidence and known issues |

`config.json`, `Workstation-Status.json`, `Workstation-Activity.json`, and `*.log` are local configuration/runtime files, **not** files to commit. The included `.gitignore` should exclude them.

## How the mascot works

The monitor periodically checks the three service endpoints. Separately, it reads newly written Ollama diagnostic-log lines and publishes a short-lived activity signal:

| Observed Ollama log marker | Mascot activity |
|---|---|
| `llama-server completion request` | Thinking |
| `n_gen =` | Typing |
| `stop processing` | Clear transient activity |

These are **heuristic activity labels**, not access to a model's internal reasoning. A stale or cleared activity signal allows normal service-status icons to take precedence.

The ICO assets include embedded PNG images at several sizes. The larger status-window mascot extracts the embedded PNG rather than relying on a Windows ICO-to-bitmap conversion that rendered incorrectly during development.

## Troubleshooting

- **No tray icon:** Check the notification-area overflow menu; verify `config.json` exists and contains valid paths/ports. Try launching from a visible PowerShell window to see startup errors.
- **Service fails to start:** Confirm Docker Desktop is running, the named containers exist, the configured Ollama executable exists, and the ports are available.
- **Mascot doesn't animate during inference:** Activity depends on the diagnostic output generated by the particular Ollama build and launch mode; it is not guaranteed for every model or logging configuration.
- **PowerShell shows `>>`:** Press `Ctrl+C` to cancel an incomplete pasted command, then paste a complete command.
- **Controller exits unexpectedly:** This has occurred during development. A `System.Management.Automation.PipelineStoppedException` was captured in a Windows Forms timer callback. The root cause has **not** been established. Launching in a separate PowerShell process appeared to work in a short follow-up test, but that is **not** a confirmed fix.
- **Multiple monitors:** Orphaned `Workstation-Monitor.ps1` processes accumulated across older development versions. Ten were targeted for cleanup during investigation. Single-instance enforcement and abnormal-exit cleanup remain future work.

Do not indiscriminately terminate PowerShell processes; inspect their full command lines first.

## Development status and known limitations

**User-tested:** tray Thinking/Typing/Ready changes during actual Open WebUI requests; the grey status window; the corrected mascot rendering; window resizing.

**Still to verify or improve:** long-running stability; timer/pipeline exception handling and diagnostics; monitor ownership and duplicate prevention; full start/stop regression on the latest UI build; clean-machine setup; accessibility and resize edge cases.

This repository is a **source distribution**. It is not currently a compiled `.exe` or a tested one-click installer. Version labels used during development include `v0.8.0-dev` and a `v0.8.1`-style UI iteration; a public release tag should only be assigned when the corresponding code and tests have been checked.

## Contributing and issues

Bug reports should include Windows and PowerShell versions, relevant steps to reproduce, and **redacted** diagnostic output. Do not post private paths, tokens, model prompts or personal data in issues.

See [DEVELOPMENT.md](DEVELOPMENT.md) for implementation details and [CHANGELOG.md](CHANGELOG.md) for the development record.

## Licence

**No licence has been selected yet.** Until a licence is added, public visibility alone does not grant broad rights to reuse, modify or redistribute the code. Review ownership and distribution rights for the mascot artwork and other assets before choosing a licence.
