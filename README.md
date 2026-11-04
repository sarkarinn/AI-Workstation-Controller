# AI Workstation Controller

A lightweight **Windows system-tray controller** for a local AI workstation powered by **Ollama**, **Open WebUI**, and **SearXNG**.

[**Download the portable Windows beta**](https://github.com/sarkarinn/AI-Workstation-Controller/releases/download/v0.8.2-beta.1/AI-Workstation-Controller-v0.8.2-beta.1.zip) · [Release notes](https://github.com/sarkarinn/AI-Workstation-Controller/releases/tag/v0.8.2-beta.1) · [Quick Start](#quick-start)

**Current release:** v0.8.2 Beta 1. Unzip the controller and launch it after setting up the prerequisites below. The launcher detects standard installations and saves settings automatically. On the development workstation, the beta passed a live Open WebUI model request, service stop, and clean controller exit. A separate [Windows CI test](https://github.com/sarkarinn/AI-Workstation-Controller/actions/runs/41824701176) passed with simulated dependencies.

## Project direction

AI Workstation Controller is the Windows tray app for an existing Ollama, Open WebUI, and SearXNG setup. The broader goal is a modular workstation where local AI can do practical work in its own environment.

- **AI Workstation Controller (AWC)** starts, stops, and monitors the existing services. The portable Windows beta is the current release.
- **AI Capability Compiler (ACC)** is a separate prototype for previewing capability installation and reuse. Its long-term aim is a small catalogue of optional capabilities with a clear preview before making changes.
- **AI-Lab** is an Ubuntu virtual machine delivered through Docker Compose and QEMU. It gives an agent a separate place to run tools, edit files, and test changes while Ollama supplies inference on the host.
- **AI-Lab-Conductor** is the planned job coordinator. The goal is to submit work from Open WebUI, start the designated lab in the background, and return progress, approval requests, and results to chat.

### What the AI-Lab pilot proved

On a Windows 10 Docker Desktop system without KVM acceleration, Compose booted a full Ubuntu guest. A small tool runner inside Ubuntu used Windows-hosted Ollama to fix a Python exercise and run its original test. After replacing the outer container, the saved files had identical hashes and the test passed again. This was a headless coding pilot. Open WebUI job integration, a general guest agent, and desktop performance are still to be demonstrated.

### What's next

- **Lab lifecycle:** Persistent labs keep their work between sessions. Disposable labs start from a clean profile and discard their working data when closed. Users should be able to inspect the lab and explicitly export files before closing it.
- **Tool profiles:** Start with a small coding profile and add Docker workloads, desktop tools, or research capabilities as separate profiles when there is a concrete task to test.
- **Persistent Learning & Research:** Store selected findings and evidence in a searchable journal that survives rebuilding the VM. The user should be able to review, correct, and delete entries. Independent research, voice, and game interaction are longer-term experiments.

These sibling projects are separate from the portable controller beta described below.

## Features

- Start and stop a configured native Windows Ollama server and two **existing** Docker containers (Open WebUI and SearXNG).
- Monitor service health through local HTTP checks.
- Show a Windows notification-area mascot reflecting service state and observed Ollama activity.
- Display a compact, resizable charcoal-grey status window with service indicators, mascot, and controls.
- Show approximate progress during start/stop operations.
- Open Open WebUI in the default browser.

The controller **does not install** Ollama or Docker Desktop, create Docker containers, or start Docker Desktop automatically.

## Before you start

You need Windows 10 or 11 and Windows PowerShell 5.1. The current beta manages an existing AI stack. Set up these components first:

1. Install [Ollama for Windows](https://docs.ollama.com/windows) and download a model you want to use.
2. Install and start [Docker Desktop for Windows](https://docs.docker.com/desktop/setup/install/windows-install/).
3. Create an [Open WebUI container](https://docs.openwebui.com/getting-started/quick-start/) using its Docker instructions for Ollama running on the Windows host. Name the container open-webui and publish container port 8080 to a fixed host port such as 3000.
4. Create a [SearXNG container](https://docs.searxng.org/admin/installation-docker.html). Name the container searxng and publish container port 8080 to a fixed host port such as 8080.

If your containers already use those names, the launcher detects their published host ports. This beta has been tested on one Windows workstation. A clean-machine install is still unverified.

## Quick start

1. Download or clone this repository into a folder of your choice.
2. With Docker Desktop running, double-click **Launch-AI-Workstation.vbs**. On first launch, the controller finds Ollama and checks the existing open-webui and searxng containers. If Ollama is installed in a custom location, browse to ollama.exe when prompted.
3. Open **Status** from the robot icon in the Windows notification area and select **Start**.

The controller saves the detected settings automatically. It uses the published host port for 8080/tcp on each container and the default Ollama model folder unless OLLAMA_MODELS is set. For custom container names or other advanced settings, use the configuration template. An existing config.json takes precedence.

Use **Exit controller** to close the tray while leaving the services running. Use **Stop** to stop the configured services. Keep your local config.json private.

If Open WebUI cannot reach Ollama, check the host-to-container connection in the Open WebUI setup guide. Changing Ollama's bind address from loopback to all interfaces can expose its API to other devices, depending on your firewall and network configuration.

The launcher uses a PowerShell execution-policy bypass for that process only. If startup fails, see the troubleshooting section below for a visible PowerShell launch.


## Project files

| File | Purpose |
|---|---|
| `AI-Workstation-Tray.ps1` | Tray application, status window, controls and mascot |
| `Workstation-Service.ps1` | Service start/stop operations |
| `Workstation-Monitor.ps1` | Health checks and Ollama activity observation |
| `Launch-AI-Workstation.vbs` | Script-relative, hidden-console launcher |
| `config.example.json` | Optional configuration template for advanced settings; copy to `config.json` |
| `icons/` | Twenty mascot `.ico` states |
| `Workstation-Activity.example.json` | Example of the activity JSON contract |
| `DEVELOPMENT.md` | Architecture and engineering notes |
| `CHANGELOG.md` | Milestones, test evidence and known issues |

The controller creates runtime/ beside the launcher for status and activity snapshots, service and tray logs, and Ollama output. Keep generated files and your local config.json private.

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

- **No tray icon:** Check the notification-area overflow menu; verify `config.json` exists and contains valid paths/ports. From the project folder, run `powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File ".\AI-Workstation-Tray.ps1"` in PowerShell to see startup errors.
- **Service fails to start:** Confirm Docker Desktop is running, the named containers exist, the configured Ollama executable exists, and the ports are available.
- **Mascot doesn't animate during inference:** Activity depends on the diagnostic output generated by the particular Ollama build and launch mode; it is not guaranteed for every model or logging configuration.
- **PowerShell shows `>>`:** Press `Ctrl+C` to cancel an incomplete pasted command, then paste a complete command.
- **Controller exits unexpectedly:** This has occurred during development. A `System.Management.Automation.PipelineStoppedException` was captured in a Windows Forms timer callback. The root cause has **not** been established. Launching in a separate PowerShell process appeared to work in a short follow-up test, but that is **not** a confirmed fix.
- **Multiple monitors:** Orphaned `Workstation-Monitor.ps1` processes accumulated across older development versions. Ten were targeted for cleanup during investigation. Single-instance enforcement and abnormal-exit cleanup remain future work.

Do not indiscriminately terminate PowerShell processes; inspect their full command lines first.

## Development status and known limitations

**User-tested:** tray Thinking/Typing/Ready changes during actual Open WebUI requests; the grey status window; the corrected mascot rendering; window resizing.

**Still to verify or improve:** long-running stability, the historical timer/pipeline exception, clean-machine setup, and accessibility and resize edge cases. The current beta passed a live service smoke test on the development workstation.

This repository is a **source distribution**. It is not currently a compiled `.exe` or a tested one-click installer. The current downloadable release is `v0.8.2-beta.1`.

## Contributing and issues

Bug reports should include Windows and PowerShell versions, relevant steps to reproduce, and **redacted** diagnostic output. Do not post private paths, tokens, model prompts or personal data in issues.

See [DEVELOPMENT.md](DEVELOPMENT.md) for implementation details and [CHANGELOG.md](CHANGELOG.md) for the development record.

## Licence

The AI Workstation Controller source code, documentation, mascot artwork and icons are licensed under the [GNU General Public License, version 3 only](LICENSE) (GPL-3.0-only).
