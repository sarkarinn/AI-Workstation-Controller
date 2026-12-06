# Changelog — AI Workstation Controller

This file records implemented changes and observed tests. **Planned** and **unverified** work is labelled explicitly. Dates are local development dates.

## Source beta candidate - 2026-11-04

- Generated logs and status and activity snapshots now go under runtime/.
- The Status window has service, port and verified status headings. The mascot captions stay clear of the image as it grows.
- The title bar and tray icons follow the mascot state. The controller has its own Windows taskbar identity, and the robot was confirmed on its taskbar button.
- Local validation covered launcher startup, service start and stop, fresh runtime output, and clean exit of the build preceding the taskbar identity change.
- Added GPLv3-only licensing for the code, documentation and artwork.


## Tray diagnostic logging - 2026-11-03 (unreleased)

**Implemented and committed locally:** `5941030` - `Add tray diagnostic logging and timer exception handling`.

- Added `Write-TrayError` to record exception details in the ignored local `Workstation-Tray-Errors.log` file.
- Added an outer try/catch around the Windows Forms timer callback to log catchable exceptions without raising a second error from the logger.
- **Confirmed:** PowerShell syntax validation and Git whitespace checks passed.
- **Confirmed:** the updated tray launched, displayed the mascot and status window, and retained the correct monitor parent-child relationship.
- **Confirmed:** controlled logger and isolated Windows Forms timer tests successfully recorded exception details.
- **Still unresolved:** the original intermittent `PipelineStoppedException` root cause. The isolated test does not establish that every timer failure can be caught or that the controller is crash-free.

## Monitor duplicate-instance protection - 2026-11-03 (unreleased)

**Implemented and committed locally:** `dc0c379` - `Prevent duplicate monitor instances per tray`.

- Added a Windows named mutex scoped to the owning tray's process ID and UTC process-start timestamp.
- A second monitor launched with the same tray identity exits without replacing or interrupting the original monitor.
- Mutex ownership is released during normal monitor shutdown; Windows also releases ownership if the process terminates unexpectedly.
- **Confirmed:** PowerShell syntax validation passed.
- **Confirmed:** a deliberately launched duplicate monitor exited while the original monitor remained running.
- **Confirmed:** the tray mascot remained responsive after the duplicate-launch test.
- **Confirmed:** Git whitespace checks passed and the change was committed as `dc0c379`.
- **Still unresolved:** intermittent tray crash root cause and dedicated monitor diagnostic logging.

## Monitor parent-supervision reliability fix — 2026-11-03 (unreleased)

**Implemented and committed locally:** `c01013c` — `Fix orphaned monitor processes with parent supervision`.

- The tray passes its own process ID and UTC process-start timestamp to `Workstation-Monitor.ps1` at launch.
- The monitor requires these arguments, checks the original parent at startup and on each monitoring-loop iteration, and exits when the original tray process is gone.
- Matching both PID and creation timestamp prevents a reused Windows PID from being mistaken for the original tray.
- PowerShell syntax validation passed for the tray, monitor and service scripts before runtime testing.
- **Confirmed:** modified tray launched and displayed its mascot; monitor received the expected PID and timestamp arguments.
- **Confirmed:** after the tray was forcibly terminated, the monitor process exited automatically.
- **Confirmed:** normal tray Exit left no matching tray or monitor PowerShell processes running.
- Git review showed only the tray and monitor scripts changed (29 insertions, 1 deletion). Commit `c01013c` was created successfully and the working tree was subsequently verified clean.
- **Still unresolved:** root cause of intermittent tray exits (`PipelineStoppedException` observed previously), monitor-side single-instance protection, and dedicated monitor diagnostic logging. These tests do not establish general crash-free operation.

## Public repository preparation — 2026-11-03 (unreleased)

- Prepared a separate staging directory for a public source distribution.
- Selected core tray, service and monitor scripts, script-relative VBS launcher, all 20 mascot icons, public documentation and example activity JSON.
- Created `config.example.json` with placeholder Ollama paths and `127.0.0.1` as the example bind host; excluded machine-specific `config.json`.
- Created `.gitignore` rules for personal configuration, logs, generated status/activity files, backups and editor metadata.
- Excluded legacy `Start-AI.ps1` and the internal `SESSION-HANDOVER.md` from the public distribution.
- Reworked the public README for installation, configuration, known limitations and security.
- Established the Git development workspace at `<repository-directory>`, separate from the preserved working installation at `<preserved-development-installation>`.
- **Local commits created:** `80faa41` (initial public beta baseline), `8c64d20` (separate public development guide from private coaching notes), and `c01013c` (monitor parent supervision).
- **Not yet done:** public GitHub upload, clean-machine installation test, release tag or licence selection.

