# AI Workstation Controller — Development and Architecture Guide

**Documentation date:** 2026-11-03  
**Known working baseline:** `v0.7.1`  
**Active development directory:** `v0.8.0-dev` (contains the v0.8.1-style UI iteration)  
**Next priority:** reliability and regression tests; no committed v0.9 scope

This document describes the architecture, file responsibilities, function responsibilities and observed test results. It is intended to let a developer understand the system without relying on chat history.

## Sibling projects and memory integration

AWC remains the Windows service controller. AI-Lab provides the Ubuntu workspace. OpenHands is the active coding agent and has completed a local Ollama coding job in a Docker workspace. The earlier AI-Lab-Conductor prototype verified a separate Open WebUI request from a powered-off lab through a passing guest test.

Persistent Learning & Research is evaluating the Apache-2.0 Mem0 Python SDK in a dedicated Docker image with local Ollama embeddings. The earlier Conductor pilot scoped retrieval, bounded jobs, and verified that jobs could continue when memory was unavailable. Mem0 handled indexing and retrieval. OpenHands memory integration remains future work. Store the index and history outside guest storage. A cold restore and a provider-neutral JSON export have been demonstrated for the pilot scope. Retention, permissions, and history deletion are application policy decisions.

## 1. Engineering and contribution principles

1. Make changes in the version-controlled source repository, then test before promoting a build to the working installation. Preserve the known-good rollback version.
2. Inspect current source and runtime state before modifying scripts, configuration, Docker or running processes.
3. Record only observed or reproduced runtime results; source inspection alone does not establish that a feature works.
4. Clearly distinguish confirmed implementation, observed behaviour, hypotheses and planned work.
5. Activity monitoring must not interfere with chat, service availability or start/stop operations.
6. Before terminating processes, inspect their executable, command line, version path and ownership.
7. Keep the README, changelog and architecture guide consistent with verified changes.

## 2. System overview

The workstation has three principal services:

- **Ollama**: native Windows process, serves the local model API.
- **Open WebUI**: Docker container, browser-facing chat interface.
- **SearXNG**: Docker container, search backend configured for Open WebUI.

The controller is a separate Windows PowerShell 5.1 application.

### 2.1 Control and observation paths

```text
USER
 |
 v
AI-Workstation-Tray.ps1  <---->  Windows notification area / status form
 |          |
 |          +---- starts/stops Workstation-Service.ps1 for user operations
 |
 +---- starts one Workstation-Monitor.ps1 child process
                    |
                    +---- HTTP health checks
                    |       +---- Ollama /api/tags
                    |       +---- Open WebUI /api/config
                    |       +---- SearXNG /
                    |               |
                    |               v
                    |       Workstation-Status.json
                    |
                    +---- tails Ollama-stderr.log
                            |
                            +---- completion request -> Thinking
                            +---- n_gen             -> Typing
                            +---- stop processing   -> clear activity
                                    |
                                    v
                           Workstation-Activity.json
                                    |
                                    v
                         tray activity reader / mascot
```

Health and activity are separate channels:

- `Workstation-Status.json` answers whether services respond to their health endpoints.
- `Workstation-Activity.json` answers whether the Ollama diagnostic stream has recently reported inference activity.

A healthy Ollama endpoint does not mean a model is currently generating. Conversely, an absent activity signal does not by itself mean Ollama is offline.

## 3. Directory and file responsibilities

The development directory is:

`<local-development-directory>`

Scripts use `$PSScriptRoot` to locate their companion files. Keep the monitor, tray, configuration and icon directory under the installation root. The scripts create runtime/ under that root for logs, status and activity snapshots.

| File | Purpose and lifecycle |
|---|---|
| `AI-Workstation-Tray.ps1` | Interactive UI/controller process. Loads icons, creates the tray menu and status form, starts the monitor, launches service operations, reads status/activity and cleans up its monitor on exit. |
| `Workstation-Service.ps1` | One-shot service command. Requires `-Action Start` or `-Action Stop`; reads config; starts/stops Ollama and Docker containers; waits for WebUI readiness; logs result. |
| `Workstation-Monitor.ps1` | Long-running child process. Independently polls service endpoints and tails Ollama diagnostics; atomically publishes status and activity JSON. |
| `config.json` | Machine-specific configuration shared by the scripts. |
| `icons\*.ico` | State-specific Windows tray icons. |
| `runtime/Workstation-Status.json` | Monitor's latest service-health snapshot. Runtime-generated. |
| `runtime/Workstation-Activity.json` | Monitor's latest activity state and timestamp. Runtime-generated. |
| `Workstation-Activity.example.json` | Example schema only. It is not the live signal file and does not itself run anything. |
| `runtime/Ollama-stderr.log` | Diagnostic output from the configured Ollama launch; read by the monitor. |
| `runtime/Ollama-stdout.log` | Standard-output capture from Ollama. |
| `runtime/Workstation.log` | Timestamped service-operation messages and errors. |
| `Launch-AI-Workstation.vbs` | Optional hidden-window entry point for the tray. |
| `Start-AI.ps1` | Older launcher; retained for historical compatibility. |
| `README.md` | User-facing overview, setup, operation and troubleshooting. |
| `CHANGELOG.md` | Versioned change and test record. |
| `DEVELOPMENT.md` | This architecture and function guide. |
| `SESSION-HANDOVER.md` | Private local project continuity notes; intentionally excluded from the public repository. |

