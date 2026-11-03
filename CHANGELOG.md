# Changelog — AI Workstation Controller

This file records implemented changes and observed tests. **Planned** and **unverified** work is labelled explicitly. Dates are local development dates.

## Public repository preparation — 2026-11-03 (unreleased)

- Prepared a separate staging directory for a public source distribution.
- Selected core tray, service and monitor scripts, script-relative VBS launcher, all 20 mascot icons, public documentation and example activity JSON.
- Created `config.example.json` with placeholder Ollama paths and `127.0.0.1` as the example bind host; excluded machine-specific `config.json`.
- Created `.gitignore` rules for personal configuration, logs, generated status/activity files, backups and editor metadata.
- Excluded legacy `Start-AI.ps1` and the internal `SESSION-HANDOVER.md` from the public distribution.
- Reworked the public README for installation, configuration, known limitations and security.
- **Not yet done:** first Git commit, public upload, clean-machine installation test, release tag or licence selection.

### Reliability investigation (unresolved)

- User reported **two** unexpected tray exits; one showed `PipelineStoppedException` originating in a WinForms timer callback.
- Ten leftover monitor processes across v0.6, v0.7, v0.7.1 and v0.8.0-dev were identified and targeted for termination.
- A separate-process tray launch appeared to run normally during a short test; no definitive root cause or permanent fix has been established.
- Monitor duplication and abnormal-exit handling remain known defects. Do not describe this as a stable release.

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

**Outstanding:** unexpected tray exit without matching Windows event; orphan monitor processes; monitor single-instance protection; error logging; latest UI Start/Stop and progress regression; production packaging. Do not label this a stable release.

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
- Full regression test of v0.8 Start, Stop, tray Exit and status UI.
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
