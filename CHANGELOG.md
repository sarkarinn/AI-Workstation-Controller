# Changelog

## 2026-12-06 (late evening)

- The VMs are now the **Persistent VM** and the **Non-Persistent VM** everywhere (containers `awc-vm-persistent` and `awc-vm-nonpersistent`, the tool value `vm='non-persistent'`, the tool `start_fresh_non_persistent_vm`, `Set-AWCVM.ps1 -VM Non-Persistent`). They were called "keeps files" and "disposable" before this.
- "VM levers" are now "VM functions" (folder `stack/vm/functions`), an expanding list.
- Control panel: fixed the crash when opening "What the assistant is told". A plug no longer asks for repair just because the tool server is restarting (search never needed it). The wiring check takes about 2.5 s instead of 6 s, because the tool server no longer waits for the name of a switched-off VM.

## 2026-12-06 (evening)

- Renamed "sandbox" to "VM" throughout: tools, tray, robot, containers (`awc-vm-keep`, `awc-vm-disposable`), Compose profile `vm`, `Set-AWCVM.ps1` and `stack/vm`.
- VM functions, the first of an expanding list: `clip_video` (any site, a section or the audio), recording for up to an hour (`start_recording`, `recording_status`, `stop_recording`), `read_web_page` and `inspect_website` (a site report for sites you don't trust). The VM browser is Firefox with ads and trackers always blocked and accessibility-friendly settings.
- Internet only for the task: the monitor switches the disposable VM's internet on for a task and off afterwards. Results are checked and marked as downloaded from the internet before they appear in AWC Outputs.
- Tool server v2.0.0: OpenAPI for Open WebUI and MCP for OpenHands from one tool list, plus an activity feed; listens on 127.0.0.1:8765.
- Wiring board (`wiring.json`, `Set-AWCWiring.ps1`): five plugs that can be unplugged and plugged back in, editable instructions for each, and starter prompts in Open WebUI. OpenHands is now connected to the VMs and memory.
- Control panel (`AWC-ControlPanel.ps1`, tray **Open control panel**): Wiring, Live activity and Health tabs.
- Health checks with plain-words fixes (`Test-AWCHealth.ps1`). Fixed SearXNG returning no results by enabling more search engines.
- `Setup-AWC.ps1 -Verify`: a check-only mode for another PC or Windows account.
- Rewrote the README and development guide, and added `docs/HISTORY-2026-12.md`.

## 2026-12-06

- Fixed model hallucinations and sudden stops: Ollama now starts with a 32K context and q8_0 cache. OpenHands profiles use 32K context, 4,096 output tokens, thinking off and a 600 s timeout.
- Added the sandbox and tool server (`stack/`), connected to Open WebUI as **AWC tools**, with memory through Mem0.
- Moved Open WebUI and SearXNG into one Compose stack bound to 127.0.0.1. Ollama now listens on 127.0.0.1 only.
- Tray: Sandbox menu (internet, copy files, reset), Sandbox status row, context size, and a warning when a prompt is cut.
- Added `Setup-AWC.ps1` for repeatable setup, and rotation of the Ollama debug log above 20 MB.
- Removed the broken Memory Review setting that pointed to the archived AI-Lab-Conductor.
- Shortened the documentation; the November history is in `docs/archive/`.

- Two sandboxes: **keeps files** (`awc-sandbox`) and **disposable** (`awc-sandbox-temp`, read-only system, memory-only storage). The assistant picks one per tool call and can wipe the disposable one with `start_fresh_disposable_sandbox`.
- Tray: each sandbox has its own menu with ticks showing whether internet is on, a pop-up confirming each change, and an amber status row when internet is on. The prompt-cut warning now shows beside the robot.
- Added `Update-AWC.ps1` and a **Check for updates** tray item. Open WebUI and SearXNG are pinned by digest in `stack/.env`.
- Archived the QEMU AI-Lab VM: removed from the tray, `config.json` and Docker.
- Removed every model except Qwen 3.5 9B and the memory-search model, freeing 32.8 GB. OpenHands now has one model profile, and Open WebUI starts new chats on Qwen 3.5 9B.
- Sandboxes are off until switched on from the tray, and the robot warns only when the assistant needs one that is off. The disposable one wipes itself in place.
- Clear container names (`awc-chat-openwebui`, `awc-websearch-searxng`, `awc-tool-server`, `awc-sandbox-keep`, `awc-sandbox-disposable`, `awc-memory-*`, `awc-coding-openhands`).
- Docker clean-up (6.7 GB of old images and cache removed) and its VM capped at 8 GB of RAM.

- Sandboxes come with Python data and document libraries (pandas, matplotlib, python-docx, openpyxl, python-pptx, reportlab), pandoc and chess. Files saved in `outputs/` appear in `Documents\AWC Outputs`, the only Windows folder a sandbox can see. The robot shows what the assistant runs in a sandbox, and the tray has **Show sandbox activity** and **Open AWC Outputs folder**. Open WebUI uses native tool calling.

Earlier history: [docs/archive/CHANGELOG-2026-11.md](docs/archive/CHANGELOG-2026-11.md).