Runtime files are not source code. Do not treat old JSON timestamps as proof that a process is currently alive.

## 4. Configuration contract

An example v0.8 `config.json`:

```json
{
  "ollama": {
    "executable": "C:\\Path\\To\\Ollama\\ollama.exe",
    "models": "C:\\Path\\To\\Ollama\\models",
    "host": "0.0.0.0",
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

The JSON escaping above is illustrative; the actual file stores Windows path separators escaped as required by JSON.

- `ollama.executable`: full path to `ollama.exe`.
- `ollama.models`: model storage directory.
- `ollama.host` and `ollama.port`: Ollama bind address and API port.
- `docker.webui_container`, `docker.searxng_container`: names of existing containers.
- `interface.webui_port`, `interface.searxng_port`: host-published ports.
- `monitor.interval_seconds`: requested service-health polling interval; monitor clamps it to 1–60 seconds.

The current `0.0.0.0` bind address may expose Ollama beyond localhost. Treat it as a security-relevant local choice, not a default recommendation.

## 5. `Workstation-Service.ps1`: service orchestration

### Entry point and parameter

The script accepts a mandatory `-Action` parameter restricted to `Start` or `Stop`. `$ErrorActionPreference = 'Stop'` makes most non-terminating PowerShell errors enter the catch path.

### Functions

**`Read-WorkstationConfig`**
- Builds the config path from `$PSScriptRoot`.
- Fails if `config.json` is missing.
- Reads UTF-8 JSON and converts it to a PowerShell object.
- Checks required Ollama and Docker settings.
- Checks that the configured Ollama, WebUI and SearXNG ports are within 1–65535.
- Returns the parsed settings.

**`Write-Log([string]$Message)`**
- Appends a timestamped line to `Workstation.log` under runtime/.
- Used for successful operations and caught errors.

**`Invoke-Docker([string]$Command, [string]$Container)`**
- Invokes the Docker CLI with the requested command and container name.
- Captures combined output.
- Checks `$LASTEXITCODE`; a non-zero exit becomes a terminating error containing Docker's output.

### Start flow

1. Read and validate configuration.
2. Expand environment variables in executable and model paths.
3. Check that the Ollama executable and model directory exist.
4. Set `OLLAMA_HOST` and `OLLAMA_MODELS` in the service process environment.
5. Find `ollama.exe` processes and compare `ExecutablePath` to the configured executable, avoiding an unrelated Ollama installation.
6. If no matching process exists, start `ollama.exe serve` hidden, with its executable directory as working directory. The current v0.8 development version also sets `OLLAMA_DEBUG=1` and redirects standard output/error to `Ollama-stdout.log` and `Ollama-stderr.log`.
7. If a matching process already exists, it is left running. The service cannot retroactively add debug redirection to an already-running process; automatic activity observation may therefore be unavailable until a diagnostics-enabled process is started.
8. Verify that Docker CLI is available.
9. Start the configured Open WebUI and SearXNG containers.
10. Poll `http://127.0.0.1:<webui_port>/api/config` for up to 45 attempts, with a 2-second request timeout and 2-second delay. The response must identify itself as `Open WebUI`.
11. Open the WebUI URL and log success.

**Important limitation:** `Start-Process` launching Ollama does not by itself prove that the server has finished initialising. The service's explicit readiness loop currently checks WebUI; Ollama readiness is independently visible through the monitor health endpoint.

### Stop flow

1. Stop the configured Open WebUI container.
2. Stop the configured SearXNG container.
3. Find Ollama processes whose executable path matches the configured executable.
4. Stop those matching process IDs.
5. Log success.

The `catch` block writes the error to `Workstation.log` and exits with code 1; successful execution exits with code 0.

