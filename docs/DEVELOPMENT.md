# AWC development guide

Each fact has one home. User instructions are in the README. The record of decisions is in `docs/HISTORY-2026-12.md`, with older history in `docs/archive/`. This file covers how the parts fit together.

The governing practice follows the Creative Director's directive: accessibility first, reuse before invention, no speculative infrastructure, and honest Prototype, Functional and Validated labels.

## How it fits together

```
Tray (AI-Workstation-Tray.ps1) ──starts──> Workstation-Service.ps1 ──> Ollama (Windows, 127.0.0.1:11434)
   │                                                         └──> docker compose (stack/compose.yaml, project "awc")
   ├──owns──> Workstation-Monitor.ps1 ──writes──> runtime/Workstation-*.json, runtime/host-activity.log
   │             └─ VM broker: answers internet leases, starts/stops the Non-Persistent VM, marks new outputs
   └──opens──> AWC-ControlPanel.ps1 (Wiring | Live activity | Health)
                   ├─ Set-AWCWiring.ps1 ──> wiring.json ──> Open WebUI (webui.db) + OpenHands (settings volume)
                   └─ Test-AWCHealth.ps1

Open WebUI ──OpenAPI /vm, /memory──┐
OpenHands  ──MCP /mcp/<key>/<group>┴─> AWC tool server (127.0.0.1:8765 -> :8000)
                                         ├─ awc-vm-net (internal) ──────> awc-vm-persistent (volume awc-vm-home)
                                         ├─ awc-vm-nonpersistent-net (internal) ─> awc-vm-nonpersistent (read-only, tmpfs)
                                         ├─ Mem0 (host.docker.internal:8888)
                                         └─ runtime/signals: activity.log, vm-needed.json, leases/
Open WebUI ──> SearXNG, Ollama (host.docker.internal:11434)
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
  - Ads and trackers are blocked by `adblock` (adblock-rust) with EasyList, EasyPrivacy and uBlock filters baked into the image. Cosmetic hiding comes from the same engine. This is not the uBlock Origin extension itself.
  - Preferences switch off autoplay, notifications, geolocation, WebRTC and downloads, and turn on reduced motion.
  - `read` returns the accessibility tree (trimmed to 16k) and an optional screenshot.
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

- The control panel draws the board from a fixed list of links (`$wires` in `AWC-ControlPanel.ps1`): five plugs plus three built-in wires to Ollama (`webui-ollama`, `openhands-ollama`, `mem0-ollama`). A pair not in the list has no wire and cannot be drawn. While dragging, only boxes that can take a wire from the dragged box are highlighted.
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

### Health (`Test-AWCHealth.ps1`)

- The checks run in order:
  1. Base: Docker, Ollama, the model, the embedding model, the context size, the GPU split and nvidia-smi.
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
- `Setup-AWC.ps1 -Verify` is check-only. It covers the account, RAM, disk, folders, Docker access (including membership of `docker-users`), containers, the image, `.wslconfig`, Ollama, the configuration, keys and ports.

## Container names

| Container | What it is |
|---|---|
| awc-chat-openwebui | Open WebUI, the chat page |
| awc-websearch-searxng | SearXNG web search |
| awc-tool-server | AWC tools, OpenAPI and MCP (127.0.0.1:8765) |
| awc-vm-persistent / awc-vm-nonpersistent | The two VMs, Compose profile `vm`, off until switched on or leased |
| awc-memory-mem0 / awc-memory-dashboard / awc-memory-database | Mem0, its dashboard and its Postgres database, in Compose project `awc-memory`. The service files are in `E:\AI-Lab-Setup\mem0-dashboard-pilot\server`, and `stack/memory/mem0.override.yaml` adds the names, ports and the existing database volume |
| awc-coding-openhands | OpenHands |

The old volume `awc-sandbox-home` is kept as a backup of the VM files from before the rename. It can be deleted once Michael is happy. Docker's VM is capped at 8 GB in `%USERPROFILE%\.wslconfig`.

## Maturity (6 December 2026)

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
| Control panel | Functional | All three tabs checked on screen |
| Check-only setup | Functional | `-Verify` ran clean on this account; not yet run as "Agentic Developer" |
| Update mechanism | Prototype | Check-only run works; the install and rollback paths have not been exercised |
| Clean-PC setup | Prototype | `Setup-AWC.ps1` reruns cleanly here; not tried on a fresh Windows install |
| Tray timer crash | Unresolved | `PipelineStoppedException` seen once in November and not since |

## Conventions

- Windows PowerShell 5.1. Native tools that write progress to stderr (Docker Compose) run with `$ErrorActionPreference = 'Continue'` and are checked by exit code.
- Piping text into a native program: set `$OutputEncoding` to UTF-8 without a BOM, and decode with `utf-8-sig` on the Python side.
- Pass booleans to `-File` scripts as the strings `'true'`/`'false'`. Pass long text through a temp file (`-TextFile`).
- Never run hidden heavy background work on the Director's PC. MLAT training is started and stopped by him only.
- Back up before changing live data: `webui.before-wiring.db`, `*.before-awc-wiring`, `settings.before-awc-engines.yml`, and `backups/` for scripts.

## Next

1. A real OpenHands task that uses a VM and memory through MCP.
2. More functions in the same style (Michael: "There are SO many things it could do in this genre alone").
3. A performance graph in the control panel.
4. A turn-based game the assistant can play, as the first game step.
5. A clean-PC install test, then mark setup Functional.
