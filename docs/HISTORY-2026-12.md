# AWC history and decisions, December 2026

This is the record of what was decided and built, and why, so the work can be picked up without asking Michael again. November is in `docs/archive/`. How the parts fit together today is in `DEVELOPMENT.md`.

## What Michael wants (his words, condensed)

- One accessible, reproducible front door to a local AI assistant on his Windows PC, which works without AI as well.
- Docker is accepted as the base (6 December). Windows 10 Home has no Hyper-V or Windows Sandbox, and he will not move to Windows 11 for now.
- **The VM is "a tool, using a tool, using many more tools".** Given a link, it should download or clip video from any site, extract or convert audio, and record something for an hour (OBS-like). It should browse with a preconfigured browser that has a mandatory ad-blocker and accessibility features. When he doesn't trust a site, it should open it in the disposable VM and report what it found. Results come back to him safely and quickly.
- **A wiring board.** Knobs that plug modules into each other and tell the model how to use them. Each plug can be connected or disconnected, and a disconnect reverses it cleanly. Each plug's "how to use it" instruction is editable. A fresh-install user should be able to tell from it what to say to make the assistant use the VM.
- **A live view.** What the assistant is doing right now, plus end-to-end health checks that list steps to fix anything broken. He rejected "Fast/Balanced/Gaming" labels.
- Only `qwen3.5:9b` is feasible on his GTX 1080 (8 GB). Do not suggest other chat models.
- Later: playing a game with the assistant (chess first; Warcraft 2 is a dream, not a plan).

## 6 December 2026, in order

1. **Hallucinations and sudden stops diagnosed.** Ollama silently truncated prompts at its 4K default context, and output was capped at 512 tokens. The fix was a 32K context, flash attention and a q8_0 KV cache. OpenHands now uses num_ctx 32768, num_predict 4096, thinking off and a 600 s timeout. Measured result on the same six-file task: before, it truncated and invented a file. After, it read 6/6 files and got 16/18 citations exact, twice.
2. **Stack moved into Compose** (`stack/compose.yaml`, project `awc`). Open WebUI, SearXNG and the AWC tool server are bound to 127.0.0.1, with images pinned by digest in `stack/.env`. Secrets live in `stack/secrets` and are Git-ignored. `Setup-AWC.ps1` makes the setup repeatable.
3. **QEMU AI-Lab VM archived.** It was slow (a Python loop took 4.55 s, against 0.17 s in a container) and needed nested virtualisation. It was replaced by two Docker containers, presented as VMs: one that keeps files, and one disposable one with a read-only system and memory-only storage. The old repository folder `E:\Git\GitHub\AI-Lab` still has to be moved to `E:\Git\GitHub\Archive` by Michael, because Claude cannot write there.
4. **Isolation verified.** Each VM has no internet unless switched on, no host access, no capabilities, runs as uid 1000, and cannot reach the other VM. The internet switch connects or disconnects Docker's `bridge` network, and it was checked from inside each VM.
5. **Updates.** `Update-AWC.ps1` and a tray **Check for updates** item back up `webui.db`, pull images, compare digests, rewrite `.env` (keeping `.env.previous`), wait for health and roll back on failure. Michael ran the update and it worked. Ollama is a zip install, so it is only reported.
6. **Models.** Everything except `qwen3.5:9b` and `all-minilm:22m` (Mem0 embeddings, 384 dims) was removed, which freed 32.8 GB. OpenHands has one profile, `awc-local-qwen-coding`, with the old ones archived in its volume. Speed test: putting all 33 layers on the GPU (num_gpu 99) is about 30% faster than Ollama's default of 30/33, but it leaves about 0.3 GB of VRAM. That setting was not applied.
7. **VMs off by default.** They are in the Compose profile `sandbox` with restart "no", and are switched on from the tray. The robot warns only when the assistant calls a VM that is off (`runtime/signals/sandbox-needed.json`), and the warning clears once that VM is ready. Tray items are greyed out while a VM is off. The disposable VM wipes itself in place (`/fresh` kills its processes and empties home, workspace and /tmp).
8. **Clear names.** The containers are `awc-chat-openwebui`, `awc-websearch-searxng`, `awc-tool-server`, `awc-sandbox-keep`, `awc-sandbox-disposable`, `awc-memory-mem0`/`-dashboard`/`-database` (Compose project `awc-memory`, via `stack/memory/mem0.override.yaml`) and `awc-coding-openhands`. Compose service names equal the container names, because Docker Desktop shows service names. Docker was cleaned up (6.7 GB removed) and its WSL VM was capped at 8 GB in `%USERPROFILE%\.wslconfig`.
9. **Useful VMs.** The image gained pandas, matplotlib, python-docx, openpyxl, python-pptx, reportlab, pandoc, chess and more. Files saved to `outputs/` appear in `Documents\AWC Outputs`, the only Windows folder a VM can see. The robot shows the command being run ("Using a sandbox"), and the tray has **Show sandbox activity** and **Open AWC Outputs folder**.
10. **Qwen said it had no sandbox** in Open WebUI. The cause was that the AWC tools were not enabled for the model. The fix was to set the model's `meta.toolIds` to `["server:awc-tools"]`, add a system prompt that explains the VMs, and switch to native function calling. A scripted test showed Qwen writing, running and fixing a multi-step job by itself (139 s). One caution: its chat summary once contradicted the report it had just written, so trust the files.
11. **Michael's next list** (evening): docs, the rename from "sandbox" to "VM", the wiring board, live activity, health checks with fix steps, connecting OpenHands to the VMs and Mem0, a Git commit, a check-only setup mode, and the VM tool functions (clip video, record, browse, inspect site).

