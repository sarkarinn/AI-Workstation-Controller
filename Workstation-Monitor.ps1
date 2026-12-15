# AI Workstation Monitor v0.8.0-dev - Windows PowerShell 5.1
# Independent service-health monitor and model-engine activity reader (llama.cpp's log, or Ollama's).
# The tray owns this process. All paths are relative to this script.
param(
    [int]$ParentProcessId = 0,
    [long]$ParentStartUtcTicks = 0
)

$ErrorActionPreference = 'Stop'

# The monitor must be launched by its owning tray, not as a standalone worker.
if ($ParentProcessId -le 0 -or $ParentStartUtcTicks -le 0) {
    Write-Error 'Monitor requires a parent process ID and creation-time token.'
    exit 1
}

function Test-OwnerAlive {
    try {
        $owner = Get-Process -Id $ParentProcessId -ErrorAction Stop
        return ($owner.StartTime.ToUniversalTime().Ticks -eq $ParentStartUtcTicks)
    } catch {
        return $false
    }
}

# Do not touch shared runtime files if the tray already exited.
if (-not (Test-OwnerAlive)) { exit 0 }
$runtimeDir = Join-Path $PSScriptRoot 'runtime'
[System.IO.Directory]::CreateDirectory($runtimeDir) | Out-Null

function Write-MonitorError {
    param([System.Management.Automation.ErrorRecord]$ErrorRecord)
    try {
        $e = $ErrorRecord.Exception
        $entry = "[{0}] {1}: {2}`r`nPosition: {3}`r`nScriptStack: {4}`r`nExceptionStack: {5}`r`n" -f (Get-Date).ToString("o"), $e.GetType().FullName, $e.Message, $ErrorRecord.InvocationInfo.PositionMessage, $ErrorRecord.ScriptStackTrace, $e.StackTrace
        Add-Content -LiteralPath (Join-Path $runtimeDir "Workstation-Monitor-Errors.log") -Value $entry -Encoding UTF8 -ErrorAction Stop
    } catch {
        # Diagnostic logging must never interrupt monitoring.
    }
}

function Read-WorkstationConfig {
    $configPath = Join-Path $PSScriptRoot 'config.json'
    if (-not (Test-Path -LiteralPath $configPath)) { throw "Missing configuration: $configPath" }
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $config.docker.webui_container -or -not $config.docker.searxng_container) {
        throw 'config.json is missing required Docker settings.'
    }
    foreach ($port in @($config.interface.webui_port, $config.interface.searxng_port)) {
        if ([int]$port -lt 1 -or [int]$port -gt 65535) { throw "Invalid port in config.json: $port" }
    }
    return $config
}

function Test-Endpoint([string]$Url, [string]$Expected) {
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2
        if ($response.StatusCode -ne 200) { return 'Unavailable' }
        if ($Expected -and $response.Content -notmatch $Expected) { return 'Unavailable' }
        return 'Running'
    } catch { return 'Unavailable' }
}

# Write a complete JSON snapshot via a temporary file in the same directory.
# Replace an existing destination atomically where the filesystem supports it.
function Write-JsonSnapshot([string]$Destination, [object]$Value) {
    $temp = "$Destination.$PID.tmp"
    $backup = "$Destination.$PID.bak"
    $json = $Value | ConvertTo-Json -Compress -Depth 5
    [System.IO.File]::WriteAllText($temp, $json, (New-Object System.Text.UTF8Encoding($false)))
    try {
        if ([System.IO.File]::Exists($Destination)) {
            [System.IO.File]::Replace($temp, $Destination, $backup)
        } else {
            [System.IO.File]::Move($temp, $Destination)
        }
    } finally {
        if ([System.IO.File]::Exists($temp)) { [System.IO.File]::Delete($temp) }
        if ([System.IO.File]::Exists($backup)) { [System.IO.File]::Delete($backup) }
    }
}

function Publish-Activity([string]$State) {
    # An empty state is deliberately not in the tray's allowed activity states.
    # The tray therefore falls back to Ready (provided all services are healthy).
    Write-JsonSnapshot $activityPath ([ordered]@{
        state = $State
        checkedAt = (Get-Date).ToString('o')
    })
}

