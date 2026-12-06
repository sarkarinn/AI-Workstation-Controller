# AI Workstation Controller — Development and Architecture Guide

**Documentation date:** 2026-11-03  
**Known working baseline:** `v0.7.1`  
**Active development directory:** `v0.8.0-dev` (contains the v0.8.1-style UI iteration)  
**Next priority:** reliability and regression tests; no committed v0.9 scope

This document describes the architecture, file responsibilities, function responsibilities and observed test results. It is intended to let a developer understand the system without relying on chat history.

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

## Related project boundaries

AWC owns the existing service lifecycle. AI-Lab owns guest provisioning and tool profiles. OpenHands is the active coding agent in Docker. The earlier AI-Lab-Conductor prototype demonstrated VM job lifecycle and exports. OpenHands inside the VM remains a separate milestone. Ollama stays on the Windows host for the first lab milestone. Keep durable knowledge outside guest reset and disposable cleanup boundaries.


## Memory integration checkpoint

Self-hosted Mem0 runs outside AI-Lab. The optional OpenHands pilot profile can save and recall project facts through an authenticated MCP adapter. A bounded scratch watcher can capture a verified test command after a job. Mem0 owns the dashboard and memory management.


## Historical Memory Review tray candidate

The ignored candidate under backups/memory-review adds a Memory Review tray item only when the optional memory_review.enabled setting is the JSON boolean true. It launches the existing local Conductor review window. It does not start Mem0 or Ollama. Keep real paths in private config.json. Missing or invalid configured paths show an error when the item is selected.

The candidate inherits the pending local tray timeout fix. Windows PowerShell 5.1 parsed it, and a WinForms menu test verified opt-in visibility, quoting for paths with spaces, and duplicate launch suppression with a simulated launcher. A separate Windows PowerShell 5.1 tray preview then opened the real Memory Review window once on two clicks and exited with CLEANUP_COMPLETE. The preview used a private mutex, test data directories, a stub monitor, and a disabled service script. The candidate was approved and deployed locally. The normal launcher started the tray and its monitor. The live click from the installed tray is pending.


## Shared Ollama candidate

The optional memory_ollama_port tray setting forwards the port to the local Memory Review window. Without it the default remains 11507. Windows PowerShell 5.1 verified default and invalid-port behavior and opened the real review window using 11434. The two ignored candidate JSON files align the tray and Conductor with the active Ollama port while preserving their workspace directories. No active file was replaced.

Before rollout, verify both qwen3.5:9b and all-minilm:22m are present on the chosen Ollama endpoint. Back up the tray script, config and Conductor profile, then install and check them together after approval. The installed Open WebUI tool registration remains separate.
## Reproducibility checkpoint

The portable tray and optional agent stack have separate setup boundaries. The tray remains a small Windows service controller. Preserve the existing first-run detection path and keep optional setup and recovery outside the tray.

| Component | Verified on the development workstation | Still needed for a repeatable setup |
| --- | --- | --- |
| Controller | Portable launcher, optional infrastructure rows, dashboard shortcut, persistent AI-Lab controls and guest readiness | Fresh Windows setup with standard dependencies, a documented optional configuration path, and a live cold boot check of the Loading display |
| OpenHands Docker | Local Ollama coding and selective offline recovery of profiles, conversation history and workspace files | Pinned Compose definition, named volumes, and repeatable backup and restore including the supported state scope |
| Mem0 | Authenticated local dashboard, OpenHands save and recall, and bounded scratch capture with restart and deletion checks | Pinned deployment inputs, generated credentials, documented migration/restore, and explicit opt-in capture per project |
| OpenHands in AI-Lab | Independent persistent QCOW2, console-verified SSH host key, hashed offline install, authenticated backend, forwarded host Ollama, and an API-submitted guest edit, passing test and hash-verified Windows export | Canvas browser submission and one repeatable setup of the pilot from fresh inputs |

Package the verified workflows in small steps. Pin the base image, dependencies and artifact hashes. Generate lab identities, host-key trust records and API credentials on the target machine. Keep the VM disk, OpenHands state, Mem0 data and user exports separate from rebuildable inputs. Use placeholders for workstation paths and run a preflight for prerequisites, storage and occupied ports. Preserve the existing portable launcher as the controller entry point.

The first reproducibility acceptance test is a new isolated installation without reusing this workstation's private configuration, keys, Docker volumes, or guest disk. Follow the documented steps, run one job, export one artifact, then restart and recover it. Record the host and guest prerequisites and any manual decisions discovered during the run. Publish setup claims only after the relevant path passes.
### Rebuild inputs and ownership

