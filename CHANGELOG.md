# Changelog

## 2026-12-15

- **Work orders** (new **Work orders** tab, `harness/workorder.py`): a planning AI of your choice plans a small job, the local model builds it, a check decides, and the owner approves the change. The tab shows a scorecard, each project's brief (searchable), exactly what the model was given, a fill gauge worked out before the order runs (how much of the model's 32K memory the order uses, and the most it may use before it is blocked), and the result beside the order: the proposed change, the check's output and every step. Works for any project in Git, not only Godot: each project has its own brief, and a check can be a Godot script, a Python script or any command in a container. The project is only read; a passed change waits as a proposed change until the owner approves it. Each part of the gauge has its own colour, a legend and a tooltip; orders show when they were written and finished; finished orders can be archived by month and still count in the scorecard; **Copy for AI** copies a short report of a failed order to paste into your planning AI's chat (nothing is sent by itself); **How it works** explains the whole cycle.

## 2026-12-14

- **llama.cpp replaces Ollama.** The model now runs in llama.cpp's llama-server (CUDA 12 build), started on demand by llama-swap on port 11435 with an OpenAI-style API. It writes about 33% faster on the GTX 1080 (29 against 22 tokens a second) because every layer now fits on the card, with the picture reader kept on the processor. Setup downloads it with the model, all pinned and checked by SHA-256 (`stack/llama/Install-LlamaCpp.ps1`). Open WebUI, OpenHands, Mem0, the tool server, the health checks and the tray all use it; an existing install is moved over by **Repair** on the Wiring tab. Ollama is no longer needed.
- **Reliability harness** (`harness/`): runs Godot tasks many times against any OpenAI-style model, local or cloud, under the same rules, tools and limits, grades each run with a hidden headless-Godot test and reports the pass rate with a 95% range. First result for Qwen 3.5 9B (20 runs each): Godot 3 to 4 port 20/20, question about a scene 19/20, bug fix 17/20, building a feature from a spec 3/20.
- **Start or stop one part at a time:** every row on the **Status** tab has its own **Start** / **Stop** button. Stopping the model row frees the graphics card and leaves the rest running.

## 2026-12-07

- **One window.** The control panel opens as one window with tabs (Status, Wiring, Live activity, Toolbox, Health, Modules); double-clicking the robot opens it, and closing it only hides it.
- **Modules.** Optional parts are now one small file each in `modules/` (`Set-AWCModule.ps1`, the **Modules** tab with an **Install** button). A new module appears on the Wiring board with its wires by itself. Modules can be Compose services or Windows programs that start and stop with AWC.
- **Voice (module):** Kokoro reads answers aloud and Open WebUI's own faster-whisper turns speech into text, both on the processor.
- **Documents (module):** Docling reads PDF, Word, Excel and PowerPoint files added to a chat, keeping tables and headings.
- **Image maker (module):** stable-diffusion.cpp with Z-Image Turbo, behind Open WebUI's **Image** button. Qwen steps out of the graphics card while a picture is drawn (about 77 s at 1024×1024) and comes back on the next message. Downloads are pinned and checked by SHA-256.
- **Pictures in chat:** Qwen 3.5 9B can now read images added to a chat.
- **Windows actions:** the assistant can look at the screen, open a program, read and write files in allowed folders and use the clipboard, each behind an **Allow / Deny** window that says no by itself after 2 minutes.
- **browse_web_page:** the VM's Firefox can click, type, press keys and scroll like a person, up to 10 steps.
- **uBlock Origin** is in every VM Firefox as standard, baked into the image so it survives rebuilds. `inspect_website` still runs without it.
- **Toolbox search:** **Add a program...** finds a program by name or a few words.
- **OpenHands long tasks:** reports were not being written because the prompt filled the whole 32K window and the answer was cut off mid tool call. OpenHands now knows the window (28,672 in, 4,096 out), condenses its history at 20,000 tokens, and has a short working rule added to its instructions.
- **Backups** (`Backup-AWC.ps1`): encrypted restic snapshots of chats, memories, OpenHands, the Persistent VM, AWC Outputs, settings and keys to H:\AWC Backups at each start and before updates, keeping 7 daily, 4 weekly and 6 monthly. Shown on the Health tab.
- **AWC owns its recipes:** Mem0 now runs from `stack/memory` (no longer from the old AI-Lab folder, with all memories kept), and OpenHands has a recipe for a fresh PC (`stack/openhands/compose.yaml`). The old AI-Lab folder can now be archived.
- **Sharper robot and a darker, tidier window:** new tray icons drawn at 256 px, dark tabs, buttons and list headers.

## 2026-12-06 (late night)

- **The toolbox is your list.** `stack/vm/toolbox.txt` lists every program in the VMs; the control panel's new **Toolbox** tab shows it, edits it and rebuilds the VMs from it (`Set-AWCVM.ps1 -Action Rebuild`). `awc-tools` in a VM prints the same list.
- **Added:** LibreOffice (Writer, Calc, Impress, run headless), GIMP, Kdenlive and melt, OBS Studio, Flameshot (the Linux stand-in for ShareX, which is Windows-only) and a virtual screen (`xvfb-run`) for programs with windows.
- **The Non-Persistent VM switches itself off when a task is finished:** about 5 minutes after the task's last step, instead of 10. A VM you switched on yourself stays on.
- **Wire colours mean one thing:** health only (green working, amber needs repair, red last test failed, grey not known yet, dashed pulled out). Built-in wires get a padlock instead of being blue, so they no longer turn from blue to green after a test. The board has a legend.
- Checked: VM internet goes through Windows, so it uses the VPN (same public address as Windows).

## 2026-12-06 (night)

- **Wiring board.** The Wiring tab is now a board. Each part of AWC is a box, and each link between two parts is a wire. Only links that make sense exist: a dashed wire can be plugged in by dragging from one box to the other, and pairs with no wire cannot be joined. Clicking a wire shows what it does, **Test this wire** checks it live from inside the app (`Set-AWCWiring.ps1 -Action Test`), and **Pull out** / **Plug in** remove or restore it cleanly. A wire's colour shows its state. The built-in wires to Ollama (blue) can be tested but not pulled out. A list under the board does the same from the keyboard.
- **VM toolbox.** ImageMagick, WebP and PNG/JPEG optimisers, exiftool, mediainfo, sox, poppler, qpdf, Ghostscript, Tesseract OCR, ocrmypdf, img2pdf, 7-Zip, unar, zstd, dig, whois, ripgrep, fd, Graphviz, DuckDB, csvkit, SciPy, seaborn, pypdf, pdfplumber, and offline speech to text (`transcribe`, faster-whisper "base"). Run `awc-tools` in a VM to see the list. The image was then about 4.3 GB (the toolbox adds about 1.1 GB, speech to text about 0.4 GB of that). LibreOffice was left out (about 600 MB).
- **AWC Outputs folder.** It can be changed from the control panel (Live activity tab, **Change...**). The choice is kept in the user's `AWC_OUTPUTS` environment variable, and both VMs are recreated to use it.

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
