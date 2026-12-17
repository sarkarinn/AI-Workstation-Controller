# AWC development guide

Each fact has one home. User instructions are in the README. The record of decisions is in `docs/HISTORY-2026-12.md`, with older history in `docs/archive/`. This file covers how the parts fit together.

The governing practice follows the Creative Director's directive: accessibility first, reuse before invention, no speculative infrastructure, and honest Prototype, Functional and Validated labels.

## How it fits together

```
Tray (AI-Workstation-Tray.ps1) ──starts──> Workstation-Service.ps1 ──> llama-swap + llama.cpp (Windows, 127.0.0.1:11435, started as the llamacpp module)
   │                                                         └──> docker compose (stack/compose.yaml, project "awc")
   ├──owns──> Workstation-Monitor.ps1 ──writes──> runtime/Workstation-*.json, runtime/host-activity.log
   │             └─ VM broker: answers internet leases, starts/stops the Non-Persistent VM, marks new outputs
   ├──loads──> AWC-WindowsActions.ps1 (Allow/Deny window; performs Windows actions)
   └──hosts──> AWC-ControlPanel.ps1 (Status | Wiring | Live activity | Toolbox | Health | Modules | Work orders)
                   ├─ Set-AWCModule.ps1 ──> modules/*.json (list, install, start/stop Windows-program modules)
                   ├─ Set-AWCWiring.ps1 ──> wiring.json ──> Open WebUI (webui.db) + OpenHands (settings volume)
                   └─ Test-AWCHealth.ps1

Open WebUI ──OpenAPI /vm, /memory──┐
OpenHands  ──MCP /mcp/<key>/<group>┴─> AWC tool server (127.0.0.1:8765 -> :8000)
                                         ├─ awc-vm-net (internal) ──────> awc-vm-persistent (volume awc-vm-home)
                                         ├─ awc-vm-nonpersistent-net (internal) ─> awc-vm-nonpersistent (read-only, tmpfs)
                                         ├─ Mem0 (host.docker.internal:8888)
                                         └─ runtime/signals: activity.log, vm-needed.json, leases/
Open WebUI ──> SearXNG, the model engine (host.docker.internal:11435/v1, OpenAI-style), Kokoro (awc-voice-kokoro:8880), Docling (awc-docs-docling:5001)
Open WebUI image button ──> tool server /image/v1 ──(has llama-swap unload the model)──> sd-server (Windows, 127.0.0.1:8190)
Tool server /windows/* ──> runtime/signals/windows/<id>.json ──> tray asks Allow/Deny ──> <id>.answer.json
```

**About the name.** "VM" is the user-facing name for the two locked-down Linux containers. They were called sandboxes until 6 December 2026, when the rename covered the tools, tray, robot text, compose services, volume and image. Windows 10 Home has no Hyper-V, so they are containers and not virtual machines.

### Tool server (`stack/tools/server.py`, v2.0.0)

- There is one registry of tools. Each tool is declared once with `@tool(group, path, name, summary)` and is served two ways:
  - **OpenAPI** per group, at `/vm/openapi.json` and `/memory/openapi.json`. Open WebUI uses these, with connection ids `awc-vm` and `awc-memory`.
  - **MCP** (streamable HTTP, JSON responses), at `/mcp/<group>` with a bearer key or `/mcp/<mcp-key>/<group>`. OpenHands uses the path form because it stores headers encrypted.
- **Group `vm`:**
  - `run_in_vm`, `write_vm_file`, `read_vm_file` and `list_vm_files` each take `vm`: `persistent` or `non-persistent`.
  - `start_fresh_non_persistent_vm`.
  - The functions: `clip_video`, `start_recording`, `recording_status`, `stop_recording`, `read_web_page` and `inspect_website`.