Keep the portable controller usable with only its core services. Provision OpenHands, Mem0 and AI-Lab as optional components with their own setup and rollback instructions.

| Component | Rebuild inputs | Generate or retain separately |
| --- | --- | --- |
| Controller | Source revision, launcher, icons and documented config defaults | Detected Ollama and container settings, logs and optional endpoints |
| OpenHands Docker | Canvas 1.35.0 image digest, Compose definition and the local Ollama model profile template | Named workspace and state volumes, local session credential |
| Mem0 | Upstream source revision, Compose port override, local model configuration and versioned adapter source | PostgreSQL data, authentication keys, selected memory scope and backups |
| OpenHands Ubuntu pilot | Ubuntu image checksum, pinned QEMU image, lab seed and lifecycle scripts, verified wheel bundle and launcher | New lab identity, seed ISO, console-verified host key, backend key, guest disk and exports |

### Ubuntu pilot rebuild order

1. Preflight Windows, Docker with Linux containers, OpenSSH, PowerShell 7.4 for the pilot launcher, available storage, and unused local ports. Keep Ollama on the host and verify the target model is present.
2. Stage the Ubuntu x86-64 QCOW2 and verify its checksum before copying. Build a fresh seed and an independent pilot disk with New-AILabDisk.ps1 -Mode Persistent -DiskSizeGiB 12. After first boot, confirm cloud-init has grown the guest root filesystem. Generate a fresh SSH identity and record the guest host key from its trusted console at first boot.
3. Stage OpenHands Agent Server, SDK and tools at 1.59.0 for Linux Python 3.12. Preserve the resolved 195-wheel bundle and its SHA-256 manifest. Use the AI-Lab bundle verifier before transfer and verify the manifest again inside Ubuntu before the offline install. Rebuilding a source-only wheel can change its byte hash, so a rebuilt bundle needs a new manifest and an offline install check.
4. Install as the unprivileged lab user. Generate a separate backend key, then start the loopback backend over SSH and reverse-forward Windows Ollama. The private pilot launcher can verify and reuse an existing tunnel. A fresh launcher startup is still an acceptance check.
5. Submit a scratch job from Canvas, verify its guest hostname and test output, export one file and compare hashes. Shut down and restart the pilot, then confirm the file and conversation can still be recovered.

For the current pilot, the base Ubuntu image SHA-256 is 04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94 and the 195-wheel checksum manifest SHA-256 is ab55c34e2d6872dee18ab93e69e88aec9df4992bed346e6cb9b3ac7aa8c45337. The image and manifest are staged locally. The AI-Lab dependency lock records 194 exact published wheels and the pinned source archive for func_timeout 4.3.5. The fetch helper verified all 195 upstream files in an empty directory and verified them again on rerun. AI-Lab documents a controlled rebuild of the source-only wheel and includes a replacement manifest that passed verification of all 195 wheels. Canonical's [dated release checksums](https://cloud-images.ubuntu.com/releases/noble/release-20261017/SHA256SUMS) identify the exact Ubuntu base image. The replacement wheelhouse passed offline installation in a fresh isolated Ubuntu lab. An authenticated OpenHands API job using host Ollama with Gemma created and ran proof.py. The Windows export matched its guest SHA-256. A clean shutdown and restart preserved the workspace artifact and conversation state. The first Qwen attempt emitted a command as text and required a model retry. The test used the same Windows host with a new disk, SSH identity and backend key. Canvas browser submission and setup on another host remain unverified. Keep workstation-specific values in private configuration.

## Graphical AI-Lab and live feedback

The isolated OpenHands rebuild, export and restart check is complete on the development workstation. Canvas browser submission and a clean setup on another Windows host remain release checks. The graphical milestone can proceed in a separate lab profile while those checks remain open.

The long-term goal is for a local model to operate its own VM and play alongside a human from a separate game client. Chess is a turn-based proof. Project Zomboid, Warcraft II and Goat Format Yu-Gi-Oh! are examples of the longer-term multiplayer target. Forbidden Memories is an example of sustained single-player work.