# Live activity feed (control panel): one JSON object per line, host-side events only.
# The tool server writes its own feed in runtime\signals\activity.log.
function Add-FeedEvent([string]$Module, [string]$Action, [string]$Detail, [string]$Level) {
    try {
        $entry = [ordered]@{ at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); source = 'AWC'; module = $Module
            label = $Module; action = $Action; detail = $Detail; level = $Level }
        [System.IO.File]::AppendAllText($feedPath, ($entry | ConvertTo-Json -Compress) + "`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

# ---------- Internet lent to the Non-Persistent VM for one task ----------
# The tool server cannot touch Docker, so it writes a request (a "lease") to
# runtime\signals\leases. The monitor answers it: it starts the Non-Persistent VM and
# switches its internet on if the wiring board allows it, then switches internet off
# when the last lease ends. If the user had switched internet on themselves, it is left on.
function Get-NonPersistentVMState {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $json = & docker inspect awc-vm-nonpersistent 2>$null } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0 -or -not $json) { return @{ Exists = $false; Running = $false; Internet = $false } }
    $info = ($json | Out-String | ConvertFrom-Json)[0]
    return @{ Exists = $true; Running = [bool]$info.State.Running
        Internet = [bool]($info.NetworkSettings.Networks.PSObject.Properties.Name -contains 'bridge') }
}
function Invoke-VMControl([string]$Action) {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $vmScript -Action $Action -VM Non-Persistent *> $null } finally { $ErrorActionPreference = $previous }
    return $LASTEXITCODE -eq 0
}
function Update-VMBroker([datetime]$Now) {
    if (-not [System.IO.Directory]::Exists($leaseDir)) { return }
    $active = @()
    $pending = @()
    foreach ($file in [System.IO.Directory]::GetFiles($leaseDir, '*.json')) {
        try { $lease = [System.IO.File]::ReadAllText($file) | ConvertFrom-Json } catch { continue }
        $granted = [System.IO.Path]::ChangeExtension($file, '.granted')
        $until = [DateTimeOffset]::FromUnixTimeSeconds([long][double]$lease.until).LocalDateTime
        if ($until -lt $Now) {
            Remove-Item -LiteralPath $file, $granted -ErrorAction SilentlyContinue
            continue
        }
        $active += $lease
        if (-not [System.IO.File]::Exists($granted)) { $pending += @{ Lease = $lease; Granted = $granted } }
    }
    if ($pending.Count) {
        $allowed = $true
        try { $allowed = [bool]((Get-Content -LiteralPath $wiringPath -Raw -Encoding UTF8 | ConvertFrom-Json).allow_internet_for_tasks) } catch { }
        $answer = @{ ok = $true; message = '' }
        if (-not $allowed) {
            $answer = @{ ok = $false; message = 'Internet for VM tasks is switched off in the AWC control panel (Wiring tab). Ask the user to switch it on there, or to switch the Non-Persistent VM''s internet on from the tray.' }
        } else {
            $state = Get-NonPersistentVMState
            if (-not $state.Running) {
                if (Invoke-VMControl 'On') { Write-JsonSnapshot $vmStartedFlag @{ at = $Now.ToString('o') }; Add-FeedEvent 'vm-non-persistent' 'switched on for a task' $pending[0].Lease.reason 'info' }
                $state = Get-NonPersistentVMState
            }
            if ($state.Running -and -not $state.Internet) {
                if (Invoke-VMControl 'InternetOn') { $script:brokerOwnsInternet = $true; Add-FeedEvent 'internet' 'internet on for a task' $pending[0].Lease.reason 'working' }
                $state = Get-NonPersistentVMState
            }
            if (-not ($state.Running -and $state.Internet)) {
                $answer = @{ ok = $false; message = 'The Non-Persistent VM could not be started with internet. Check that Docker Desktop is running, or open the AWC control panel and run the health checks.' }
            }
        }
        foreach ($p in $pending) { try { Write-JsonSnapshot $p.Granted $answer } catch { } }
    }
    if ($active.Count -gt 0) { $script:lastLeaseEnd = $Now; return }
    if ($script:brokerOwnsInternet) {
        if (Invoke-VMControl 'InternetOff') { Add-FeedEvent 'internet' 'internet off' 'No task needs it now.' 'info' }
        $script:brokerOwnsInternet = $false
    }
    # A VM started only for a task is switched off once the task is finished: no lease and
    # no command run in it for $vmQuietMinutes (a short wait, because the model can take a
    # minute or two between steps). A VM the user switched on themselves is left on.
    # The flag file keeps this true across a restart of the monitor.
    if ([System.IO.File]::Exists($vmStartedFlag)) {
        $lastUse = $script:lastLeaseEnd
        if ([System.IO.File]::Exists($vmUsedFile)) {
            $used = [System.IO.File]::GetLastWriteTime($vmUsedFile)
            if ($used -gt $lastUse) { $lastUse = $used }
        }
        if (($Now - $lastUse).TotalMinutes -ge $vmQuietMinutes) {
            if (-not (Get-NonPersistentVMState).Running) {
                Remove-Item -LiteralPath $vmStartedFlag -ErrorAction SilentlyContinue
            } elseif (Invoke-VMControl 'Off') {
                Add-FeedEvent 'vm-non-persistent' 'switched off' 'The task is finished.' 'info'
                Remove-Item -LiteralPath $vmStartedFlag -ErrorAction SilentlyContinue
            }
        }
    }
}