- **Group `memory`:** `remember_fact` and `recall_facts`.
- **Group `windows`:** `look_at_screen` (screenshot of the screen the mouse is on, or all screens, sent to Qwen's vision part), `open_program`, `list_windows_folder`, `read_windows_file`, `write_windows_file`, `read_clipboard`, `write_clipboard`. Each writes a request to `runtime/signals/windows/<id>.json` and waits up to 130 s for the tray's answer: 403 when denied, 408 when nobody answered.
- **Image door** (not a tool): `/image/v1/models` and `/image/v1/images/generations`, OpenAI-style, for Open WebUI's Image button. It has llama-swap unload every model (`POST /api/models/unload`), waits until `/running` is empty, then forwards to sd-server. One picture at a time. sd-server refuses requests whose `Host` is not itself (DNS-rebinding guard; `--cors-origins` only covers `Origin`), so the tool server sends `Host: 127.0.0.1:8190`. `/image/v1/models` also asks sd-server, so it fails (503) when the Image maker is not running. Start a picture only when no OpenHands task is running: the swap unloads the model an agent is using.
- Every call writes one JSONL event to `runtime/signals/activity.log`, with the fields at, source, module, label, action, detail and level. It also updates `activity.json`, which is the latest event, for the robot. MCP calls are tagged with the source "OpenHands".
- A call to a VM that is off returns a plain message and writes `vm-needed.json`.
- `/health` reports the version, the number of tools, both VMs and memory.

### VM functions (`stack/vm/functions`, run inside the Non-Persistent VM)

"VM functions" is Michael's name for these (they were called levers until 6 December). It is an expanding list, not a finished set: the four below are the first, and new ones follow the same pattern (a script in `stack/vm/functions` that prints one JSON line, registered with `@tool` in the tool server, results passed through `check_file` and `deliver`).

- `media.py clip`: yt-dlp (with deno for YouTube) cuts a section or the audio. If yt-dlp does not know the site, it falls back to `browser.find_media`.
- `media.py record-*`:
  - Stream mode uses yt-dlp/ffmpeg with `-t`.
  - Page mode uses Playwright video, which has no sound.
  - Job ids are `rec-<stamp>-<hex>`. The recording holds an internet lease until it stops.
- `browser.py`: Firefox through Playwright.
  - Ads and trackers are blocked by `adblock` (adblock-rust) with EasyList, EasyPrivacy and uBlock filters baked into the image. Cosmetic hiding comes from the same engine. uBlock Origin itself is also installed (see below).
  - Preferences switch off autoplay, notifications, geolocation, WebRTC and downloads, and turn on reduced motion.
  - `read` returns the accessibility tree (trimmed to 16k) and an optional screenshot.
  - `browse` (tool `browse_web_page`) opens a page and then does up to 10 steps the way a person would: `click` a link or button by its words, `type` into a box found by its label or placeholder, `press` a key, `scroll`, `wait`. It returns what each step did and the last page's accessibility tree.
  - **uBlock Origin** (pinned version and SHA-256 in the Dockerfile, saved as `/opt/awc/firefox/ublock_origin.xpi`) runs on top of the adblock-rust blocking. Playwright's Firefox build ignores enterprise policies (`policies.json` was tried and never loaded), so `open_browser()` launches a persistent context on a fresh throwaway profile with the `.xpi` in its `extensions/` folder and `extensions.autoDisableScopes=0`. `inspect` (`plain=True`) leaves it out so it still sees everything a site loads. Checked by reading the profile's `extensions.json`: active in the standard browser, absent in the plain one.
  - `inspect` records:
    - Redirects, including script redirects.
    - TLS details.
    - Requests and third-party hosts.
    - Downloads it was offered.
    - Pop-ups and dialogs.
    - Forms, including password fields.
    - Frames and scripts.
    - URLhaus matches.
    - A risk verdict.

    It writes `report.md` and `screenshot.png` to `Site reports/<host> <time>`. The tool server wipes the Non-Persistent VM afterwards, unless a recording is running.
- `common.py check_file` checks every result before handover:
  - Blocked extensions and MIME types: programs, scripts, archives and Office macros.
  - Media must pass ffprobe.
  - It records a sha256.

  `deliver` moves the files from `AWC Outputs/.incoming` into the visible folder.

### Internet for a task (the broker)

1. A function that needs the web writes `runtime/signals/leases/<id>.json`.
2. `Workstation-Monitor.ps1` sees it. If `wiring.json` has `allow_internet_for_tasks` set, the monitor:
   - starts the Non-Persistent VM if it is off,
   - connects it to Docker's `bridge` network,
   - and writes `<id>.granted`.
3. When the last lease is released, the monitor switches internet off. It only does this if it was the one that turned internet on.
4. A VM the broker started (flag file `runtime/signals/vm-non-persistent-started-for-task.json`, so it survives a monitor restart) is stopped once the task is finished: no lease, and no tool call to it for 5 minutes. The tool server touches `runtime/signals/vm-non-persistent-used.json` at the start and end of every non-health call to the VM. Switching the VM on or off by hand (`Set-AWCVM.ps1 On/Off`) deletes the flag, so a VM the user switched on stays on.
5. Every 5 seconds the monitor marks new files in AWC Outputs with Mark-of-the-Web (Zone.Identifier ZoneId=3) and keeps `.incoming` hidden.

The Persistent VM never gets internet from the broker.

### Wiring board (`wiring.json`, `Set-AWCWiring.ps1`, `stack/wiring/`)

- The control panel draws the board from a fixed list of links (`$wires` in `AWC-ControlPanel.ps1`): five plugs plus three built-in wires to the model engine (`webui-model`, `openhands-model`, `mem0-model`). A pair not in the list has no wire and cannot be drawn. While dragging, only boxes that can take a wire from the dragged box are highlighted.
- `Set-AWCWiring.ps1 -Action Test -Plug <wire>` copies `stack/wiring/probe.py` into the app's own container (Open WebUI, OpenHands or Mem0) and makes the same calls the app makes: it lists the tools, runs `echo` in the Non-Persistent VM if it is on, searches memory or SearXNG, and checks the model or embedding in Ollama.

- `wiring.json` holds:
  - The model.
  - `allow_internet_for_tasks`.
  - A base prompt.
  - Five plugs: `webui-vm`, `webui-memory`, `webui-search`, `openhands-vm` and `openhands-memory`.

  Each plug has `connected`, a summary, editable `instructions` and, for the Open WebUI plugs, starter prompts.
- **Apply** writes the result to each side:
  - **Open WebUI:** `openwebui_wiring.py` runs inside the container. It backs up `webui.db` to `webui.before-wiring.db`, then sets:
    - The `tool_server.connections`.
    - `web.search.enable`.
    - `ui.default_models` (only if it is empty).
    - The model row: `toolIds`, web search capability, native function calling, the system prompt (base prompt plus the instructions of each connected plug), the description and the starter prompts.

    It creates the model row, owned by the admin, if it is missing. With no account yet, it says so. Open WebUI restarts only if the connections, search or default model changed.
  - **OpenHands:** `openhands_wiring.py` runs in a throwaway `awc-vm:1.0` container (`--network none`, root) against the settings volume. It sets `mcp_config` and, on the active agent profile, `mcp_server_refs` and a `system_message_suffix` between `[AWC wiring]` markers. It makes `.before-awc-wiring` backups and keeps file ownership. OpenHands restarts only if something changed.
- **Disconnect** removes exactly what Connect added: the tools, the instructions and the starters. **Status** checks each plug end to end: the connection exists, the tools are listed on the model and the server is reachable. For search, it checks that SearXNG returns results.

### Modules (`modules/*.json`, `Set-AWCModule.ps1`)

- One file per part: id, name, role, about, column (model/app/service), order, size, `install` (how: compose, script or link; services, profile, plug_in), `detect` (container, image, ollama, file or always), `health.url`, `open`, `after_install` and `wires` (each with from, to, optional fixed and a test). `modules/README.md` documents it.
- The Wiring board, the Modules tab and Workstation-Service read these files, so a new module appears by itself.
- A module behind a Compose profile (voice, docs) starts with AWC once installed, and Stop includes every module's profile. A module that is a Windows program has a `run` block (exe, args with `{root}`, dir); `Set-AWCModule.ps1 -Action StartPrograms/StopPrograms` starts it hidden with AWC and stops it, logging to `runtime/<id>.log`.
- Installing plugs in the module's `plug_in` wires through `Set-AWCWiring.ps1 -Action Connect`.

### Voice, documents and images

- **Voice:** `awc-voice-kokoro` (kokoro-fastapi CPU v0.8.1, 4 CPUs, 3 GB cap). The plug `webui-voice` sets `audio.tts.*` to Kokoro and `audio.stt.engine` to "" (Open WebUI's own faster-whisper "base", on the CPU). A sentence takes about 3.7 s; Kokoro's audio was transcribed back exactly in 2.6 s.
- **Documents:** `awc-docs-docling` (docling-serve-cpu v1.21.0, 4 CPUs, 4 GB cap). The plug `webui-docs` sets `rag.content_extraction_engine` to docling and `rag.docling_server_url`. A Word table came back as a Markdown table in 2 s; a 349 KB PDF with tables in 32 s.
- **Image maker:** `stack/image/Install-ImageMaker.ps1` downloads stable-diffusion.cpp's Windows CUDA 12 build (it includes Pascal, sm_61) and Z-Image Turbo Q4_K with its Qwen3 4B text encoder (Q4_K_M) and the FLUX VAE, pinned by release tag or revision and checked by SHA-256, into `stack/image` (Git-ignored); stalled downloads resume. sd-server runs with `--offload-to-cpu --steps 8 --cfg-scale 1.0 --weight-residency-ttl 0 --vae-tiling`, so it holds no memory while idle. Without `--vae-tiling` the 1024×1024 decode asked for 7.7 GB on an 8 GB card and took 62 s instead of 13 s. The plug `webui-image` adds the image connection `awc-image` (`images.connections`), turns image generation on and sets the default image model. Ollama's own image generation is macOS-only, so it was not an option.

### Windows actions (`AWC-WindowsActions.ps1`, loaded by the tray)

- The tray's timer reads `runtime/signals/windows/*.json`, shows "AWC: the assistant asks first" with **Allow** and **Deny** (Deny has the focus, auto-deny after 2 minutes), performs the action on Allow and writes `<id>.answer.json`.
- Paths must be inside the allowed folders (AWC Outputs, Documents, Desktop, Downloads, Pictures, or `config.json` `windows.allowed_folders`); the AWC folder is always refused, and a refused path is never put to the user as a question.
- Screenshots are saved as `<id>.png` plus a JPEG at most 1568 px wide for the model; both are deleted after the answer unless the user asked to save it.

### OpenHands context (`stack/wiring/openhands_wiring.py`)

The model's context window (`--ctx-size`; Ollama's `num_ctx` before the switch) holds the prompt and the answer together. OpenHands did not know the window size, so on a long task its prompt reached 32K, the answer had no room and was cut off mid tool call: the agent said "Now I'll create the report" and stopped. In Michael's audit task on 6 December the prompt was 31,599 tokens and the answer 1,169, exactly 32,768 together. The wiring now sets the LLM profile's `max_input_tokens` to 28,672 and `max_output_tokens` to 4,096, matches `num_ctx`/`num_predict`, sets the summarising condenser's `max_tokens` to 20,000, and adds a working rule to the agent's instructions (do it in the same reply; write long files in parts; keep command output short). A 48K window was measured and rejected: about 27% slower, because more of the model moves off the graphics card.
### Backups (`Backup-AWC.ps1`)

- restic 0.19.1 for Windows, fetched into `tools/restic` (Git-ignored) on first use and checked by SHA-256. It runs natively, not in Docker: Docker Desktop kept a stale mount of the USB backup disk after it slept ("mkdir /run/desktop/mnt/host/h: file exists") and every backup failed until Docker restarted. Repository: `config.json` `backup.destination` (no default, since drive letters differ per PC; H:\AWC Backups on the development PC). Password `stack/secrets/backup-password.txt` (made on first run).
- Consistent copies first, into `runtime/backup-staging` (deleted afterwards): Open WebUI's `webui.db` through SQLite's backup call, Mem0's Postgres through `pg_dumpall`, plus `config.json`. Docker volumes are copied with tar (through the `awc-tools:1.0` image) into the same staging folder on the AWC disk; then restic backs up the staging folder, `stack/secrets` and AWC Outputs as host `awc`. Copied: Open WebUI's volume (without `cache` and the `webui.before-*.db` copies), Mem0's history, OpenHands' settings volume and `/projects` (volumes found by `docker inspect`, since the running container's volumes are unnamed), `awc-vm-home`, AWC Outputs and `stack/secrets`.
- `forget --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune` after each backup. Status goes to `runtime/backup-last.json` (read by the Health tab) and `runtime/backup.log`.
- Runs hidden 90 s after `Workstation-Service.ps1 Start`, and from `Update-AWC.ps1` before an update. A missing disk is a logged skip, not an error.
- First run: 3,393 files, 33 MB, 21 MB stored, 7 s; the next snapshot stored 0.6 MB. A restore into a scratch folder gave a `webui.db` that passed `integrity_check` (14 chats) and a complete Mem0 dump.

### Health (`Test-AWCHealth.ps1`)

- The checks run in order:
  1. Base: Docker, the model engine (llama-swap), the model, the embedding model, the context size, the GPU split and nvidia-smi.
  2. Modules: Open WebUI, SearXNG results, the tool server and Mem0.
  3. VMs: the image and each VM.
  4. Each plug.
  5. The tray.
- `-Full` adds a model turn that must call `recall_facts`. This uses thinking on. With `think:false`, Qwen 3.5 sometimes answers without calling the tool.
- `-Fix <id>` runs a safe repair. The repairs are:
  - `start-docker`, `start-awc`, `start-tools`, `start-memory`
  - `repair-wiring`, `build-vm`
  - `fix-search`, which adds the brave, bing, startpage and wikipedia engines to SearXNG, because DuckDuckGo started returning CAPTCHAs
  - `start-tray`

### Other facts

- Image versions are pinned by digest in `stack/.env`. `Update-AWC.ps1`:
  - pulls the images and compares digests,
  - backs up `webui.db`,
  - rewrites `.env` (keeping `.env.previous`),
  - rebuilds the VM image and tool server with fresh filter lists (`AWC_LISTS_DATE`),
  - waits for health and rolls back on failure.
- The VM image `awc-vm:1.0`: a core layer (Python, ffmpeg, pandoc, yt-dlp, deno, Playwright Firefox; versions pinned in `stack/vm/Dockerfile`), then the toolbox, then the filter lists.
- The toolbox is the user's list `stack/vm/toolbox.txt`: `apt` and `pip` lines are installed by `stack/vm/bin/install-toolbox`, `core` lines only document the core layer. `awc-tools` prints it; the control panel's Toolbox tab shows and edits it. `Set-AWCVM.ps1 -Action Rebuild` builds the image (log in `runtime/vm-build.log`) and recreates both VMs; editing the list only rebuilds from the toolbox layer on. GUI programs run under `xvfb-run`.
- Models: only `qwen3.5:9b` (chat) and `all-minilm:22m` (Mem0 embeddings, 384 dimensions) are kept. OpenHands has the single profile `awc-local-qwen-coding`.
- Secrets are in `stack/secrets` (Git-ignored), created by `Setup-AWC.ps1`: `tools-key`, `vm-token`, `mem0-key`, `mcp-key` and `webui.env`. The VM agent holds only its own token. The Mem0 key lives only in the tool server.
- `Setup-AWC.ps1 -Verify` is check-only. It covers the account, RAM, disk, folders, Docker access (including membership of `docker-users`), containers, the image, `.wslconfig`, the model engine, the configuration, keys and ports.

## Container names

| Container | What it is |
|---|---|
| awc-chat-openwebui | Open WebUI, the chat page |
| awc-websearch-searxng | SearXNG web search |
| awc-tool-server | AWC tools, OpenAPI and MCP (127.0.0.1:8765) |
| awc-vm-persistent / awc-vm-nonpersistent | The two VMs, Compose profile `vm`, off until switched on or leased |
| awc-memory-mem0 / awc-memory-dashboard / awc-memory-database | Mem0, its dashboard and its Postgres database, in Compose project `awc-memory`, from `stack/memory/compose.yaml`. `Install-Mem0.ps1` fetches Mem0's source into `stack/memory/mem0-src` (Git-ignored) and applies `awc-mem0.patch`; the existing database volume is reused (`stack/memory/.env`) |
| awc-coding-openhands | OpenHands (recipe for a fresh PC: `stack/openhands/compose.yaml`; the running container was made by hand earlier and is unchanged) |

The old volume `awc-sandbox-home` is kept as a backup of the VM files from before the rename. It can be deleted once Michael is happy. Docker's VM is capped at 8 GB in `%USERPROFILE%\.wslconfig`.

## Maturity (17 December 2026)

| Capability | Level | Evidence |
|---|---|---|
| Tray start/stop and health | Functional | Used daily since November |
| Context and output fix | Functional | Six-file agent task: before the fix, it truncated and invented a file; after, 6/6 files and 16/18 exact citations, twice |
| VM isolation | Functional | No internet, no host access, no capabilities, uid 1000, the VMs cannot reach each other; the Non-Persistent VM is read-only and wipes in 2 s |
| Internet for a task (broker) | Functional | Through the tool server: VM off, then started, internet on, task done, internet off, Mark-of-the-Web applied |
| clip_video | Functional | 15 s of 1080p with sound in 29 s; MP3 in 14 s; found a video on a page yt-dlp does not know |
| Recording | Functional | Stream and page recordings started, checked and stopped; page recordings have no sound |
| read_web_page / inspect_website | Functional | BBC read with 16 items blocked; reports for dailymail.co.uk and neverssl.com (script redirect) |
| Model choosing functions | Prototype | Qwen 3.5 9B chose `inspect_website` from a plain request and reported correctly (one run) |
| Wiring board | Functional | All five plugs Connected; unplugging and plugging back in webui-memory removed and restored the tools, starters and connection |
| OpenHands to VMs and memory | Prototype | MCP initialize and tools/list work from inside the OpenHands container; not yet used in a real OpenHands task |
| Health checks and fixes | Functional | All pass; the `fix-search` repair took SearXNG from 0 to 50+ results; the end-to-end test passes in about 28 s |
| Control panel | Functional | All tabs checked on screen; the Status tab's per-row Start / Stop buttons show the right labels and the model row's start and stop were tested (other rows not pressed yet) |
| Check-only setup | Functional | `-Verify` ran clean on this account; not yet run as "Agentic Developer" |
| Update mechanism | Prototype | Check-only run works; the install and rollback paths have not been exercised |
| Clean-PC setup | Prototype | `Setup-AWC.ps1` reruns cleanly here; not tried on a fresh Windows install |
| Tray timer crash | Unresolved | `PipelineStoppedException` seen once in November and not since |
| Documents (Docling) | Functional | A Word table came back as a Markdown table in 2.1 s; a 349 KB PDF in 32 s; the webui-docs wire test passes |
| Image maker | Functional | 1024×1024 Z-Image Turbo picture in 77 s through the tool server (61 s drawing, 13 s decoding with VAE tiling, 140 s without); Qwen moved out first and the card empty afterwards |
| Vision (pictures in chat) | Functional | Qwen 3.5 9B described a drawn test picture correctly in 14.5 s |
| browse_web_page | Functional | A Wikipedia search typed, submitted and read in 12 s, 8 items blocked |
| uBlock Origin in the VMs | Functional | Active in every standard Firefox profile, absent for `inspect`; BBC News read through it in 18 s |
| OpenHands long tasks | Prototype | No more cut-offs: 150 steps with the prompt at most 23.5K. Still no finished audit report: one run explored until the step limit, the next confused the VM tool's `timeout_seconds` with `terminal` and was stopped as stuck (see HISTORY) |
| Windows actions | Prototype | Tools listed and wired; the live screen test needs Michael to press Allow himself |
| Backups | Functional | Two snapshots to H:\AWC Backups (21 MB, then 0.6 MB); a test restore opened cleanly; not yet run from a real start |
| Model engine (llama.cpp + llama-swap) | Functional | Installed from pinned, checksummed downloads; 29 tokens a second; Open WebUI, Mem0 and the end-to-end tool test work through it (13 s). OpenHands moved over but not yet run on it |
| Work orders | Prototype | Runner tested end to end in the cloud with a scripted model (retry path, refused writes, patch, read-only project); first real job ran live twice on 2026-12-15 (001 and 002-kit-warnings): the runner, check and read-only project held up, but the local model passed neither (memory full after 14 steps, then stuck repeating one call after 7) |
| Reliability harness | Prototype | 80 graded runs of Qwen 3.5 9B on four Godot tasks (19, 17, 20 and 3 of 20) and 18/20 on the hardest one cut into prepared steps; Estragon-9B and Aider measured and not adopted (HISTORY 43 to 45); graders checked against known-good answers; no cloud comparison yet |
| Modules | Functional | Docs and Image maker added from module files; Windows programs start and stop with AWC |

## Conventions

- Windows PowerShell 5.1. Native tools that write progress to stderr (Docker Compose) run with `$ErrorActionPreference = 'Continue'` and are checked by exit code.
- Piping text into a native program: set `$OutputEncoding` to UTF-8 without a BOM, and decode with `utf-8-sig` on the Python side.
- Pass booleans to `-File` scripts as the strings `'true'`/`'false'`. Pass long text through a temp file (`-TextFile`).
- Never run hidden heavy background work on the Director's PC. MLAT training is started and stopped by him only.
- Back up before changing live data: `webui.before-wiring.db`, `*.before-awc-wiring`, `settings.before-awc-engines.yml`, and `backups/` for scripts.

## Next

1. Run OpenHands on llama.cpp (moved over, not yet run), see a full audit end with its report written, then mark long tasks Functional. Remove the dead `project-memory-pilot` MCP server from OpenHands' settings (nothing listens on port 3089, so it fails to connect on every start).
2. A Backups row on the control panel (last backup, a **Back up now** button, restore to a folder).
3. ntfy notifications and n8n automations as modules.
4. A smaller Qwen 4 once one fits the 8 GB card with room for 32K context.
5. More functions in the same style (Michael: "There are SO many things it could do in this genre alone").
6. A performance graph in the control panel.
7. A turn-based game the assistant can play, as the first game step.
8. A clean-PC install test, then mark setup Functional.