## 6. `Workstation-Monitor.ps1`: health and inference observer

The monitor is a long-running process, normally launched hidden by the tray. It is not the service controller and should not start or stop the AI services.

### Configuration and endpoint functions

**`Read-WorkstationConfig`**
- Reads the adjacent `config.json`.
- Checks required Ollama and Docker settings and port ranges.
- The monitor exits with an error if initial configuration loading fails.

**`Test-Endpoint([string]$Url, [string]$Expected)`**
- Calls `Invoke-WebRequest` with `-UseBasicParsing` and a 2-second timeout.
- Requires HTTP 200.
- If an expected marker is supplied, checks the response body for that marker.
- Returns `Running` or `Unavailable`; endpoint exceptions are converted to `Unavailable`.

Endpoints:
- Ollama: `http://127.0.0.1:<ollama-port>/api/tags`, expected body marker `models`.
- WebUI: `http://127.0.0.1:<webui-port>/api/config`, expected marker `Open WebUI`.
- SearXNG: `http://127.0.0.1:<searxng-port>/`, expected marker `SearXNG`.

### `Write-JsonSnapshot([string]$Destination, [object]$Value)`

- Serialises the object to compact JSON.
- Writes a temporary file in the same directory using UTF-8 without BOM.
- If the destination exists, replaces it using `System.IO.File.Replace`.
- Otherwise moves the temporary file into place.
- Deletes any remaining temporary file in `finally`.

The temporary file is colocated with the destination so the replacement is on the same filesystem. The implementation was tested after an earlier call failed with an invalid null backup-path argument; a subsequent test reported `PASS: File.Replace succeeded`. The live monitor later published fresh status/activity snapshots successfully.

### `Publish-Activity([string]$State)`

Writes an atomic activity snapshot to `Workstation-Activity.json`:

```json
{"state":"Typing","checkedAt":"2026-11-03T17:03:58.7514840+00:00"}
```

An empty state is intentional: the tray does not treat it as an activity icon state, so normal Ready/Offline selection resumes. `checkedAt` is refreshed while an inference is active so the tray's short freshness window does not expire during a long response.

### `Process-OllamaLine([string]$Line)`

Recognises the observed Ollama log events:

- `llama-server completion request`: sets the active flag, selects `Thinking`, records the event time and publishes it.
- `n_gen\s*=`: sets active generation, selects `Typing`, records the event time and publishes it.
- `stop processing`: clears active state and publishes an empty activity state.

These labels are pragmatic UI labels. The log events do not expose private model reasoning or prove a distinct reasoning phase.

### `Read-OllamaLog`

- Checks whether `Ollama-stderr.log` exists.
- Opens it with `FileShare.ReadWrite` so Ollama can continue writing while the monitor reads.
- Tracks the current byte offset rather than rereading the whole file every poll.
- On first observation of a log, starts at the current end so historical inference events are not replayed.
- Detects truncation when the file length becomes smaller than the saved offset; resets its offset and activity state.
- Reads at most 65,536 bytes per pass to bound each polling operation.
- Decodes new data as UTF-8, appends it to a pending-line buffer and processes only complete newline-terminated lines.
- Clears an exceptionally long incomplete pending line above 262,144 characters.
- Disposes the file stream in `finally`.

**Encoding distinction:** An earlier experiment used PowerShell 5.1's `*>` redirection to create `Ollama-Debug-Test.log`; that particular file had a UTF-16LE BOM (`FF-FE`). The current v0.8 `Ollama-stderr.log` is produced through `Start-Process` redirection. Its first bytes were inspected on 2026-11-03 and began `74-69-6D-65...` (`time=...`), with no BOM. The active reader's UTF-8 decoding successfully detected live events. Do not conflate the two different capture files or assume every PowerShell redirection method has the same encoding.

### Main monitor loop

After configuration, the monitor defines:
- status and activity file paths under `$PSScriptRoot/runtime`;
- diagnostic path `Ollama-stderr.log`;
- health interval clamped to 1–60 seconds;
- URL endpoints;
- log offset, pending line, inference state and timestamps.

At startup it publishes an empty activity state to discard stale test data. Then, every 500 ms:
1. Reads newly appended Ollama log data.
2. If inference is active, clears it after a bounded 120-second event silence timeout, or refreshes the activity timestamp every 3 seconds.
3. When the health-check deadline is reached, probes all three endpoints and atomically writes `Workstation-Status.json`.
4. Sleeps 500 ms.

Health-check failures are caught so that they do not terminate the inference observer. The current monitor has broad silent catches around runtime file/health operations; improving error visibility is still outstanding.

