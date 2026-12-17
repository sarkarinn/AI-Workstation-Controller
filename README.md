# AI Workstation Controller (AWC)

AWC is a Windows tray app that runs a private, local AI assistant on your own PC. It starts and watches the services, shows what the assistant is doing, and gives the assistant two Linux **VMs**: safe computers it can use for running code, making files, downloading video, recording, reading web pages and checking websites you do not trust. Everything runs locally, and nothing needs code or a command line once it is set up.

**About the word VM:** the VMs are locked-down Docker containers, not full virtual machines, because Windows 10 Home has no Hyper-V. They are isolated in the ways that matter here: they cannot see your files (except the AWC Outputs folder), cannot see each other, and have no internet unless it is switched on.

**Status (17 December 2026):** Functional on the development PC (Windows 10, GTX 1080 8 GB). The model runs in llama.cpp, which replaced Ollama in December and writes about a third faster. A clean-PC install has not been tested yet; `Setup-AWC.ps1 -Verify` checks a PC or Windows account without changing anything.

## What you get

| Part | What it does | Where |
|---|---|---|
| llama.cpp (with llama-swap) | Runs the AI model (Qwen 3.5 9B) on your graphics card, loading it when asked and freeing the card after 10 idle minutes | Windows, port 11435 (this PC only) |
| Open WebUI | The chat window | http://localhost:3000 |
| SearXNG | Private web search for the assistant | http://localhost:8080 |
| AWC tools | Give the assistant the VMs, the VM functions and long-term memory | Docker, port 8765 (this PC only) |
| VMs | **Persistent VM** remembers its work. **Non-Persistent VM** is wiped after use and is for untrusted work. Both have a toolbox that you choose on the control panel's Toolbox tab: LibreOffice, GIMP, Kdenlive and melt, OBS, Flameshot, ffmpeg, yt-dlp, ImageMagick, OCR, PDF and archive tools, offline speech to text, Firefox and more (`awc-tools` lists it inside a VM) | Docker |
| Mem0 | Long-term memory store and dashboard | http://localhost:3088 |
| OpenHands | Coding agent, which can use the VMs and memory too | http://localhost:3001 |
| Windows actions | The assistant can look at your screen, open a program, read and write files in allowed folders, and use the clipboard. Every action shows an **Allow / Deny** window first | Part of AWC |
| Voice (module) | Kokoro reads answers aloud; Open WebUI's own faster-whisper turns your speech into text. Both on the processor | Docker, port 8880 |
| Documents (module) | Docling reads PDF, Word, Excel and PowerPoint files added to a chat, keeping tables and headings | Docker, port 5001 |
| Image maker (module) | Makes pictures with Z-Image Turbo (stable-diffusion.cpp). Qwen steps out of the graphics card while a picture is drawn and comes back on your next message | Windows, port 8190 |

Optional parts are **modules**: each is one small file in the `modules` folder, and the control panel's **Modules** tab shows every module with an **Install** button. A newly installed module appears on the Wiring board with its wires by itself.

## Set up

You need Windows 10 or 11, an NVIDIA graphics card with 8 GB (for the model), 16 GB of RAM or more, and about 60 GB free. Git is not needed.