1. Prove a reproducible graphical Ubuntu profile on a separate lab disk. Keep the current isolated networking model. Evaluate QEMU VNC with an existing browser viewer such as noVNC. Keep the raw VNC socket private and the authenticated viewer on Windows loopback. Pin the image and viewer inputs and record the setup and teardown.
2. Prove observation before wiring the tray. Confirm that the view tracks the correct VM, that keyboard, pointer and clipboard input cannot reach it through the watch path, and that closing the viewer leaves the lab running. Enforce the input restriction at the server or protocol boundary in addition to the browser setting. Then add a tray entry named **Watch AI-Lab** that opens the local viewer when available.
3. Evaluate an existing desktop agent against a known GIMP task with local Ollama. Follow with a sunny beach sketch drawn through the GUI. Record actions, timings, the visible result, and any revision after the agent inspects its canvas. Use those results to decide what to reuse before writing a custom game controller.
4. Test feedback on the same active desktop-agent session. Start with existing chat beside the viewer if it can target that session. Ask for status and then send a change such as adding an umbrella. Record when it was accepted, when the agent acknowledged it, and whether the drawing changed. Keep chat separate from guest input. Human keyboard and mouse takeover is outside this milestone.

The staged OpenHands 1.59.0 source includes a conversation question endpoint and a message endpoint. A normal message stops the active OpenHands goal loop, so that route alone does not establish mid-run steering. Verify delivery and acknowledgement against the selected desktop agent before promising live feedback. If it only supports messages between tasks, document that behavior explicitly.