Items 1 to 10 used the old names (`sandbox`, `awc-sandbox-*`, profile `sandbox`). Everything below uses the new ones.

12. **Renamed "sandbox" to "VM" everywhere.**
    - Tools: `run_in_vm` and the rest.
    - Containers `awc-vm-keep` and `awc-vm-disposable`, Compose profile `vm`, networks `awc-vm-net` and `awc-vm-temp-net`, and volume `awc-vm-home` (files copied over).
    - Image `awc-vm:1.0`, folder `stack/vm`, script `Set-AWCVM.ps1`, secret `vm-token`, and signal `vm-needed.json`.
    - The tray and robot text.

    The old containers, image and networks were removed and 3.7 GB of build cache was pruned. The old volume `awc-sandbox-home` is kept as a backup. Honest note: these are locked-down containers, not virtual machines.
13. **VM functions** (first called "levers"; Michael renamed them, and the list is meant to keep growing).
    - The image gained ffmpeg, yt-dlp (with deno for YouTube), Playwright Firefox and the `adblock` engine (adblock-rust) with EasyList, EasyPrivacy, uBlock filters and URLhaus. It is now about 2.7 GB.
    - New tools:
      - `clip_video`: any site, a section or the audio only. It falls back to finding the video on the page.
      - `start_recording`, `recording_status` and `stop_recording`: a stream, or a page as video, for up to an hour.
      - `read_web_page`.
      - `inspect_website`: a risk report and screenshot in `Site reports`.
    - Results are checked before handover (real media, no programs, scripts or archives, sha256), then moved from a hidden staging folder and marked as downloaded from the internet.
    - Tested: 15 s of 1080p with sound in 29 s, an MP3 in 14 s, a BBC page read with 16 items blocked, and reports for dailymail.co.uk and neverssl.com.
    - Recording a page has no sound, because Playwright video carries none.
14. **Internet only for the task.** Functions ask for an internet lease. The monitor starts the disposable VM, switches its internet on, and switches it off when the last lease ends. It stops a VM it started after 10 idle minutes. This can be switched off on the wiring board. The VM that keeps files never gets internet this way.
15. **Tool server v2.0.0.** One registry serves both OpenAPI (for Open WebUI, one document per plug) and MCP (for OpenHands). Every call writes a colour-coded activity event. Port 8765 is on this PC only. OpenHands stores MCP headers encrypted, so its URL carries a separate `mcp-key` in the path.
16. **Wiring board.**
    - `wiring.json` holds five plugs: Open WebUI to VMs, memory and search, and OpenHands to VMs and memory. Each plug has editable "what the assistant is told" text and, for Open WebUI, starter prompts.
    - `Set-AWCWiring.ps1` applies the plugs to both apps:
      - Open WebUI through `webui.db`, with a backup first.
      - OpenHands through its settings volume, with a backup, restarting only when something changed.
    - Disconnect reverses Connect exactly. This was verified on the memory plug.
    - OpenHands was restarted once while the wiring was first applied.