### Monitor limitations and hardening still needed

- No monitor-side single-instance mutex has yet been implemented.
- No dedicated monitor diagnostic log or visible runtime error reporting has yet been verified.
- Multiple concurrent Ollama requests may interleave events; the present single active-state model is not a robust per-request tracker.
- A missed `stop processing` event is bounded by a 120-second inactivity timeout.
- Log replacement/rotation handling is basic (file length shrink is detected); same-length replacement and more complex rotation scenarios are not fully handled.
- The current line parser assumes UTF-8 for the current `Start-Process` diagnostic log. If capture method changes, re-check bytes and encoding.
- A monitor started after the log already contains content deliberately skips historical bytes on first attachment.
- If Ollama was already running without redirected diagnostics, the monitor cannot infer activity from a log that is not being written.
- Activity observation is optional and must never be treated as service health.

## 7. `AI-Workstation-Tray.ps1`: UI, mascot and process ownership

The v0.8 tray is based on the existing v0.7.1-style WinForms tray controller. The inspected source establishes the following functions and behaviours. Some details of the complete script have not been re-read in this session; do not invent additional function contracts.

### Startup and instance control

- Uses Windows Forms and `System.Drawing`.
- Creates a named Windows mutex `Local\AIWorkstationControllerTray` to prevent multiple tray controllers for the same Windows user/session.
- If the mutex is already owned, shows a message and exits.
- Defines `Start-HiddenScript(Path, ExtraArguments)`, which launches `powershell.exe` with `-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ...` and returns the `Start-Process -PassThru` process object.
- Loads the icon set once from the adjacent `icons` directory.
- Sets the initial icon to `Offline`.

### Mascot assets

The v0.8 `icons` directory was inspected on 2026-11-03 and contains all 20 expected files:

`analysing.ico`, `busy.ico`, `disconnected.ico`, `do-not-disturb.ico`, `error.ico`, `file-operation.ico`, `idle.ico`, `loading.ico`, `maintenance.ico`, `offline.ico`, `ready.ico`, `scanning.ico`, `starting.ico`, `stopping.ico`, `syncing.ico`, `thinking.ico`, `typing.ico`, `updating.ico`, `warning.ico`, `working.ico`.

The tray builds state names and filenames by lowercasing each state name and adding `.ico`. For example `Thinking` maps to `thinking.ico`, and `File-Operation` maps to `file-operation.ico`.

### Functions confirmed in source excerpts

**`Start-HiddenScript([string]$Path, [string]$ExtraArguments)`**
- Builds the PowerShell command line.
- Launches the selected script hidden.
- Returns a process object because it uses `-PassThru`.

**`Read-ActivitySignal`**
- Throttles file reads to roughly once per second.
- Reads `Workstation-Activity.json` under runtime/.
- Parses `checkedAt`, calculates age and accepts only fresh activity (approximately -5 to +10 seconds).
- Checks state against an allow-list including `Thinking`, `Typing`, `Working`, `Loading`, `Analysing`, `Updating`, `Syncing`, `File-Operation`, `Scanning`, `Idle`, `Warning`, `Disconnected`, `Busy`, `Maintenance` and `Do-Not-Disturb`.
- Ignores missing, invalid or partially written data.
- The tray's activity state is cleared before each read attempt, allowing normal service-state precedence when the signal is absent or stale.

**`Get-MascotState`**
- Gives operation phases priority: `Executing`/`Verifying` show `Starting` or `Stopping`.
- Shows `Error` when the operation failed.
- When all three services are `Running`, marks that the workstation has been ready before and returns the fresh activity state if present; otherwise returns `Ready`.
- When the desired state is intentionally `Offline`, returns `Offline`.
- If the services unexpectedly disappear after previously reaching Ready, or while desired state is Running, returns `Error`.
- Initial unknown/offline state returns `Offline` rather than automatically declaring a fault.

**`Set-MascotState([string]$State)`**
- Does nothing if the requested state is already displayed.
- Otherwise assigns the preloaded icon to `$tray.Icon` and records the current icon state.

**`Update-View`**
- Updates the status window's text and calls `Set-MascotState (Get-MascotState)` to refresh the mascot. This call is present in the inspected source.

**`Begin-Operation([string]$Action)`**
- Starts the service script through `Start-HiddenScript` with `-Action Start` or `-Action Stop`.
- Sets operation metadata and enters the operation/progress state. The full body should be consulted before modifying its exact verification logic.

### Tray timer and exit lifecycle

