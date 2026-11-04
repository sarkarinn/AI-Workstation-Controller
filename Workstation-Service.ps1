# AI Workstation Service v0.8.0-dev - Windows PowerShell 5.1
# Start and Stop commands; configured using config.json.
# Controller-launched Ollama writes diagnostic output for inference activity monitoring.
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('Start','Stop')]
    [string]$Action
)
$ErrorActionPreference = 'Stop'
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

$runtimeDir = Join-Path $PSScriptRoot 'runtime'
[System.IO.Directory]::CreateDirectory($runtimeDir) | Out-Null
$logPath = Join-Path $runtimeDir 'Workstation.log'
function Write-Log([string]$Message) {
    Add-Content -LiteralPath $logPath -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
}
function Invoke-Docker([string]$Command, [string]$Container) {
    $output = & docker $Command $Container 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "docker $Command $Container failed: $($output -join ' ')"
    }
}
try {
    $settings = Read-WorkstationConfig
    $ollamaExe = [Environment]::ExpandEnvironmentVariables([string]$settings.ollama.executable)
    $models = [Environment]::ExpandEnvironmentVariables([string]$settings.ollama.models)
    $webuiContainer = [string]$settings.docker.webui_container
    $searxContainer = [string]$settings.docker.searxng_container
    $webuiPort = [int]$settings.interface.webui_port
    $ollamaPort = [int]$settings.ollama.port
    $ollamaHost = [string]$settings.ollama.host
    $webuiUrl = 'http://localhost:' + $webuiPort + '/'

    if ($Action -eq 'Start') {
        if (-not (Test-Path -LiteralPath $ollamaExe)) { throw "Ollama executable missing: $ollamaExe" }
        if (-not (Test-Path -LiteralPath $models)) { throw "Ollama model directory missing: $models" }
        $env:OLLAMA_HOST = $ollamaHost + ':' + $ollamaPort
        $env:OLLAMA_MODELS = $models
        $existing = @(Get-CimInstance Win32_Process -Filter "Name='ollama.exe'" |
            Where-Object { $_.ExecutablePath -eq $ollamaExe })
        if ($existing.Count -eq 0) {
            $env:OLLAMA_DEBUG = '1'
            $stdoutLog = Join-Path $runtimeDir 'Ollama-stdout.log'
            $stderrLog = Join-Path $runtimeDir 'Ollama-stderr.log'
            Start-Process -FilePath $ollamaExe -ArgumentList 'serve' -WorkingDirectory (Split-Path -Parent $ollamaExe) -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog -WindowStyle Hidden
            Write-Log 'Started configured Ollama with diagnostic logging.'
        } else {
            Write-Log 'Configured Ollama already running; diagnostic logging may be unavailable.'
        }
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'Docker CLI not found. Start Docker Desktop and check PATH.' }
    if ($Action -eq 'Start') {
        Invoke-Docker 'start' $webuiContainer
        Invoke-Docker 'start' $searxContainer
        $ready = $false
        for ($i=0; $i -lt 45; $i++) {
            try {
                $cfg = Invoke-RestMethod -Uri ('http://127.0.0.1:' + $webuiPort + '/api/config') -TimeoutSec 2
                if ($cfg.name -eq 'Open WebUI') { $ready = $true; break }
            } catch { }
            Start-Sleep -Seconds 2
        }
        if (-not $ready) { throw "Open WebUI not ready on port $webuiPort" }
        Start-Process $webuiUrl
        Write-Log 'Workstation started; Open WebUI opened.'
    } else {
        Invoke-Docker 'stop' $webuiContainer
        Invoke-Docker 'stop' $searxContainer
        $processes = @(Get-CimInstance Win32_Process -Filter "Name='ollama.exe'" |
            Where-Object { $_.ExecutablePath -eq $ollamaExe })
        foreach ($process in $processes) { Stop-Process -Id $process.ProcessId -Force }
        Write-Log 'Stopped configured containers and Ollama.'
    }
    exit 0
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}
