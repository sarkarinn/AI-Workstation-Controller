# AI Workstation Monitor v0.8.0-dev - Windows PowerShell 5.1
# Independent service-health monitor and Ollama diagnostic activity reader.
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
    if (-not $config.ollama.executable -or -not $config.ollama.models -or
        -not $config.docker.webui_container -or -not $config.docker.searxng_container) {
        throw 'config.json is missing required Ollama or Docker settings.'
    }
    foreach ($port in @($config.ollama.port, $config.interface.webui_port, $config.interface.searxng_port)) {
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

function Process-OllamaLine([string]$Line) {
    if ($Line -match 'llama-server completion request') {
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
$diagnosticPath = Join-Path $runtimeDir 'Ollama-stderr.log'
$healthInterval = [Math]::Max(1, [Math]::Min(60, [int]$settings.monitor.interval_seconds))
$ollamaUrl = 'http://127.0.0.1:' + [int]$settings.ollama.port + '/api/tags'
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
                    Ollama = Test-Endpoint $ollamaUrl 'models'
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