1. Download AWC: on GitHub press **Code**, then **Download ZIP**, and unzip it to a folder of your own (for example `D:\AWC`).
2. Install [Docker Desktop](https://docs.docker.com/desktop/) (it may ask to install WSL and restart Windows). Start it and wait for "Engine running".
3. Double-click **Setup-AWC.cmd** (Windows may say it protected your PC: choose **More info**, then **Run anyway**). It unblocks the downloaded files, checks Docker, creates private keys, downloads the model engine (llama.cpp, CUDA 12 build) and the model (about 7.5 GB, pinned and checksummed), builds the VM image (about 10 minutes), starts Open WebUI, search and the tools, wires them together and runs the health checks. It is safe to run again.
4. Open http://localhost:3000 and create your account (the first one is the admin).
5. Double-click **Launch-AI-Workstation.vbs**. A robot icon appears in the notification area; double-click it for the control panel, and press **Repair** on the Wiring tab.
6. Optional parts, from the control panel's **Modules** tab with **Install**: Mem0 (memory), OpenHands (coding), Voice, Documents, Image maker. Two need one step by hand afterwards, which the Modules tab also shows:
   - **Mem0:** open its dashboard (http://localhost:3088), create an API key, save it in a text file and run `Setup-AWC.cmd -Mem0KeyFile <that file>` in a Command Prompt in the AWC folder.
   - **OpenHands:** open http://localhost:3001 and add an LLM profile named `awc-local-qwen-coding` (model `openai/qwen3.5:9b`, base URL `http://host.docker.internal:11435/v1`, API key `local`), then press **Repair** on the Wiring tab. AWC sets its context limits and tools.
7. Backups: add `"backup": { "destination": "X:\\AWC Backups" }` to `config.json`, with the letter of an external disk (see Daily use).

To check another PC or Windows account first, run `Setup-AWC.cmd -Verify`. It changes nothing and lists what is missing.

## What to say to it

Start a new chat in Open WebUI: the starter prompts under the message box show what the assistant can do. Plain requests work, for example:

- "Download the sound from this video as an MP3: *link*" (any site, not only YouTube; a start and end time gives a clip)
- "I don't trust this website. Check it for me: *link*"
- "Record 60 minutes of this live stream: *link*"
- "Read this page and summarise it: *link*"
- "Use the VM to make a Word document / a chart / a spreadsheet about ..."
- "Remember that ...", "What do you remember about my projects?"
- "Search the web for ..."
- "Go to *site*, search for *thing* and show me the second page of results" (the VM's Firefox clicks and types like a person)
- "What's on my screen?", "Open Notepad", "Put this on my clipboard" (each asks you first)
- Add a PDF or Office file with **+** and ask about it
- Press the microphone to talk, or the speaker under an answer to hear it
- Press **Image** under the message box and describe a picture

Finished files appear in **Documents\AWC Outputs** (Videos, Audio, Recordings, Screenshots, Site reports). They are checked first: a video must really be a video, and programs or scripts are never handed over. Windows also treats them as downloaded from the internet.

## The control panel

Double-click the robot (or right-click it and choose **Open control panel**). One window opens with tabs: **Status** first, then Wiring, Live activity, Toolbox, Health, Modules and Work orders. Closing it only hides it; the robot stays in the tray.

- **Status.** Every part of AWC on its own row, each with its own **Start** / **Stop** button. Stopping only the model frees the graphics card and leaves the rest running.

- **Wiring.** A board of boxes (Open WebUI, OpenHands, llama.cpp, Mem0, SearXNG, the VMs) and the wires between them. A wire means one part uses another, and only links that make sense have a wire. A wire's colour only ever shows its health: green working, amber needs repair, red the last test failed, grey not known yet, and dashed means pulled out. A padlock marks the built-in wires (the apps and Mem0 need the model), which cannot be pulled out. A legend on the board says the same. Drag from one box to another to plug a dashed wire in. Click a wire to **Test this wire** (a live check from inside the app), **Pull out** (removes the tools, instructions and starter prompts cleanly), or change **What the assistant is told**. The model cannot use memory, search or the VMs by itself: Open WebUI and OpenHands call them for it, which is why those wires start at the apps. A tick box decides whether tasks may switch the Non-Persistent VM's internet on for themselves.
- **Live activity.** What is happening now, colour-coded: the model thinking, VM commands, internet switched on and off for a task, files arriving, memory saved or searched. The top line shows what the model is doing and how much of it fits on the graphics card. At the bottom, **Change...** picks the AWC Outputs folder.
- **Modules.** Every part of AWC: what it is, whether it is installed and running, how big it is, and an **Install** button. **How to add a module** explains the module file.
- **Toolbox.** Every program in the VMs, from your list (`stack\vm\toolbox.txt`). **Add a program...** finds a program by name or by a few words (for example "video editor") and adds it, no code needed. **Edit the list...** adds or removes programs by hand; **Rebuild the VMs** builds them again from it (several minutes) and says how big the VM image is now. The theme is open source programs the assistant can drive by command; programs with windows run on a virtual screen.
- **Health.** Checks every part in order (Docker, the model engine, the model, Open WebUI, search, tools, memory, VMs, each plug, the tray), says what is wrong in plain words and how to fix it, and has a **Fix it** button where the fix is safe to automate. **Full test** asks the model to use a tool end to end.
- **Work orders** (prototype). A planning AI of your choice writes a small, clearly described job for one of your projects; the local model builds it on a read-only copy, a check decides, and nothing changes in your project until you approve it. The local model has not passed a real job yet.

## Daily use

Right-click the robot icon:

- **Open WebUI**, **Start** and **Stop** the workstation, **Show status**, **Open control panel**.
- **Persistent VM** and **Non-Persistent VM**: both are off until you choose **Turn on**, or until a task needs the Non-Persistent VM, so they use nothing when idle. A Non-Persistent VM that a task switched on switches itself off about 5 minutes after the task's last step; one you switched on yourself stays on. While off, their other options are greyed out. Each shows whether its internet is on. You can copy a VM's files to `Documents\AWC VM Files`, or erase it.
- **Open AWC Outputs folder**, **Check for updates**, **Open Memory Dashboard**.

**Backups.** Each time AWC starts, and before an update, `Backup-AWC.ps1` saves what could not be downloaded again (chats and settings, memories, OpenHands conversations, the Persistent VM's files, AWC Outputs, `config.json` and the keys) to the disk set in `config.json` as `"backup": { "destination": "X:\\AWC Backups" }` (nothing is backed up until it is set). It uses restic: encrypted snapshots that only store what changed, keeping 7 daily, 4 weekly and 6 monthly (about 20 MB in all to begin with). If the disk is not connected, it skips and the Health tab says so. `.\Backup-AWC.ps1 -Action List` shows the snapshots; `-Action Restore` copies the latest into a new folder in Documents without touching anything live. **Keep a copy of `stack\secrets\backup-password.txt` somewhere safe**: without it the backups cannot be opened.

The robot shows what the assistant is doing: thinking, typing, using a VM, using memory, or switching internet on for a task. It warns you when the assistant needed a VM that is off, and when a request was too long and got cut (the main cause of made-up answers).

## Safety

- The VMs run as an unprivileged user with no extra permissions, limited CPU and memory, and no network except the tool server. The Non-Persistent VM also has a read-only system and keeps everything in memory.
- Internet for a VM is off by default. Tasks that need it (clip video, record, read a page, check a site) ask the tray to switch the **Non-Persistent VM**'s internet on, and it goes off again when the task ends. You can forbid this on the Wiring tab. The Persistent VM never gets internet unless you switch it on. VM internet goes through Windows, so it uses your VPN when Windows does.
- The browser in the VMs is Firefox with **uBlock Origin** built in as standard (a pinned, checked copy baked into the VM image and loaded into every fresh Firefox profile, so it survives rebuilds), plus AWC's own network-level blocking with the same filter lists. Downloads, notifications, location and WebRTC are switched off. Only **inspect_website** uses Firefox without uBlock Origin, so it can report everything a site tries to load.
- **Windows actions** always ask first, in a window where **Deny** is the default and which says no by itself after 2 minutes. Files are limited to AWC Outputs, Documents, Desktop, Downloads and Pictures (change the list with `windows.allowed_folders` in `config.json`); the AWC folder itself is always refused.
- All web pages and APIs listen on this PC only (127.0.0.1). Keep `config.json` and `stack\secrets` private.

## Files

| File | Purpose |
|---|---|
| `Setup-AWC.cmd` / `Setup-AWC.ps1` | Setup and repair (double-click the .cmd); `-Verify` checks without changing anything |
| `Launch-AI-Workstation.vbs` | Starts the tray (first run creates `config.json`) |
| `AI-Workstation-Tray.ps1` | Tray icon, status window and menus |
| `AWC-ControlPanel.ps1` | Control panel: status, wiring, live activity, toolbox, health, modules, work orders |
| `stack/llama` | The model engine: installer (pinned, checksummed) and model settings |
| `AWC-WorkOrders.ps1`, `harness/workorder.py` | Work orders |
| `harness/` | Reliability harness: measures how often a model gets real Godot work right (see `harness/README.md`) |
| `Workstation-Service.ps1` | Starts and stops the model engine and the Docker stack |
| `Workstation-Monitor.ps1` | Health, activity, context warnings, internet for tasks, and marking new outputs |
| `Set-AWCVM.ps1` | VM power, internet, reset, file copy, rebuild and program search |
| `Set-AWCModule.ps1`, `modules/` | The modules: list, install, start and stop (see `modules/README.md`) |
| `AWC-WindowsActions.ps1` | The Allow/Deny window and the Windows actions it performs |
| `stack/memory`, `stack/openhands`, `stack/image` | Install recipes for Mem0, OpenHands and the Image maker |
| `Set-AWCWiring.ps1`, `wiring.json` | The wiring board and its settings |
| `Test-AWCHealth.ps1` | Health checks and fixes |
| `Update-AWC.ps1` | Checks for and installs updates, with backup and rollback |
| `stack/compose.yaml` | The Docker services |
| `stack/tools`, `stack/vm`, `stack/wiring` | Tool server, VM image and functions, wiring helpers |
| `docs/DEVELOPMENT.md` | How it fits together, for whoever maintains it |
| `docs/HISTORY-2026-12.md` | What was decided and built in December 2026, and why |
| `docs/archive/` | The November 2026 development history |

## Troubleshooting

Open the control panel's **Health** tab first: it says what is wrong and how to fix it. From PowerShell: `.\Test-AWCHealth.ps1` (add `-Full` for the end-to-end test).

- **No robot icon:** check the notification-area overflow. Run `powershell -NoProfile -STA -File .\AI-Workstation-Tray.ps1` to see errors.
- **The assistant says it has no VM or tools:** check the Wiring tab; press **Repair** if a plug is amber. Start a new chat afterwards.
- **Answers look invented:** check the status window for the "prompt was cut" warning, and keep requests and files shorter.

## Licence

GPL-3.0-only. See [LICENSE](LICENSE).