### Reliability investigation (partially resolved)

- User reported **two** unexpected tray exits; one showed `PipelineStoppedException` originating in a WinForms timer callback.
- Ten leftover monitor processes across v0.6, v0.7, v0.7.1 and v0.8.0-dev were identified and targeted for termination.
- A separate-process tray launch appeared to run normally during a short test; no definitive root cause for the tray crash has been established.
- **Updated 2026-11-03:** monitor orphaning after parent termination is addressed by the tested parent-supervision fix described above. Monitor duplication/single-instance protection was subsequently implemented and tested in commit dc0c379; the underlying tray crash remains open. Do not describe this as a stable release.

## Working UI milestone — 2026-11-03 (v0.8.0-dev directory; v0.8.1-style iteration)

**Confirmed by user on Windows:**
- Full end-to-end activity integration: tray mascot switches during real Open WebUI requests, including Thinking and Typing, and returns to the ready state.
- Minimalist grey status window loads, displays services, and retains Start/Stop/Open WebUI controls.
- Original icon-to-bitmap approaches produced a corrupted square; direct extraction of embedded PNG image from `ready.ico` was tested independently and rendered correctly.
- Updated window mascot rendered correctly and mirrors tray mascot state through `Set-MascotState`.
- Latest resizable-window build launched after a PowerShell syntax PASS; user confirmed mascot grows when the window is enlarged.

**Source implementation (inspected):**
- `Get-MascotPngBitmap` reads PNG-only ICO directory entries and extracts the highest-resolution PNG, loading it into a bitmap for the PictureBox.
- `Update-StatusLayout` handles resizing; `Set-OperationLayout` accounts for progress-panel expansion; PictureBox scales up to 128 × 128.
- Existing status polling, inference activity state, service controls and progress logic are retained in source, but full regression has not been run against the final UI build.

**Outstanding at this milestone:** unexpected tray exit without matching Windows event; orphan monitor processes; monitor single-instance protection; error logging; latest UI Start/Stop and progress regression; production packaging. **Later update:** orphan-monitor handling was implemented and tested in commit `c01013c`; the other items remain open unless independently verified.

**Rollback:** `v0.7.1` remains preserved; `AI-Workstation-Tray.pre-dashboard.ps1` (local backup, not distributed) preserves the earlier pre-grey-window tray UI.

## v0.9 — Proposed

- Proposed modern, restrained dark status dashboard.
- Keep dashboard presentation separate from service-control and monitoring logic.
- Consider PNG mascot assets for the larger dashboard while retaining `.ico` assets for the Windows notification area.
- No v0.9 implementation is recorded yet.

## v0.8.0-dev — In development (2026-11-03)

### Implemented in the development copy

- Development copy exists at `<local-development-directory>`; preserve `v0.7.1` as the known working rollback baseline.
- Service launcher updated to enable Ollama debug logging and redirect standard output/error to local `Ollama-stdout.log` and `Ollama-stderr.log`.
- Monitor extended to tail Ollama diagnostic output incrementally and publish `Workstation-Activity.json`.
- Monitor retains independent HTTP health checks for Ollama, Open WebUI and SearXNG, publishing `Workstation-Status.json`.
- Monitor uses same-directory temporary JSON files and atomic replace/move publication.
- Tray source contains activity-file reading, freshness validation, activity-state precedence, mascot state selection and icon switching.
- Tray loads the 20 named mascot `.ico` assets from its local `icons` directory.
- Tray launches one monitor child at startup and stops that child in its `finally` cleanup path.
- Tray has its own named mutex to prevent multiple tray controllers.
- **Later update:** the monitor also validates its owning tray's PID and creation timestamp; see commit `c01013c` above.

### Confirmed runtime tests