The inspected timer callback updates operation verification/status, then calls `Read-ActivitySignal` and `Update-View`. Therefore the source contains the intended activity-to-mascot path.

At application startup:
- starts one monitor child using `Start-HiddenScript $monitorScript ''`;
- stores its process object in `$script:monitor`;
- updates the view, makes the tray visible, starts the timer and runs the WinForms application loop.

In `finally`:
- stops and disposes the timer;
- stops the monitor process that this tray instance launched, if it is still running;
- hides/disposes tray and UI resources;
- disposes loaded icons;
- releases and disposes the tray mutex.

The tray therefore already has a basic monitor process ownership/cleanup pattern. It does **not** currently demonstrate automatic monitor restart if the child exits unexpectedly. A separate monitor mutex would still protect against manual duplicate launches and other launch paths.

### Current integration status

The tray source contains the activity reader, state mapping, icon loading and timer calls. The assets exist. However, on 2026-11-03 the active visible tray process was confirmed as v0.7.1, PID `6232`. The v0.8 monitor was tested independently. Thus v0.8's complete monitor-to-tray live icon change has not yet been demonstrated. Launch the v0.8 tray and perform an actual Open WebUI generation while observing the icon before claiming end-to-end success.

## 8. Runtime JSON contracts

### `Workstation-Status.json`

Example:

```json
{"Ollama":"Running","WebUI":"Running","SearXNG":"Running","CheckedAt":"2026-11-03T16:48:29.8741906+00:00"}
```

The health values are `Running` or `Unavailable`. `CheckedAt` is an ISO-8601 timestamp.

### `Workstation-Activity.json`

Example active signal:

```json
{"state":"Thinking","checkedAt":"2026-11-03T17:03:55.6564077+00:00"}
```

The state may be empty when there is no active inference. `checkedAt` is refreshed during activity.

### Atomic-write design

The monitor writes a same-directory temporary file, then replaces or moves it into place. This avoids readers seeing a partially written JSON document. The tray still catches parse/read failures defensively.

## 9. Process ownership and duplicate-process investigation

The following process investigation occurred on 2026-11-03:

- 11 monitor PowerShell processes were found:
  - 3 from `v0.6`;
  - 4 from `v0.7`;
  - 2 from `v0.7.1`;
  - 2 from `v0.8.0-dev`.
- The two v0.8 monitor PIDs were `23848` and `8628`. Both were stopped.
- A later single v0.8 monitor was manually launched for the live inference test.
- The two original v0.8 processes had parent PID `9264`; that parent was a PowerShell process whose parent was Windows Explorer. This did not establish that the tray had launched them.
- The tray source contains exactly one explicit monitor startup call at startup: `$script:monitor = Start-HiddenScript $monitorScript ''`.
- The tray stores the returned process object and stops that child in its `finally` block.
- The tray itself uses a mutex. The monitor does not yet have a confirmed equivalent.

Do not blindly terminate all PowerShell monitor processes. They belong to different version directories and may be associated with older tray sessions. Identify full command lines first. The older version monitors were left alone during the v0.8 investigation.

## 10. Test record: 2026-11-03

### Confirmed

1. `Workstation-Service.ps1` was replaced with a diagnostics-enabled version and PowerShell syntax validation returned `PASS: PowerShell syntax valid`.
2. A direct invocation was initially blocked by the interactive execution policy. A one-off PowerShell invocation using `-ExecutionPolicy Bypass` was then used.
3. The service started WebUI successfully.
4. `Ollama-stderr.log` and `Ollama-stdout.log` were created and grew during operation.
5. `Ollama-stderr.log` contained `level=DEBUG`, confirming debug logging was active.
6. `Workstation-Monitor.ps1` syntax validation returned `PASS: Monitor syntax valid`.
7. The monitor's JSON atomic replacement was tested; a later test returned `PASS: File.Replace succeeded`.
8. Health snapshot showed all three services `Running`.
9. The live v0.8 activity file was sampled during a long Open WebUI prompt. It showed `Typing`, then an empty state after completion, followed by `Thinking` and `Typing` for another request.
10. The v0.8 icon directory contained all 20 expected `.ico` files.
11. The tray source was inspected and shown to load the icons, read activity JSON, select a mascot state, call the state update during timer refresh, launch one monitor child, and stop that child on tray exit.
12. The active tray process was identified as v0.7.1 PID `6232`, not v0.8.

### Not yet verified