# ---------- Files the VMs hand over ----------
# Everything a VM puts in AWC Outputs is marked as downloaded from the internet, so
# Windows (SmartScreen, Office Protected View) treats it with the same care. The
# staging folder for files still being checked is hidden.
function Protect-Outputs([datetime]$Now) {
    # The folder can be changed in the control panel while the monitor runs, so look it up each time.
    $chosen = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User')
    $outputsDir = if ($chosen) { $chosen } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs' }
    if (-not [System.IO.Directory]::Exists($outputsDir)) { return }
    $since = $script:lastOutputsScan.AddSeconds(-10)
    $script:lastOutputsScan = $Now
    $incoming = Join-Path $outputsDir '.incoming'
    if ([System.IO.Directory]::Exists($incoming)) {
        $dir = New-Object System.IO.DirectoryInfo($incoming)
        if (-not ($dir.Attributes -band [System.IO.FileAttributes]::Hidden)) { $dir.Attributes = $dir.Attributes -bor [System.IO.FileAttributes]::Hidden }
    }
    foreach ($file in [System.IO.Directory]::EnumerateFiles($outputsDir, '*', [System.IO.SearchOption]::AllDirectories)) {
        if ($file.StartsWith($incoming)) { continue }
        try {
            if ([System.IO.File]::GetLastWriteTime($file) -lt $since) { continue }
            $marked = Get-Item -LiteralPath $file -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue
            if (-not $marked) {
                Set-Content -LiteralPath $file -Stream 'Zone.Identifier' -Value "[ZoneTransfer]`r`nZoneId=3`r`nReferrerUrl=AWC VM" -ErrorAction Stop
                Add-FeedEvent 'outputs' 'new file' $file.Substring($outputsDir.Length + 1) 'done'
            }
        } catch { }
    }
}

function Process-OllamaLine([string]$Line) {
    if ($Line -match 'exceeds the available context size') {
        # llama.cpp refused a prompt that does not fit the context window (it never cuts it silently).
        try { Write-JsonSnapshot $warningPath ([ordered]@{ kind = 'too-long'; limit = 32768; prompt = 0; at = (Get-Date).ToString('o') }) } catch { }
        Add-FeedEvent 'model' 'prompt too long' 'A request was bigger than the 32K context and was refused.' 'warning'
        return
    }
    if ($Line -match 'truncating input') {
        # Ollama cut a prompt to fit the context window: answers may be based on missing text.
        $limit = if ($Line -match 'limit=(\d+)') { [int]$Matches[1] } else { 0 }
        $prompt = if ($Line -match 'prompt=(\d+)') { [int]$Matches[1] } else { 0 }
        try {
            Write-JsonSnapshot $warningPath ([ordered]@{
                kind = 'truncation'; limit = $limit; prompt = $prompt; at = (Get-Date).ToString('o')
            })
        } catch { }
        Add-FeedEvent 'model' 'prompt cut short' "$prompt tokens into a $limit-token context" 'warning'
        return
    }
    if ($Line -match 'llama-server completion request' -or $Line -match 'launch_slot_.*processing task') {
        if (-not $script:inferenceActive) { Add-FeedEvent 'model' 'thinking' 'The model started on a request.' 'working' }
        $script:inferenceActive = $true
        $script:inferenceState = 'Thinking'
        $script:lastInferenceEvent = Get-Date
        Publish-Activity 'Thinking'
    } elseif ($Line -match 'n_gen\s*=') {
        $script:inferenceActive = $true
        $script:inferenceState = 'Typing'
        $script:lastInferenceEvent = Get-Date
        Publish-Activity 'Typing'
    } elseif ($Line -match 'stop processing') {
        if ($script:inferenceActive) { Add-FeedEvent 'model' 'finished' 'The model finished its answer.' 'done' }
        $script:inferenceActive = $false
        $script:inferenceState = ''
        $script:lastInferenceEvent = Get-Date
        Publish-Activity ''
    }
}