17. **Control panel** (`AWC-ControlPanel.ps1`, opened from the tray): Wiring, Live activity (colour-coded, merged with the monitor's own events), and Health (checks, plain-words fixes and a Fix it button). The robot's headline follows the latest event: using a VM, using memory, or internet for a task.
18. **Health checks** (`Test-AWCHealth.ps1`) cover everything from Docker to each plug, with `-Full` for a model turn that must call a tool. Thinking must stay on for this: with thinking off, Qwen 3.5 sometimes skips the tool. Finding: SearXNG was returning nothing because DuckDuckGo started serving CAPTCHAs. The `fix-search` repair adds more engines, and searches now return 50+ results.
19. **Check-only setup.** `Setup-AWC.ps1 -Verify` changes nothing. It runs clean on Michael's account. He runs it himself as "Agentic Developer". Claude does not sign in as another user.
20. **Qwen 4 (6 December).** The only release so far is Qwen4-35B-A3B. Even its smallest build (Unsloth 1-bit) is 21 GB, and Ollama's build is 36 GB, so none fits 8 GB of VRAM. Michael chose to wait for a smaller Qwen 4 and not to try a 2-bit split across the card and RAM.

21. **Names, settled by Michael.** "VM levers" became **VM functions**, an expanding list that is not yet complete. The two VMs became the **Persistent VM** and the **Non-Persistent VM**, replacing "keeps files" and "disposable" everywhere: the tray, the robot, the control panel, the assistant's instructions, the tool descriptions, the starter prompts, the docs and the container names (`awc-vm-persistent`, `awc-vm-nonpersistent`). Items 12 to 20 above use the older wording.
22. **Control panel fixes.**
    - "What the assistant is told" crashed. The cause: PowerShell variable names ignore case, so a `$help` label overwrote the `[string]$Help` parameter.
    - When the tool server was restarting, the search plug wrongly asked for repair. It no longer does, because search never needed the tool server.
    - The wiring check is quicker, about 2.5 s instead of 6 s. Docker's DNS takes 8 s to give up on the name of a switched-off VM, so the tool server now waits for it for one second at most.

23. **First real use.** Michael asked Open WebUI to extract the audio from a YouTube link in the Non-Persistent VM with internet. It took about 30 s and "did it flawlessly".
24. **Wiring board, as Michael meant it.** Plugs should be like wires plugged directly between modules, and only between modules where a link really exists: connected, possible but pulled out, or no link at all (nothing shown, cannot be drawn). The board's links:
    - Open WebUI to Mem0, SearXNG and the VMs.
    - OpenHands to Mem0 and the VMs.
    - Built in: Open WebUI, OpenHands and Mem0 to Ollama.

    The model cannot use memory, search or the VMs itself: the apps call them for it. That is why the wires that can be plugged in start at the apps. OpenHands to SearXNG is not built, because OpenHands browses by itself. Every wire can be tested live from inside the app's own container (`stack/wiring/probe.py`).
25. **VM toolbox** for media, images, PDFs and OCR, archives, data, network and speech to text. It is now the list in `stack/vm/toolbox.txt` (item 27). faster-whisper's own decoder failed with the newer PyAV, so `transcribe` decodes with ffmpeg. A 9-second spoken test transcribed perfectly in 3 s.
26. **AWC Outputs folder** can be chosen with **Change...** in the control panel. It is kept in the user's `AWC_OUTPUTS` environment variable, which every script reads fresh. There are no extra tray items.

27. **The toolbox became Michael's list** (`stack/vm/toolbox.txt`, the Toolbox tab). His rule: he decides what is on the VMs, and anything that meaningfully improves usefulness belongs there, open source and easy for an LLM to drive. Added LibreOffice (headless), GIMP (batch), Kdenlive with melt, OBS Studio and Flameshot (ShareX is Windows-only), with a virtual screen (`xvfb-run`; it needed `xauth`). The image is 5.3 GB and a rebuild takes about 5 minutes. Checked: a document converts to PDF, GIMP runs in batch mode, OBS starts on the virtual screen.
28. **The Non-Persistent VM switches itself off when the task is done**, about 5 minutes after the last tool call to it (it was 10 minutes after the last internet lease, which looked like it never closed). A VM Michael switched on himself stays on. Tested with a monitor bound to a stand-in process, because Michael had closed the tray for the night.
29. **VM internet uses the VPN.** The Non-Persistent VM showed the same public address as Windows (a NordVPN server). If the VPN drops, the VMs fall back to the normal connection unless the VPN's kill switch is on.
30. **Wire colours.** Built-in wires were blue and turned green after a test, which confused Michael. Now colour is health only and a padlock marks built-in wires; built-in wires are green while Ollama answers. All eight wires tested OK after the change.

## 7 December 2026

Michael's list of 15 for the day, then "Finish the list".

31. **One window, modules, tidy-up.** The control panel became one tabbed window. Optional parts became module files (`modules/*.json`) with a Modules tab, so new parts appear on the Wiring board by themselves. Mem0 moved under AWC's names; OpenHands got a recipe for a fresh PC; the toolbox got a search.
32. **Voice** (Kokoro and Open WebUI's faster-whisper, both on the processor) and **pictures in chat** (Qwen 3.5 9B's vision part: a drawn test picture described correctly in 14.5 s).
33. **Windows actions** behind an Allow / Deny window. The live screen test is waiting for Michael to press Allow himself: an assistant must not click its own approval.
34. **Documents: Docling** (`awc-docs-docling`, CPU). Word tables arrive as Markdown tables (2 s); a 349 KB PDF takes 32 s.
35. **Image maker.** Ollama's image generation is macOS-only, so it is stable-diffusion.cpp's sd-server (Windows CUDA build with Pascal support) and Z-Image Turbo Q4_K, about 6.7 GB on disk. The 8 GB card cannot hold Qwen and the picture model together, so the tool server's image door unloads Ollama first and sd-server lets go of its model when idle. Two snags: sd-server refuses requests not addressed to itself (fixed by sending `Host: 127.0.0.1:8190`), and the full-size decode spilled out of video memory (62 s; `--vae-tiling` brought it to 13 s). A 1024×1024 picture now takes 77 s end to end. Don't make a picture while OpenHands is working: the swap takes its model away mid-task.
36. **Firefox in the VMs.** `browse_web_page` lets the assistant click and type on a page (Playwright was already there, so nothing new was needed). Michael then asked for **uBlock Origin as standard**. Firefox's enterprise policy was tried first and silently ignored by Playwright's Firefox build; the add-on is now copied into each fresh profile. Checked active in the normal browser and absent in `inspect_website`'s.
37. **Why OpenHands wrote no reports.** In the 6 December audit the prompt was 31,599 tokens and the answer 1,169: exactly the 32,768 window. The answer was cut off mid tool call ("Now I'll create the comprehensive audit report…") and the run ended. OpenHands now knows the window, condenses at 20,000 tokens, and is told to write long files in parts. 48K was measured and rejected (27% slower). In a rerun the condenser fired as planned and the agent worked past the old wall: 150 steps in 34 minutes, prompt never above 23.5K, six condensations. But it never wrote the report: it kept exploring until the step limit. A rule was added (create the report within the first 10 steps, then add to it; stop when every part is covered). The next rerun stopped after 92 s for a different reason: Qwen passed the VM tool's `timeout_seconds` to OpenHands' own `terminal` tool four times, and OpenHands' stuck detector ended it. So the cut-off is fixed, but a 9B model is still unreliable on long, open-ended agent tasks. Next to try: name the VM tool's setting `timeout` like `terminal`'s, and trim the MCP tools OpenHands is given.
38. **Backups.** Michael approved the proposal below and chose H: Deep Store (the mirrored USB RAID). Built as `Backup-AWC.ps1`; the first snapshot was 21 MB stored and a test restore opened cleanly. Half an hour later every backup failed: Docker Desktop had kept a stale mount of the USB disk. restic now runs as a Windows program and Docker only copies container data onto the AWC disk. The backup disk is now a per-PC setting in `config.json`, because drive letters differ between PCs. The proposal: What cannot be downloaded again is small, about 100 MB: chats and settings (`webui.db` and its vector store), Mem0's database (68 MB), OpenHands' conversations (15 MB), `config.json` and `stack/secrets`, AWC Outputs and the Persistent VM's home. Models (6.1 GB Ollama, 6.7 GB image), Docker images (33.7 GB) and caches can all be fetched again. Recommended: restic (or Kopia) snapshots, deduplicated and encrypted, at each start and before updates, keeping 7 daily, 4 weekly and 6 monthly, under 0.5 GB in total, on an external disk (a copy on the same disk does not survive the disk). A plain zip instead costs about 100 MB per copy. Separately, 7.5 GB of Docker build cache can be reclaimed.

## 14 December 2026

39. **Ollama to llama.cpp.** Michael: "change from Ollama to Llama.cpp", after reading that Ollama hides settings and lags llama.cpp. Measured on the same prompts: generation 29.1 against 21.8 tokens a second (Ollama had put 1.1 GB of the model on the processor), reading about the same (580 against 616), loading 5.5 s. llama-swap sits in front so models load on demand and the card is freed after 10 idle minutes, and the Image maker can ask it to unload. The vision projector stays on the processor (`--no-mmproj-offload`): on the card it pushed layers off and cut speed to 19 tokens a second.
40. **Thinking stays on for chat.** With thinking off for every request, Qwen stopped calling `recall_facts` when told to (0 of 4, against 4 of 4 with thinking on). Ollama had thought by default in chat and only OpenHands turned it off. That split is kept: the server thinks by default, and OpenHands and the harness turn it off per request.
41. **Reliability harness.** Michael: "I would need some way of verifying the workflow and holding it accountable or making sure it follows the same rules as the cloud model." Built as `harness/`: one rules file and one tool set for every model, hidden graders that run in headless Godot with no network, a watchdog that names how a run got stuck, and Wilson 95% ranges. Each grader was checked: the starting project fails and a known-good answer passes. Qwen 3.5 9B, 20 runs each: port 20/20 (84 to 100%), scene question 19/20 (76 to 99%), bug fix 17/20 (64 to 95%), feature from a spec 3/20 (5 to 36%). The spec failures mostly finished and claimed success with edge cases broken, which is why the grade, not the model's own "done", decides. A harness bug found on the way: Godot never quits after a script error, so every Godot call now has a time limit.
42. **Start and stop each part.** Michael: "Each row should have its own independant start button." Every row on the Status tab now has its own Start / Stop button. Checked on screen; the model row's start and stop commands were tested, the other rows' buttons have not been pressed yet.
43. **Estragon-9B tried and not adopted.** A Godot fine-tune of Qwen 3.5 9B (Q5_K_M), scored 83% against 73% by its author on single-file tasks. In the harness, under the same rules: port 1/20, scene question 12/20, bug fix 9/20, feature from a spec 0/4 (stopped early). It answers in chat instead of using the tools. Its own recommended instructions were not tried.
44. **Small steps work.** The inventory feature (3/20 in one go) passed 18/20 (70 to 97%) as `write-inventory-steps`: a prepared file with function headers and notes, three steps, a Godot check after each, and one retry with the failure fed back. The outline and checks were written by Claude and cover most of what the hidden grade looks for, so the gain depends on good preparation; which of the three changes (outline, checks, retry) matters most was not measured.

## 15 December 2026

45. **Aider tried and not adopted.** The same Qwen through Aider 0.86.2 (whole-file edits, project map, tests after each edit): scene question 19/20, bug fix 18/20, port 12/20 (39 to 78%), feature from a spec 0/5. The harness's own tool loop scored 19, 17, 20 and 3 out of 20. Michael stopped it there. These compare Aider with the harness's loop, not with OpenHands, which has not been measured. The scene question is graded more loosely through Aider, because its whole output is searched, not only the final answer.
46. **Estragon removed.** With Michael's yes its model file (6.5 GB) and its llama-swap entry were deleted. Only Qwen 3.5 9B and the embedding model remain.

## Standing rules

- Never run hidden heavy background work on Michael's PC. MLAT training is started and stopped only by him.
- Never sign in as another Windows user with a password. For the fresh-install test, Michael runs `Setup-AWC.ps1 -Verify` himself as "Agentic Developer".
- Do not commit without Michael's explicit approval in the thread. Do not put model names in repository files or commits.
- Back up live data before changing it (see `backups\` and the `*.before-*.db` copies in the Open WebUI volume).
- Do not create Open WebUI login tokens from its secret. Change settings through its database, with a backup first.

## Still open

- The tray `PipelineStoppedException`, seen once in November and not reproduced since.
- OpenHands reaches the MCP tools but has not used them in a real task yet. Its settings still list a dead MCP server, `project-memory-pilot` (port 3089), which fails on every start.
- Windows actions: the live screen test waits for Michael to press Allow.
- OpenHands has not run a task on llama.cpp; Voice, Documents and Image maker have not been re-tested since the switch.
- Work orders: the local model has not passed a real job yet.
- ntfy and n8n as modules.
- Watch for a smaller Qwen 4 that fits 8 GB, then test it through the wiring board alongside Qwen 3.5 9B.
- Michael wants many more functions in the same style; the four built are a start. He will also add more programs to the toolbox.
- Kdenlive's and OBS's windows only run on the virtual screen; the assistant drives video edits through melt and records with ffmpeg or the recording function. Flameshot installs but has not been tried on a task.
- The clean-PC install is untested. Docker is shared by every Windows user, so a second account can verify but cannot do a separate full install.