- PowerShell syntax validation passed for the updated service script.
- Service invocation with a one-off `ExecutionPolicy Bypass` successfully started Open WebUI.
- Ollama stdout/stderr log files were created and grew during operation.
- `Ollama-stderr.log` contained `level=DEBUG` entries.
- Monitor syntax validation passed.
- Atomic `File.Replace` test eventually returned `PASS: File.Replace succeeded` after an earlier test exposed an invalid null backup-path usage.
- Monitor published a health snapshot with Ollama, WebUI and SearXNG all marked `Running`.
- Live Open WebUI generation test showed `Workstation-Activity.json` changing to `Typing`, clearing after completion, then showing `Thinking` and `Typing` during a subsequent request.
- All 20 expected mascot icon files were present in the v0.8 `icons` directory.
- Source inspection confirmed the tray calls `Read-ActivitySignal` and `Update-View` during its timer cycle, and `Update-View` calls `Set-MascotState (Get-MascotState)`.

### Historical investigation findings (superseded where noted)

- Eleven old monitor processes were found across version directories: three v0.6, four v0.7, two v0.7.1 and two v0.8. The two v0.8 processes (PIDs 23848 and 8628) were stopped. Older-version processes were left alone.
- The two original v0.8 processes had the same parent PowerShell PID 9264, whose parent was Windows Explorer. This did not prove the tray had launched them.
- The tray source has one explicit monitor launch call and cleanup for the monitor process object it owns.
- The currently active visible tray was identified as v0.7.1 PID 6232. This was true at that point in the session; subsequent end-to-end testing **passed** (see milestone above).
- The current `Ollama-stderr.log` began with ASCII/UTF-8-compatible bytes and no BOM. Do not confuse it with the earlier experimental `Ollama-Debug-Test.log` generated through PowerShell 5.1 `*>`, which had a UTF-16LE BOM.
- An empty activity JSON after inference completes is expected because the monitor clears the activity on `stop processing`.

### Not yet complete / not yet verified

- **Completed after this earlier list was written:** end-to-end v0.8 tray test showed Thinking/Typing during real Open WebUI inference.
- Monitor-side single-instance protection.
- Dedicated monitor diagnostic log and useful runtime error reporting.
- Monitor child restart/liveness policy.
- Robust concurrent-request, cancellation, log-rotation, same-length replacement, missed completion and Ollama-restart handling.
- Full regression test of v0.8 Start, Stop, tray Exit and status UI. **Later update:** Start/Stop was tested after Git migration and normal tray Exit was verified for commit `c01013c`; comprehensive regression remains outstanding.
- Public release packaging and cross-machine portability.

### Architecture decision

Use the Windows-side Ollama diagnostic-log observer:

`Ollama diagnostic log -> Workstation-Monitor.ps1 -> Workstation-Activity.json -> AI-Workstation-Tray.ps1 -> mascot icon`

Keep service health separate:

`HTTP health checks -> Workstation-Status.json -> tray status/health state`

Do not add an Open WebUI Filter or Docker-side adapter unless later testing demonstrates a real gap. The earlier Open WebUI adapter/bridge remains a fallback proposal, not an installed feature.

## v0.7.1 — Known working tray baseline

- Current rollback baseline at `<preserved-v0.7.1-directory>\AI-Workstation-Tray.ps1`.
- Robot mascot with 20 `.ico` expressions.
- Activity JSON reader, state precedence and mascot switching implemented.
- Manual Thinking activity signal was tested and changed the mascot, then expired as expected.
- Tray mutex prevents duplicate tray controllers.
- Existing Start/Stop, status display and progress/verification behaviour reported working.
- Automatic Ollama inference activity was not yet integrated in the deployed v0.7.1 tray.

## v0.7 and v0.6 — Historical milestones

- Mascot and state-handling work progressed through v0.7 and v0.7.1.
- Exact per-change history has not been reconstructed. Consult preserved version directories rather than inventing detailed claims.

## v0.5 — Configuration-driven service controller

- Configuration-driven Start/Stop scripts and portable script-relative paths.
- Start/Stop reported tested successfully.

## v0.4.3 — Historical baseline

- Previously identified as a working rollback baseline.

## Separate Open WebUI configuration adjustment (not a controller release)

- Local Open WebUI setting `models.default_params = {"function_calling":"legacy"}` was applied in `/app/backend/data/webui.db`, followed by a container restart.
- Gemma web search subsequently worked in a new chat. Qwen was not reconfirmed.
- This is a local, version-sensitive workaround, not part of controller code.


