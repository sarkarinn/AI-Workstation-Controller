# AI Workstation Controller

A lightweight **Windows system-tray controller** for a local AI workstation powered by **Ollama**, **Open WebUI**, and **SearXNG**.

[**Download the portable Windows beta**](https://github.com/sarkarinn/AI-Workstation-Controller/releases/download/v0.8.2-beta.1/AI-Workstation-Controller-v0.8.2-beta.1.zip) · [Release notes](https://github.com/sarkarinn/AI-Workstation-Controller/releases/tag/v0.8.2-beta.1) · [Quick Start](#quick-start)

**Current release:** v0.8.2 Beta 1. Unzip the controller and launch it after setting up the prerequisites below. The launcher detects standard installations and saves settings automatically. On the development workstation, the beta passed a live Open WebUI model request, service stop, and clean controller exit. A separate [Windows CI test](https://github.com/sarkarinn/AI-Workstation-Controller/actions/runs/41824701176) passed with simulated dependencies.

## Project direction

The portable Windows controller manages Ollama, Open WebUI, and SearXNG. The wider project is building an optional workspace where a local AI can do useful work, keep results, and draw on relevant past experience.

- **AI Workstation Controller (AWC)** manages the existing workstation services. The portable Windows beta is the current release.
- **AI Capability Compiler (ACC)** is an archived installer-preview prototype.
- **AI-Lab** gives the agent an Ubuntu VM launched through Docker Compose and QEMU. Persistent labs keep their disk. Disposable labs discard their working disk when closed, and selected exports can survive outside it.
- **AI-Lab-Conductor** starts the lab, runs a bounded job, and returns the test output and diff. An isolated Open WebUI test showed that one chat request can start a powered-off lab and receive the real result in the original reply.

### Local coding agent pilot

[OpenHands](https://github.com/OpenHands/OpenHands) is being evaluated as an optional coding agent. In a Docker scratch workspace on Windows, OpenHands Canvas used Qwen 3.5 9B through Windows-hosted Ollama to fix two small Python bugs. Both fixes passed independently rerun tests. In the second trial, the agent reproduced the failure, edited the code, reran the original tests, and reported completion. The first trial passed its tests before reaching its iteration limit.

The pilot used OpenHands' terminal and file editor. Larger repository tasks, workspace recovery after container replacement, and AWC integration are still unverified. The portable beta continues to ship the controller, and AI-Lab-Conductor remains the path tested for starting and running jobs in the Ubuntu VM.

### Persistent Learning & Research

The preferred memory engine is [self-hosted Mem0](https://github.com/mem0ai/mem0), evaluated in a separate Docker container using local Ollama embeddings. The pilot stored a reviewed lesson, retrieved it in a later Ubuntu job, and verified that the job cited it and passed its test. An opt-in Open WebUI test also started a powered-off lab, recalled the lesson, and reported the passing result in one chat request. An ordinary job still passed with memory offline. A stopped-container backup restored successfully, and a readable JSON export preserved the lesson and its evidence.

The Conductor controls which project memories reach a job. Mem0 stores and searches them outside the VM, and Ollama uses a small selection as context. The standalone custom journal prototype is archived. Automatic capture, storage and retention controls, and wider deployment remain roadmap work. These experiments are separate from the portable controller beta.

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