- v0.8 tray startup and live mascot response to the v0.8 monitor.
- Whether v0.8 tray status window and all Start/Stop paths remain regression-free after recent edits.
- Monitor single-instance protection.
- Dedicated monitor error log and actionable error reporting.
- Behaviour for simultaneous inference requests, cancelled prompts, lost completion lines, log rotation/replacement and Ollama restart.
- Whether the monitor can automatically detect and report that Ollama was started without diagnostic redirection.
- Cross-machine portability.

## 11. Known unrelated Open WebUI search configuration

A local Open WebUI compatibility adjustment was previously made: `models.default_params = {"function_calling":"legacy"}` in `/app/backend/data/webui.db`, followed by restarting the `open-webui` container. Gemma web search worked in a new chat after this adjustment. Qwen was not reconfirmed. This is a local, version-sensitive workaround, not a controller feature. Back up data and retest after Open WebUI upgrades.

## 12. Next development sequence

Recommended engineering investigation order:

1. **End-to-end v0.8 tray test:** ensure the manually launched v0.8 monitor is stopped, close the v0.7.1 tray normally, then launch `v0.8.0-dev\AI-Workstation-Tray.ps1`. Confirm the tray starts exactly one v0.8 monitor. Do not stop AI services.
2. Submit a prompt through Open WebUI and observe whether the v0.8 tray icon changes to Thinking/Typing and returns to Ready.
3. If it does not change, inspect the live v0.8 tray's activity JSON path, timestamp freshness, state allow-list and timer callback. Do not assume the icon assets are missing; all expected assets were found.
4. Add monitor-side single-instance protection, preferably a named mutex with clear acquisition/release semantics and a useful log/message when another instance owns it. Test manual duplicate launch.
5. Add dedicated monitor diagnostics. Replace broad silent catches with bounded, useful logging while ensuring transient endpoint errors do not terminate the monitor. Avoid logging secrets or excessive repetitive noise.
6. Add monitor child liveness handling to the tray if appropriate; decide whether to report a monitor fault or restart it. Do not create restart loops.
7. Test service Start/Stop, tray Exit (which should stop only its monitor), intentional offline state, unexpected service loss, activity expiry, long generation, cancelled requests and Ollama restart.
8. Only after the above, update the release status and consider v0.8 complete.
9. Keep the v0.9 dashboard redesign separate from v0.8 reliability work.

## 13. Rollback and release hygiene

- Preserve `v0.7.1` unchanged as the working rollback baseline.
- Keep `v0.8.0-dev` isolated until regression testing passes.
- Back up scripts before edits; prefer complete reviewed replacements or small, explicit patches.
- Do not commit local `config.json`, logs, runtime JSON, credentials, secrets or absolute machine paths.
- Add a sanitised `config.example.json`, `.gitignore`, licence and Docker image pin/backup policy before public release.
- Do not label v0.8 released while end-to-end tray integration remains unverified.

## 2026-11-03 working UI checkpoint — implementation and tests

### Current source identity

The last user-tested development build included the resizable mascot UI. Intermediate development-only filenames and pre-dashboard backups are not part of the published source tree. The v0.7.1 version remains the historical rollback baseline.

### New UI functions and state

- `Get-MascotPngBitmap([string]$Path)` validates the ICO header/directory, scans embedded PNG signatures, selects the highest-pixel-count PNG, copies its bytes into a memory stream, decodes to a standalone `System.Drawing.Bitmap` and closes temporary image/stream resources.
- `$script:mascotBitmaps`: keyed bitmap cache for the 20 named states. Loaded at initialization; disposed during normal tray shutdown.
- `Set-MascotState([string]$State)`: changes `$tray.Icon` and `$mascot.Image` together; avoids redundant changes by checking `$script:currentIconState`.
- `Update-StatusLayout`: responsive WinForms layout function called on resize. Repositions labels, service rows, progress panel and buttons; scales mascot from 64 to 128 px based on available height. At sufficiently large height, mascot gets a centered area and centered labels. Uses `$script:layoutInProgress` guard.
- `Set-OperationLayout([bool]$Show)`: preserves progress-only-during-operations behavior and adjusts form client height by 58 pixels when changing visibility; invokes layout refresh. `$script:operationLayoutVisible` tracks current mode.
- UI controls: `$form`, `$heading`, `$overall`, `$mascot` PictureBox, `$mascotTitle`, `$mascotSubtitle`, `$separator`, `$serviceRows`, `$activity`, `$openButton`, `$startButton`, `$stopButton`, `$progressPanel`, `$progressLabel`, `$progressBar`.

### Diagnostic timeline and evidence