[QEMU VNC security](https://www.qemu.org/docs/master/system/vnc-security.html) · [noVNC embedding options](https://github.com/novnc/noVNC/blob/master/docs/EMBEDDING.md)

### Graphical profile validation

The AI-Lab candidate records graphical opt-in in a new persistent lab manifest. It adds a QEMU VNC Unix socket inside the container and retains network isolation, the base QEMU command and existing disk mounts. PowerShell parsed both changed scripts, Compose rendered all profiles, and a separate unbooted disk verified the opt-in manifest. The pinned QEMU image returned an RFB 3.8 greeting in a paused, diskless probe. Next, provision a separate guest desktop and prove the viewer blocks input before adding the tray command.

### Screenshot-only viewer candidate

The first viewer uses repeated PNG captures over a private QEMU monitor socket. The browser never connects to VNC or QMP. A token-protected Windows loopback process exposes only the viewer page and frame requests. The paused QEMU probe returned a PNG, rejected input POSTs and unauthorized frame requests, and remained running after the viewer exited. This validates the transport before a graphical Ubuntu desktop is provisioned. Measure actual refresh performance with a live guest before considering a higher-frame-rate viewer.

### Continuous graphical stream

Replaced one-second browser polling with a multipart PNG stream backed by one private QMP connection. The network-isolated synthetic VGA guest delivered ten frames in 0.63 seconds. A keypress injected separately through QEMU changed its display. HTTP input POST, invalid Host and missing token were rejected. The viewer exited without shutting down the guest. No existing labs changed. Next verify in a real graphical Ubuntu session, measure browser rendering and test agent-generated pointer and keyboard actions.

### Offline desktop provisioning checkpoint

Locked 185 Ubuntu desktop packages with official URLs and SHA-256. Fresh downloads matched every hash. The seed preparer staged the bundle and rejected a corrupt package. The corrected read-only seed installed Xorg, Openbox, xterm and xdotool offline in the proof guest. Edge decoded the live Ubuntu boot console at 720x400. The installed desktop could not render because Xorg reported no screens with the default VGA device. The guest kernel has virtio_gpu. The next test is to add VirtIO VGA to the opt-in graphical profile, gracefully restart only the proof guest and verify a guest-local pointer and keyboard action in the browser.


## 2026-11-06 — Reproducible OpenHands workspace and Git baseline (Steps 73–85)

### Proven environment and scope

- Windows host: Windows 10 Home; commands below were run from Windows PowerShell unless explicitly identified as instructions given to OpenHands Agent Canvas.
- Docker container: `openhands-canvas`. Agent Canvas has its own terminal tool; the terminal command is executed by the agent, not by the user manually typing a host command.
- Live repository, **not to be modified by the agent**: `E:\Git\github\AI-Workstation-Controller`.
- Isolated development repository: `E:\Git\openhands-workspace\AI-Workstation-Controller`.
- Portable Git executable: `E:\Git\PortableGit\cmd\git.exe` (not assumed to be on `PATH`).
- Baseline root commit: `80480e0`, branch `master`, message `Baseline: isolated AWC development workspace before AI edits`.
- Prior milestones: OpenHands independently ran Windows `whoami` through restricted SSH as `desktop-il9thkb\agentic-developer` and listed the isolated Windows development directory (agent reported exit code 0). This is separate from the direct-bind-mount write described below.

### Step 73 — Inspect actual Docker mounts (read-only)

```powershell
 docker inspect openhands-canvas --format '{{json .Mounts}}'
```

Observed mounts (the Docker volume identifiers are host-generated and need not match on another installation):

| Type | Source | Container destination | Writable |
| --- | --- | --- | --- |
| Docker volume | Docker-managed volume | `/projects` | Yes |
| Docker volume | Docker-managed volume | `/home/openhands/.openhands` | Yes |
| Windows bind | `E:\Git\openhands-workspace` | `/home/openhands/workspace/awc-experiments` | Yes |

The **live** repository was not directly bind-mounted in this output. This is **not** proof that all routes to the live repository are blocked. The Docker bind mount is a separate write path and does not authenticate as `Agentic-Developer`; Windows SSH ACL restrictions alone do not govern it. Windows OpenSSH configuration, network exposure, parent-directory permissions, and the durability of in-container package installs remain independent concerns.

### Step 74 — Verify the bind mount is readable (read-only)

A descriptive Windows ↔ Linux path diagram was accidentally pasted into PowerShell; PowerShell printed `CommandNotFoundException` for labels such as `Windows:` and `Linux:`. These errors did not perform any intended filesystem operation. The corrected command was:

```powershell
 docker exec openhands-canvas ls -la /home/openhands/workspace/awc-experiments/AI-Workstation-Controller
```

Observed: `total 284`; application scripts, README, DEVELOPMENT, CHANGELOG, `SESSION-HANDOVER.md`, `icons/` and `tests/` were listed. The listing showed owner/group `root root` and permissions `drwxrwxrwx` / `-rwxrwxrwx` on the mounted directory/files. This is the Linux mount view; it is not a substitute for a host-side ACL audit.

### Steps 75–77 — First AI-initiated write, independent verification, cleanup

In the **OpenHands Agent Canvas conversation**, the user instructed the agent to use its terminal tool for this exact command and no other operations:

```bash
printf 'AWC-AGENT-WRITE-TEST\n' > /home/openhands/workspace/awc-experiments/AI-Workstation-Controller/awc-agent-write-test.tmp
```

The Canvas interface first displayed the error `Your last response did not include a function call or a message. Please use a tool to proceed with the task.` three times. Subsequently the agent returned `Write test file to isolated development repository` and `Exit Code: 0 (Success)`. This is evidence of a successful reported tool execution, **not** evidence that tool calls are always reliable.

The user independently verified the file on **Windows**:

```powershell
Get-Content "E:\Git\openhands-workspace\AI-Workstation-Controller\awc-agent-write-test.tmp"
```

Observed output: `AWC-AGENT-WRITE-TEST`.

Cleanup command:

```powershell
Remove-Item "E:\Git\openhands-workspace\AI-Workstation-Controller\awc-agent-write-test.tmp"
```

User reported no output or error, consistent with successful removal. A separate post-deletion file-existence check was **not** recorded. No application source file was changed by this test.

### Steps 78–85 — Independent Git history and clean baseline

The initial read-only Git status check returned `fatal: not a git repository (or any of the parent directories): .git`. The user then ran:

```powershell
& "E:\Git\PortableGit\cmd\git.exe" -C "E:\Git\openhands-workspace\AI-Workstation-Controller" init
```

Observed: `Initialized empty Git repository in E:/Git/openhands-workspace/AI-Workstation-Controller/.git/`, with a default branch naming hint (`master`). This repository is independent of the live source repository; no remote was configured or verified during these steps.

Read-only `.gitignore` inspection:

```powershell
Get-Content "E:\Git\openhands-workspace\AI-Workstation-Controller\.gitignore"
```

Observed ignore rules included `/config.json`, `/SESSION-HANDOVER.md`, runtime outputs, `*.log`, `*.tmp`, backups, editor files and Windows metadata. **Important:** ignoring files does not prevent a privileged agent or direct mount from reading them and does not scan committed content for secrets.

Enumerate untracked, non-ignored files:

```powershell
& "E:\Git\PortableGit\cmd\git.exe" -C "E:\Git\openhands-workspace\AI-Workstation-Controller" ls-files --others --exclude-standard
```

The list contained the tray and service scripts, public documentation, GPL license, example JSON, icons and `tests/Launcher.Smoke.ps1`; private `SESSION-HANDOVER.md` and `config.json` were absent. The earlier assistant miscounted the eligible files as 31; Git later authoritatively counted **33**.

Stage and inspect:

```powershell
& "E:\Git\PortableGit\cmd\git.exe" -C "E:\Git\openhands-workspace\AI-Workstation-Controller" add .
& "E:\Git\PortableGit\cmd\git.exe" -C "E:\Git\openhands-workspace\AI-Workstation-Controller" diff --cached --stat
```

Observed: `33 files changed, 3320 insertions(+)`; 19 `.ico` assets were included. Git warned that LF would be replaced by CRLF in several working copies if Git next rewrote them. No Git line-ending setting was changed. The staged stat checks inventory, not the absence of embedded secrets.

Commit (local only):

```powershell
& "E:\Git\PortableGit\cmd\git.exe" -C "E:\Git\openhands-workspace\AI-Workstation-Controller" -c user.name="AWC Development" -c user.email="awc-development@localhost" commit -m "Baseline: isolated AWC development workspace before AI edits"
```

Observed: `[master (root-commit) 80480e0] Baseline: isolated AWC development workspace before AI edits`; `33 files changed, 3320 insertions(+)`.

Verify clean working tree:

```powershell
& "E:\Git\PortableGit\cmd\git.exe" -C "E:\Git\openhands-workspace\AI-Workstation-Controller" status --short --branch
```

Observed: `## master` only. This was the verified state **immediately after the baseline commit**, before subsequent documentation replacements.

### Subsequent documentation repair — preserve the authoritative baseline

After Step 85, an assistant-generated replacement of the three public documents was copied into the isolated working tree. `git status --short` showed all three modified. They were staged, but `git diff --cached --stat` showed **231 insertions and 246 deletions**; the same totals appeared with `--ignore-space-at-eol`. A full diff excerpt proved actual historical `CHANGELOG.md` sections (including the 2026-11-04 source beta and 2026-11-03 tray diagnostics) had been removed. **The user did not commit this flawed replacement.** The user ran `git restore --staged README.md DEVELOPMENT.md CHANGELOG.md` to unstage it without discarding the working copies.

The user exported the baseline documents from commit `80480e0` using:

```powershell
& "E:\Git\PortableGit\cmd\git.exe" -C "E:\Git\openhands-workspace\AI-Workstation-Controller" archive --format=zip --output="E:\Git\AWC-Documentation-Baseline.zip" HEAD README.md DEVELOPMENT.md CHANGELOG.md
```

That ZIP is the **authoritative input** for the corrected replacements. The repair must preserve all original lines and insert new material, not overwrite the historical sections. Verify a repaired copy **before** committing with `git diff -- README.md DEVELOPMENT.md CHANGELOG.md` and inspect deletions; do not infer correctness from the number of changed lines alone. `SESSION-HANDOVER.md` is private and ignored, so it is not included in the Git baseline ZIP.

### Next development phase — not yet completed

1. Copy the verified repaired documents into the isolated workspace; inspect the Git diff before staging/committing them. Do not modify the live repository.
2. Ask OpenHands to **inspect** the application source and propose one small, reversible reliability improvement without editing any files.
3. Review the proposal and affected files before permitting one bounded agent-initiated edit; inspect the Git diff and run the relevant PowerShell smoke tests.
4. Treat any eventual source promotion to the live repository as a separate, user-approved operation.
5. Resolve the intermittent Canvas empty-response/tool-call errors and audit Docker/SSH security and provisioning before claiming a durable or fully isolated production setup.


## 2026-11-06 — OpenHands agent reliability, timeout and recovery

### Scope and evidence

This section records **observed** operations on the experimental OpenHands Agent Canvas container `openhands-canvas`, not the live AWC application. The agent was instructed to inspect these six files **read-only**:

1. `AI-Workstation-Tray.ps1`
2. `Workstation-Monitor.ps1`
3. `Workstation-Service.ps1`
4. `Initialize-AI-Workstation.ps1`
5. `Launch-AI-Workstation.vbs`
6. `tests/Launcher.Smoke.ps1`

The agent inspected only two files, summarised the README, and stopped without fulfilling the six-file task. A subsequent run reported `litellm.Timeout: LLM hard timeout after 120 seconds`. These are **separate symptoms**; a longer timeout has not yet demonstrated reliable file inspection or instruction following.

Environment at investigation: Windows 10 with Docker Desktop/WSL2; Agent Canvas v1.35.0, OpenHands SDK v1.59.0; Ollama executable `E:\Ollama\app\ollama.exe`; local model `qwen3.5:9b`, quantisation Q4_K_M, 6.7 GB loaded size, 86% GPU / 14% CPU, context 16384, GTX 1080 8 GB. `ollama show qwen3.5:9b` confirmed `tools`, `vision`, and `thinking` support (thinking default true). A one-word Ollama CLI benchmark took about 13.76 s overall and generated 195 tokens at ~26.47 tokens/s; this does not establish full agent throughput or explain the premature stop.

Source trace: OpenHands SDK `/usr/local/lib/python3.13/site-packages/openhands/sdk/llm/llm.py` wraps LLM requests with `asyncio.timeout(self.timeout)` in `_async_hard_timeout_decorator`, producing the `LLM hard timeout after 120 seconds` error. The LLM field's SDK default is 300 seconds, but the saved profile overrode it. LiteLLM's separate module-level `request_timeout=6000.0` was not the observed 120-second limit. The agent server resolves the active profile through the settings/profile store and `_load_llm`; the `resolve` path uses the loaded profile's LLM. `get_settings_store().load().active_profile` returned `awc-local-qwen-coding`. A conversation-specific profile may override the global active profile.

Three inspected saved JSON profiles originally had `timeout=120`: `awc-ollama-qwen35.json`, `awc-local-qwen-coding.json` (active), and `Qwen3.6-35b.json`. Only the active profile was changed; the others remain outside this verified modification.

### Verified backup, modification and load

The following commands were run in **Windows PowerShell**. Do not paste profile contents or Docker environment variables into logs or public documentation: profiles may contain credentials. The profile is stored in a persistent Docker volume under `/home/openhands/.openhands/profiles/`, not in the AWC Git repository.

Backup (completed):

```powershell
docker exec openhands-canvas cp -p /home/openhands/.openhands/profiles/awc-local-qwen-coding.json /home/openhands/.openhands/profiles/awc-local-qwen-coding.json.before-timeout-change.bak
```

Check original and backup (completed; identical SHA-256):

```powershell
docker exec openhands-canvas sha256sum /home/openhands/.openhands/profiles/awc-local-qwen-coding.json /home/openhands/.openhands/profiles/awc-local-qwen-coding.json.before-timeout-change.bak
```

Both reported `76e7090140f53c1ae047a94d8bcfef94b5ce67fd1071ccbc5ee89bd8f014e7c6`. The first attempted JSON-edit command failed at Python parsing because quotes were lost in PowerShell/Docker argument handling; it did **not** modify the file. This corrected command succeeded:

```powershell
docker exec openhands-canvas python3 -c "import json,pathlib; p=pathlib.Path('/home/openhands/.openhands/profiles/awc-local-qwen-coding.json'); d=json.loads(p.read_text()); assert d.get('timeout')==120, 'Unexpected timeout'; d['timeout']=600; p.write_text(json.dumps(d,indent=2)+chr(10)); print('Updated timeout:',d['timeout'],'seconds')"
```

Observed: `Updated timeout: 600 seconds`. This rewrites JSON formatting and preserves the parsed values of other keys; it does **not** prove byte-identical non-timeout content or preserve file metadata. For future provisioning, prefer an atomic, permissions-preserving update with backup and explicit semantic comparison.

Verify with OpenHands' own profile loader (completed):

```powershell
docker exec openhands-canvas python3 -c "from openhands.agent_server.persistence import get_llm_profile_store; p=get_llm_profile_store().load('awc-local-qwen-coding'); print('Model:',p.model,'| Timeout:',p.timeout,'seconds')"
```

Observed: `Model: ollama_chat/qwen3.5:9b | Timeout: 600 seconds` and an SDK profile-load log entry. **Only profile loading is verified**; an existing conversation might retain a previously constructed LLM object or use a different profile. Use a new agent conversation for acceptance testing.

### Rollback (documented, not executed)

First stop new agent tasks and inspect whether an agent is running. To restore the pre-change JSON from the verified backup:

```powershell
docker exec openhands-canvas cp -p /home/openhands/.openhands/profiles/awc-local-qwen-coding.json.before-timeout-change.bak /home/openhands/.openhands/profiles/awc-local-qwen-coding.json
```

Then rerun the OpenHands profile-loader verification command above; the expected timeout after rollback is 120 seconds. **Rollback has not been tested.** A fresh conversation may be needed for restored settings to take effect. Keep the backup private; do not commit it to Git.

### Acceptance test and durable provisioning — pending

- Start a **new** OpenHands Agent Canvas conversation and explicitly select/confirm `awc-local-qwen-coding`.
- Repeat the six-file read-only inspection with no edits: require evidence that all six named files were actually opened/read, an accurate architecture/lifecycle/cleanup explanation, three risks tied to cited source locations, and one bounded proposed improvement. Record timing and any tool errors.
- A complete response without timeout is necessary but not sufficient: independently evaluate coverage and accuracy. Investigate tool-use/early-stop behaviour if it again reads only two files.
- Build an idempotent, credential-safe provisioning script after the test: detect container and SDK/profile layout; verify model availability; back up existing profile; change only requested settings; validate profile load and semantic equivalence of other fields; support rollback; avoid secrets in source control. Pin/test versions and document upgrades. Persistent Docker volumes normally survive container restarts, but volume loss or a fresh machine requires re-provisioning.
- The SSH-restricted Windows account and the writable Docker bind mount are different access paths; a direct writable mount does not enforce Windows SSH ACLs. Do not claim complete isolation. The live repository is `E:\git\github\AI-Workstation-Controller`; the isolated workspace is `E:\Git\openhands-workspace\AI-Workstation-Controller`. Do not allow agent edits to the live repository.

### Git documentation state at the checkpoint

The isolated repository branch was `master`, root baseline commit `80480e0`. `git status --short --branch` reported `MM` for `README.md`, `DEVELOPMENT.md`, `CHANGELOG.md`. `git diff HEAD --stat` showed **156 insertions, zero deletions** in the current working copies; `git diff --cached --stat` showed **231 insertions and 246 deletions** in the staging area. The user confirmed the working files were extracted from the assistant's previously supplied repaired package. Do **not** label those working files obsolete or replace them from the staged index. No `git restore --staged`, commit, or push was confirmed after this observation. Review staged and working changes separately before any Git action. LF/CRLF warnings were informational.

## 2026-11-10 - Local coding-agent comparison

The benchmark used a clean disposable clone at commit 80480e0 and one prompt for all runs. Inspect the tray, monitor, service, initializer, VBScript launcher and launcher smoke test. Explain startup, process management, error handling and cleanup. Cite observed code locations, identify up to three reliability risks, and propose one bounded improvement. A pass requires tool evidence for all six files, a grounded answer covering the requested topics, and an unchanged checkout. Run models sequentially.

Ollama 0.40.13 and Docker Engine 29.9.2 were available after startup. The installed OpenHands Canvas 1.35.0 ran as UID 10001, reached Ollama and could write to its existing project directory. That resolves the workspace prerequisite for this comparison. The OpenHands run used a temporary instance of the same image with a read-only source mount and equivalent selected local-model settings. The original Canvas profiles stayed in place. The mount caused a Git ownership and initialization warning, but the agent backend accepted the job and initialized its tools.

| Agent and local model | Wall time | Tool evidence | Outcome |
| --- | ---: | --- | --- |
| OpenCode 1.19.5, Qwen 3.5 9B | 76.8 s | Six successful read calls | Discussed only the smoke test and asked what to do next. Failed the full inspection. |
| OpenHands Agent Server from Canvas 1.35.0, Qwen 3.5 9B | 190.9 s | Zero actions | Reported finished and invented source, including a reference to an absent module. Failed the inspection. |
| OpenCode 1.19.5, Qwen 3.6 35B | 163.7 s | Six successful read calls | Acknowledged only the smoke test and asked for instructions. Failed the full inspection. |

The OpenCode runs used the checksum-verified Windows x64 baseline executable, the OpenAI-compatible Ollama endpoint, an isolated configuration and data directory, and read, glob and grep permissions. Shell and edits were denied. Capture raw events with opencode --pure run --format json -m ollama/<model>. Keep traces outside the checkout and confirm Git status afterward. The checkout stayed clean and no coding change was authorized by the benchmark outcome.

Both OpenCode runs returned around 80,000 characters of file content across six tools. Ollama reported a 4,096-token active context even though the OpenCode model metadata declared 16,384. Both final responses followed a reported 2,050 input-token turn. Context truncation is a leading hypothesis and has not been isolated experimentally. The 9B model used about 5.2 GiB of reported VRAM. The 35B model loaded at about 21.0 GiB total with about 5.1 GiB in VRAM, while Windows reported about 0.5 GiB of available physical memory in one sample. The 35B run took longer and did not improve task coverage under these conditions.

Next, use OpenCode with the 9B model for a focused rerun with bounded source excerpts and verify the actual Ollama context. To isolate the effect of context size, repeat the original prompt with a verified larger context in a separately configured test. Require a grounded six-file pass before letting an agent edit. Preserve the existing Canvas setup for comparison.

### Context retention follow-up

A direct Ollama test held Qwen 3.5 9B, message order, excerpts from all six benchmark reads, temperature, seed and output limit constant. Thinking was disabled for both requests. Each excerpt carried a unique evidence marker, and the model was instructed to report null for missing evidence. At an active 4,096-token context, Ollama evaluated 3,310 prompt tokens. The model recalled the three latest markers and returned null for the first three. At an active 16,384-token context, Ollama evaluated 7,948 prompt tokens and the model recalled all six markers. This isolates a context-retention failure on the test payload and supports the explanation for OpenCode's last-file-only response. It does not establish that the full architecture task passes.

The separate 32,768-context OpenCode trial verified its actual runner context but spent the trial on background title generation without returning a tool result. Ended only the temporary benchmark processes after about 312 seconds. The checkout stayed clean. For the next full benchmark, disable the title agent in the temporary configuration, bound each source excerpt, and verify actual context and evidence coverage. OpenHands' earlier fabrication had zero tool actions, so there was no file evidence to lose. Its first-turn model response and the handling of a prose-only completion require a separate tool-call trace.

### Verified 16K OpenCode rerun

OpenCode 1.19.5 with Qwen 3.5 9B used a verified 16,384-token context in a temporary loopback Ollama process. The prompt requested short excerpts, and title and summary agents were disabled in the temporary configuration. The trace recorded 14 reads across all six files and a final answer covering each file. The disposable checkout stayed clean. The final answer arrived 195 seconds after the first recorded step, and the CLI exited successfully after 334.7 seconds total. Ollama reported about 5.35 GiB in VRAM. A further inference occurred after the final answer. Its purpose was not established.

Result is a partial pass. The answer correctly cited several startup and cleanup operations, but it described a same-process PowerShell script invocation as a subprocess, misidentified the monitor's HTTP check as activity publishing, and incorrectly claimed the initializer's config failure lacks an audit trail without acknowledging its enclosing error dialog. It omitted the requested small improvement. One run establishes hardware feasibility and better evidence coverage. Repeated grounded passes are still needed before allowing edits.

### Grounding verifier trial

The direct Qwen 3.5 9B verifier used 16K context and bounded excerpts from the six benchmark files. It checked all six exact source quotes, required risk and improvement fields, and checked two behavior labels independently. A scratch Windows PowerShell probe confirmed that invoking a .ps1 with the call operator preserved the PID. Source verification confirmed the monitor health check calls an HTTP endpoint. A fabricated fixture was rejected. The initial JSON-only response used an unexpected structure and repeated the subprocess error. The schema-constrained trials received the independently verified facts as evidence. Both passed the mechanical gate in 42.0 and 33.9 seconds and returned identical answers. All six hashes and the Git working tree stayed clean.

Semantic review still failed. Both answers called 90 seconds a fixed WebUI readiness deadline. The 45 two-second sleeps are separate from the time spent on each HTTP request. A targeted repair corrected that distinction but proposed guarding against indefinite blocking even though the loop has a fixed iteration cap. Findings also omitted some requested details, such as how the service stops Ollama. The schema validates structure and the checker validates selected evidence. Neither independently proves the free-form explanation. This was a direct Ollama verifier test with supplied excerpts, not an end-to-end OpenCode pass. Keep the editing gate closed until the complete agent loop passes factual and coverage review.

### Narrow OpenCode behavior check

Ran the same narrow read-only OpenCode test twice with Qwen 3.5 9B and twice with Gemma 4 E4B. Each run read the correct invocation line in Initialize-AI-Workstation.ps1. A separate scratch PowerShell PID probe established that the call operator invokes the script in the same process. Qwen said NEW_PROCESS once and returned no visible answer once, in 76.2 and 13.4 seconds. Gemma said NEW_PROCESS both times, in 40.7 and 16.0 seconds. All four CLI runs exited zero, and the disposable checkout stayed clean. Ollama reported 4,096 active context for these focused runs. The setup did not prove that more context could never help, but the models had the relevant line and the result contradicts directly observed behavior. Keep autonomous edits gated. For a supervised workflow, obtain executable evidence first and have the model explain or propose work from that evidence. Verify the explanation and the final diff independently.