function Read-OllamaLog {
    if (-not [System.IO.File]::Exists($diagnosticPath)) {
        if ($script:inferenceActive) { $script:inferenceActive = $false; Publish-Activity '' }
        $script:logPosition = 0L
        $script:pendingLine = ''
        $script:logWasPresent = $false
        return
    }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($diagnosticPath,
            [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite)
        $length = $stream.Length
        if (-not $script:logWasPresent) {
            # Never replay historical requests on monitor startup or log creation.
            $script:logPosition = $length
            $script:pendingLine = ''
            $script:logWasPresent = $true
            return
        }
        if ($length -lt $script:logPosition) {
            $script:logPosition = 0L
            $script:pendingLine = ''
            $script:inferenceActive = $false
            $script:inferenceState = ''
            Publish-Activity ''
        }
        if ($length -le $script:logPosition) { return }
        [void]$stream.Seek($script:logPosition, [System.IO.SeekOrigin]::Begin)
        # Limit memory per poll. Subsequent polls catch up with a busy log.
        $count = [int][Math]::Min(65536L, $length - $script:logPosition)
        $buffer = New-Object byte[] $count
        $read = $stream.Read($buffer, 0, $count)
        if ($read -le 0) { return }
        $script:logPosition += $read
        $script:pendingLine += [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
        $lines = $script:pendingLine -split "`n"
        $script:pendingLine = $lines[-1]
        for ($i = 0; $i -lt $lines.Count - 1; $i++) {
            Process-OllamaLine $lines[$i]
        }
        # Protect against an exceptionally long incomplete diagnostic line.
        if ($script:pendingLine.Length -gt 262144) { $script:pendingLine = '' }
    } catch {
        # The diagnostic file is optional: health checks must continue.
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

try { $settings = Read-WorkstationConfig }
catch { Write-MonitorError -ErrorRecord $_; Write-Error $_.Exception.Message; exit 1 }

$statusPath = Join-Path $runtimeDir 'Workstation-Status.json'
$activityPath = Join-Path $runtimeDir 'Workstation-Activity.json'
# llama-swap writes llama-server's output to runtime\llamacpp.log (Set-AWCModule.ps1 starts it).
$diagnosticPath = Join-Path $runtimeDir $(if ($settings.engine -eq 'ollama') { 'Ollama-stderr.log' } else { 'llamacpp.log' })
$warningPath = Join-Path $runtimeDir 'Workstation-Warning.json'
$feedPath = Join-Path $runtimeDir 'host-activity.log'
$leaseDir = Join-Path $runtimeDir 'signals\leases'
$wiringPath = Join-Path $PSScriptRoot 'wiring.json'
$vmScript = Join-Path $PSScriptRoot 'Set-AWCVM.ps1'
$outputsDir = if ($env:AWC_OUTPUTS) { $env:AWC_OUTPUTS } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs' }
$script:brokerOwnsInternet = $false
$vmStartedFlag = Join-Path $runtimeDir 'signals\vm-non-persistent-started-for-task.json'
$vmUsedFile = Join-Path $runtimeDir 'signals\vm-non-persistent-used.json'
$vmQuietMinutes = 5
# The last time a lease ended; MinValue at start, so after a restart the 'used' file decides.
$script:lastLeaseEnd = [datetime]::MinValue
$script:lastOutputsScan = Get-Date
$nextOutputsScan = Get-Date
$healthInterval = [Math]::Max(1, [Math]::Min(60, [int]$settings.monitor.interval_seconds))
$ollamaUrl = if ($settings.engine -eq 'ollama') { 'http://127.0.0.1:' + [int]$settings.ollama.port + '/api/tags' } else { 'http://127.0.0.1:11435/v1/models' }
$webuiUrl = 'http://127.0.0.1:' + [int]$settings.interface.webui_port + '/api/config'
$searxUrl = 'http://127.0.0.1:' + [int]$settings.interface.searxng_port + '/'
$script:logPosition = 0L
$script:pendingLine = ''
$script:logWasPresent = $false
$script:inferenceActive = $false
$script:inferenceState = ''
$script:lastInferenceEvent = [datetime]::MinValue
$lastHeartbeat = [datetime]::MinValue
$nextHealthCheck = Get-Date
$lastHealthError = $null

# Prevent duplicate monitors belonging to the same tray instance.
$mutexName = "Local\AIWorkstationMonitor_${ParentProcessId}_${ParentStartUtcTicks}"
$script:monitorMutex = New-Object System.Threading.Mutex($false, $mutexName)
$script:ownsMonitorMutex = $false
try {
    $script:ownsMonitorMutex = $script:monitorMutex.WaitOne(0, $false)
} catch [System.Threading.AbandonedMutexException] {
    $script:ownsMonitorMutex = $true
}
if (-not $script:ownsMonitorMutex) {
    $script:monitorMutex.Dispose()
    exit 0
}

try {
    # Discard stale manual/test activity from a previous monitor session.
    try { Publish-Activity '' } catch { }

    while ($true) {
        # Stop promptly if the tray exits, crashes, or its PID is reused.
        if (-not (Test-OwnerAlive)) { break }
        $now = Get-Date
        Read-OllamaLog
        try { Update-VMBroker $now } catch { Write-MonitorError -ErrorRecord $_ }
        if ($now -ge $nextOutputsScan) {
            $nextOutputsScan = $now.AddSeconds(5)
            try { Protect-Outputs $now } catch { Write-MonitorError -ErrorRecord $_ }
        }

        if ($script:inferenceActive) {
            # A bounded safety timeout prevents a permanently stuck activity icon.
            # It is not a claim that the Ollama request actually completed.
            if (($now - $script:lastInferenceEvent).TotalSeconds -gt 120) {
                $script:inferenceActive = $false
                $script:inferenceState = ''
                try { Publish-Activity '' } catch { }
            } elseif (($now - $lastHeartbeat).TotalSeconds -ge 3) {
                try { Publish-Activity $script:inferenceState; $lastHeartbeat = $now } catch { }
            }
        }

        if ($now -ge $nextHealthCheck) {
            $nextHealthCheck = $now.AddSeconds($healthInterval)
            try {
                $status = [ordered]@{
                    Ollama = Test-Endpoint $ollamaUrl $(if ($settings.engine -eq 'ollama') { 'models' } else { 'data' })
                    WebUI = Test-Endpoint $webuiUrl 'Open WebUI'
                    SearXNG = Test-Endpoint $searxUrl 'SearXNG'
                    CheckedAt = (Get-Date).ToString('o')
                }
                Write-JsonSnapshot $statusPath $status
                $lastHealthError = $null
            } catch {
                # Log distinct failures without interrupting activity monitoring.
                $healthError = $_.Exception.GetType().FullName + ": " + $_.Exception.Message
                if ($healthError -ne $lastHealthError) {
                    Write-MonitorError -ErrorRecord $_
                    $lastHealthError = $healthError
                }
            }
        }
        Start-Sleep -Milliseconds 500
    }

} catch {
    Write-MonitorError -ErrorRecord $_
    throw
} finally {
    if ($script:ownsMonitorMutex) {
        $script:monitorMutex.ReleaseMutex()
    }
    $script:monitorMutex.Dispose()
}