1. Testing confirmed end-to-end v0.8 tray activity: “IT WORKS> he is changing to the C and the typing animations and stuff!” This establishes real inference-driven mascot changes, not merely source inspection.
2. A later tray instance disappeared. `Get-CimInstance Win32_Process` showed no tray process but multiple monitor processes; Windows event query returned no matching event. Root cause unknown. The controller was relaunched with PowerShell output piped to `Tee-Object`; it reappeared and the status window showed services running normally. No captured error was reported.
3. A minimalist grey UI iteration showed a corrupted square in the mascot PictureBox. `Icon.ToBitmap()` and `Graphics.DrawIcon()` were not sufficient.
4. Inspection of `ready.ico` found: six PNG entries (16/24/32/48/64/128 px). Extracting the 128 px PNG bytes directly and opening the resulting PNG showed the correct mascot. A subsequent script replacement displayed the mascot correctly in the grey window.
5. Resizable-window behaviour was subsequently implemented. The resizable script passed PowerShell syntax parsing, launched and was reported to enlarge the mascot. **Do not infer that Start/Stop was re-tested after this UI change.**

### Unresolved reliability and QA tasks

- Fresh process inventory and careful orphan monitor cleanup, without touching Ollama or Docker services.
- Prevent duplicate monitors (tray mutex only prevents duplicate trays, not independent monitor instances).
- Record unhandled tray exceptions and monitor failures to a dedicated diagnostic log.
- Verify tray exit disposes its owned monitor; investigate unexpected prior exit.
- Regression-test Start, Stop, operation progress, failure/timeouts, monitor restart, service health, inference activity, and resize during operation.
- Test repeated resize/close/reopen cycles and long-running stability; then package launch/startup UX.

### Recommended regression test sequence

1. Verify active file version and the pre-dashboard backup exist (read-only).
2. Run PowerShell 5.1 parser against active script; report parser errors if any.
3. Launch from a visible PowerShell window using `-NoProfile -STA -ExecutionPolicy Bypass -File`; don't create another tray if one already runs.
4. Confirm status and live mascot, then test resize; separately test Start/Stop after agreeing that interruption is acceptable.
5. Gather fresh monitor command lines before cleanup. Never reuse historical PIDs.

**Naming caution:** `v0.8.1` is a convenient name for the UI iteration, not a separate published release or confirmed directory. The actual active directory remains `v0.8.0-dev`.


## Public repository preparation and subsequent reliability findings (2026-11-03)

The public repository is staged separately from the live development directory. Its distributable core is the tray, monitor and service PowerShell scripts, the script-relative VBS launcher, 20 icon assets, example activity JSON, a sanitised `config.example.json`, and public documentation. The older `Start-AI.ps1` launcher is intentionally excluded because it hardcodes a machine-specific Ollama path and does not manage SearXNG.

The public configuration must be copied to `config.json` by the operator. `config.json`, runtime status/activity JSON, logs, old UI backups and internal session handovers should not be committed. Verify `.gitignore` with Git before the first commit; a filesystem listing alone does not establish what Git will track.

**Reliability incident:** Two unexpected tray exits were reported, both noticed while interacting with a PowerShell Commands window. One captured exception was `System.Management.Automation.PipelineStoppedException` in a `System.Windows.Forms.Timer.OnTick` callback. The current tray source uses a 200 ms WinForms timer. This establishes the location of the observed exception, **not** the initiating cause. The hypothesis of host/pipeline lifecycle interference remains unproven.

**Process inventory:** A later inventory found ten concurrently running monitor processes: three from v0.6, four from v0.7, one from v0.7.1, and two from v0.8.0-dev. A command targeting only matching monitor-script processes printed a stop attempt for all ten. This establishes accumulated orphan/duplicate monitors, but does not prove they caused either tray exit. Always refresh process identity before taking action.

**Launch experiment:** Starting the tray with `Start-Process powershell.exe -ArgumentList ...` was reported to be fine in a short follow-up; this is insufficient evidence for a permanent fix.

**Next engineering work:** capture the complete controller startup/exit path and timer exception details; review event handlers and host/pipeline lifetime; add diagnostic logging that survives abnormal exits; enforce monitor single-instance/ownership and robust cleanup; then run repeated interactive and long-duration tests. Preserve the working grey UI and live mascot while making targeted changes.

**Release gate:** inspect Git's staged file list, ensure no sensitive paths/secrets, verify first-run instructions on a separate machine if possible, select a licence with appropriate asset rights, and do not call the build stable until the crash and monitor lifecycle issues are resolved or clearly disclosed.

## Monitor reliability checkpoint (2026-11-03)