## 2026-11-06 — OpenHands filesystem write and independent Git baseline (unreleased)

- **Verified:** `docker inspect openhands-canvas --format '{{json .Mounts}}'` returned writable Docker volumes mounted at `/projects` and `/home/openhands/.openhands`, plus a writable Windows bind mount `E:\Git\openhands-workspace` → `/home/openhands/workspace/awc-experiments`. No direct bind mount of the live repository was shown; this does not establish complete isolation.
- **Verified:** `docker exec openhands-canvas ls -la /home/openhands/workspace/awc-experiments/AI-Workstation-Controller` listed the project files. Linux mount view showed `root root` ownership and `rwxrwxrwx` permissions; the bind mount is an alternate write route independent of the restricted SSH identity.
- **Verified:** OpenHands itself ran `printf 'AWC-AGENT-WRITE-TEST\n' > /home/openhands/workspace/awc-experiments/AI-Workstation-Controller/awc-agent-write-test.tmp`, reporting exit code 0. Windows `Get-Content` returned `AWC-AGENT-WRITE-TEST`; `Remove-Item` subsequently returned without error. No separate post-deletion existence check was recorded.
- **Observed failure:** three Canvas messages stated `Your last response did not include a function call or a message` before the eventual successful write. Cause and recurrence are unresolved.
- **Verified:** the development copy initially had no `.git`. Initialised independent Git repository, inspected `.gitignore`, enumerated eligible files, staged and reviewed 33 files / 3,320 additions, and committed `80480e0` (`Baseline: isolated AWC development workspace before AI edits`) on `master`. `git status --short --branch` returned `## master`. LF→CRLF warnings appeared during staging; no line-ending policy change was performed.
- **Scope:** this milestone does not change the tray application, fix reliability defects, prove safe AI code editing, or promote any build to the live repository. The next phase is read-only code inspection, a proposed narrowly scoped change, approval, diff review and tests.
- **Documentation correction:** a subsequent generated documentation replacement was found to delete historical `CHANGELOG.md` lines. The user did **not** commit it, unstaged the three public documents, and exported the authoritative baseline from commit `80480e0` using `git archive`. The repaired documentation is based on that archive, preserving its original lines. A later documentation commit is separate from `80480e0` and must be verified before committing.


## 2026-11-06 — OpenHands local-agent timeout investigation (configuration verified; agent test pending)

- Investigated incomplete read-only six-file inspection: the agent read two files and stopped; a later attempt reported `litellm.Timeout: LLM hard timeout after 120 seconds`. Do not attribute the incomplete inspection solely to timeout without a repeat test.
- Confirmed Agent Canvas v1.35.0, OpenHands SDK v1.59.0, Ollama `qwen3.5:9b` Q4_K_M, and the saved active profile `awc-local-qwen-coding` (`ollama_chat/qwen3.5:9b`). All three inspected saved profiles initially specified a 120-second timeout.
- Traced the error to the SDK LLM object's `self.timeout` in `_async_hard_timeout_decorator`; SDK field default is 300 seconds, but the saved profile overrode it with 120. LiteLLM's separate module-level `request_timeout=6000.0` was not the relevant limit.
- Backed up `/home/openhands/.openhands/profiles/awc-local-qwen-coding.json` as `.before-timeout-change.bak`. Original and backup SHA-256 hashes matched: `76e7090140f53c1ae047a94d8bcfef94b5ce67fd1071ccbc5ee89bd8f014e7c6`.
- Changed **only the JSON configuration value** `timeout` from 120 to 600 seconds; JSON formatting was rewritten. The first command failed with a Python `SyntaxError` due to nested PowerShell/Docker quoting and did not change the file; the corrected command succeeded.
- Verified through the OpenHands profile store: `Model: ollama_chat/qwen3.5:9b | Timeout: 600 seconds`. No source-code edits or agent acceptance test were performed as part of this change.
- Pending: verify all other profile values against backup, run a fresh six-file agent inspection, investigate incomplete tool use independently, and automate credential-safe profile provisioning.
- Documentation Git checkpoint: working copies versus root commit `80480e0` showed 156 insertions/0 deletions; staging area still contained a different 231-insertion/246-deletion revision (`MM` status). No staging reset or commit was confirmed. Preserve working files and inspect diffs before committing.