- Monitor ownership supervision and duplicate-monitor protection were implemented in earlier commits.
- Tray diagnostic logging and timer exception handling were added in commit 5941030.
- Monitor diagnostic logging and duplicate health-error suppression were added in commit 01977d6.
- Monitor logging records configuration failures, unexpected main-loop exceptions, and distinct health-check failures.
- Repeated identical health-check errors are suppressed until a successful check resets suppression or a different error occurs.
- Validation: PowerShell 5.1 syntax passed; isolated logger and actual health-handler tests passed; staged whitespace check passed.
- Live regression: normal tray exit stopped its monitor; relaunch produced one tray and one correctly parented monitor; Ollama, Open WebUI and SearXNG reported Running.
- Live health snapshots continued updating; no new monitor diagnostic errors were observed after relaunch.
- Remaining limitations: the original intermittent PipelineStoppedException has no confirmed root cause or fix; activity-event behaviour, failure paths, and long-duration stability require further testing.


## Tray lifecycle diagnostics validation (2026-11-03)

### Candidate validation

- Added C# lifecycle diagnostics to the isolated tray candidate.
- Registered AppDomain UnhandledException and ProcessExit handlers.
- Added explicit startup, message-loop, exit and cleanup lifecycle events.
- Removed WinForms ThreadException interception to avoid changing default UI exception handling.
- Preserved the original tray script unchanged.
- PowerShell syntax and UTF-8 BOM checks passed.
- C# helper compilation and isolated logging tests passed.

### Live regression results

- Candidate launched successfully three consecutive times.
- All three instances acquired the single-instance mutex.
- All three entered the Windows Forms message loop.
- All three exited normally.
- All three completed monitor cleanup.
- All three recorded PROCESS_EXIT.
- No orphan tray or monitor processes remained after shutdown.
- Ollama, Open WebUI and SearXNG remained running.
- Mascot and status UI behaved normally.

### Exception handling tests

- Isolated PowerShell exception boundary test passed.
- Controlled exception details were written to the diagnostic log.
- Separate Windows Forms timer harness successfully caught a controlled Tick event exception.
- Timer test message loop returned normally.
- These tests validate the exception-handling pattern, not reproduction of the original PipelineStoppedException.

### Remaining work

- Review and approve the candidate for installation.
- Preserve a recoverable pre-installation backup.
- Test the installed candidate under normal interactive use.
- Investigate the original intermittent PipelineStoppedException if it recurs.
- Conduct longer-duration stability testing.
- Do not declare the controller stable solely on the basis of successful lifecycle tests.

## Lifecycle diagnostics installation validation (2026-11-03)

### Installation

- Reviewed and approved the lifecycle-instrumented tray candidate.
- Verified the original tray script and pre-lifecycle backup were byte-for-byte identical before installation.
- Confirmed no tray instances were running before installation.
- Installed AI-Workstation-Tray.candidate.ps1 as AI-Workstation-Tray.ps1.
- Verified installed SHA256 matched the tested candidate:
  22416FC1CD3192C2A1F618A2FFB61047EA3DCBE2CEAA5C8698EF96D728F53977
- Installed PowerShell syntax validation passed.
- Pre-lifecycle rollback backup retained.

### Installed-version validation

- Launched through the normal Launch-AI-Workstation.vbs entry point.
- Lifecycle diagnostics initialised successfully.
- Single-instance mutex acquired successfully.
- Windows Forms message loop entered normally.
- Monitor process launched and was correctly parented to the tray process.
- Ollama confirmed Running.
- Open WebUI confirmed Running.
- SearXNG confirmed Running.
- Health snapshot was fresh at the time of inspection.
- Tray icon and mascot interface operated normally during interactive testing.
- No UI problems observed during this test.

### Remaining work

- Complete normal shutdown testing of the installed version.
- Verify lifecycle cleanup and absence of orphan processes.
- Continue longer-duration stability testing.
- Monitor for recurrence of the original PipelineStoppedException.
- Original intermittent failure remains without a confirmed root cause or definitive fix.
- Retain rollback backup until installed-version validation is complete.

### Installed-version shutdown validation

- Installed controller PID 15104 exited through the normal tray menu.
- EXIT_REQUESTED recorded successfully.
- MESSAGE_LOOP_RETURN recorded successfully.
- CLEANUP_BEGIN recorded successfully.
- CLEANUP_COMPLETE recorded successfully.
- PROCESS_EXIT recorded successfully.
- All five lifecycle events occurred in the expected order.
- No orphan tray or monitor processes remained.
- AI services were left running.
- Normal installed-version startup and shutdown validation passed.
