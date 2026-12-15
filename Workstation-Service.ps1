# AI Workstation Service v0.8.0-dev - Windows PowerShell 5.1
# Start and Stop commands; configured using config.json.
# The model engine is llama.cpp behind llama-swap (modules\llamacpp.json), started with the other
# Windows-program modules. Ollama is only started if config.json sets "engine": "ollama".
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('Start','Stop')]
    [string]$Action
)
$ErrorActionPreference = 'Stop'
# The AWC Outputs folder is chosen in the control panel and kept in the user's AWC_OUTPUTS
# environment variable; read it fresh so Docker always gets the same folder.
$userOutputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User'); if ($userOutputs) { $env:AWC_OUTPUTS = $userOutputs }
function Read-WorkstationConfig {
    $configPath = Join-Path $PSScriptRoot 'config.json'
    if (-not (Test-Path -LiteralPath $configPath)) { throw "Missing configuration: $configPath" }
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $config.docker.webui_container -or -not $config.docker.searxng_container) {
        throw 'config.json is missing required Docker settings.'
    }
    if ($config.engine -eq 'ollama' -and (-not $config.ollama.executable -or -not $config.ollama.models)) {
        throw 'config.json chooses Ollama but is missing its settings.'
    }
    foreach ($port in @($config.interface.webui_port, $config.interface.searxng_port)) {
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
function Invoke-Compose([string[]]$Arguments) {
    # Compose reports progress on stderr; only the exit code signals failure.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & docker compose -f $composeFile @Arguments 2>&1 } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "docker compose $($Arguments -join ' ') failed: $($output -join ' ')" }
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

    $useOllama = $settings.engine -eq 'ollama'
    if ($Action -eq 'Start' -and $useOllama) {
        if (-not (Test-Path -LiteralPath $ollamaExe)) { throw "Ollama executable missing: $ollamaExe" }
        if (-not (Test-Path -LiteralPath $models)) { throw "Ollama model directory missing: $models" }
        $env:OLLAMA_HOST = $ollamaHost + ':' + $ollamaPort
        $env:OLLAMA_MODELS = $models
        # Model defaults. Ollama's own default window (4096 tokens) silently truncates
        # long agent prompts, which shows up as hallucinated file contents.
        $contextLength = 32768
        if ($settings.ollama.context_length) { $contextLength = [int]$settings.ollama.context_length }
        $kvCacheType = 'q8_0'
        if ($settings.ollama.kv_cache_type) { $kvCacheType = [string]$settings.ollama.kv_cache_type }
        $env:OLLAMA_CONTEXT_LENGTH = [string]$contextLength
        $env:OLLAMA_FLASH_ATTENTION = '1'
        $env:OLLAMA_KV_CACHE_TYPE = $kvCacheType
        $existing = @(Get-CimInstance Win32_Process -Filter "Name='ollama.exe'" |
            Where-Object { $_.ExecutablePath -eq $ollamaExe })
        if ($existing.Count -eq 0) {
            $env:OLLAMA_DEBUG = '1'
            $stdoutLog = Join-Path $runtimeDir 'Ollama-stdout.log'
            $stderrLog = Join-Path $runtimeDir 'Ollama-stderr.log'
            # Debug logging grows quickly: keep one previous log and start fresh above 20 MB.
            if ((Test-Path -LiteralPath $stderrLog) -and (Get-Item -LiteralPath $stderrLog).Length -gt 20MB) {
                Move-Item -LiteralPath $stderrLog -Destination ($stderrLog + '.old') -Force
            }
            Start-Process -FilePath $ollamaExe -ArgumentList 'serve' -WorkingDirectory (Split-Path -Parent $ollamaExe) -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog -WindowStyle Hidden
            Write-Log "Started configured Ollama with diagnostic logging (context $contextLength, KV cache $kvCacheType)."
        } else {
            Write-Log 'Configured Ollama already running; diagnostic logging may be unavailable.'
        }
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'Docker CLI not found. Start Docker Desktop and check PATH.' }
    # The Compose stack (stack\compose.yaml) creates any missing containers:
    # Open WebUI, SearXNG and the tool server. The VMs start only when switched on.
    $composeFile = Join-Path $PSScriptRoot 'stack\compose.yaml'
    $useCompose = (Test-Path -LiteralPath $composeFile) -and
        (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'stack\secrets\tools-key.txt'))
    if ($Action -eq 'Start') {
        if ($useCompose) {
            Invoke-Compose @('up', '-d')
            # Modules installed from the Modules tab that start with AWC, such as Voice.
            # Each module file whose Compose service sits behind a profile (so plain 'up' skips it)
            # and is not left off on purpose is started here, if it has been installed.
            $optionalContainers = foreach ($file in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'modules') -Filter '*.json' -ErrorAction SilentlyContinue) {
                try { $m = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json; if ($m.install.profile -and $m.install.start -ne $false -and $m.detect.container) { [string]$m.detect.container } } catch { }
            }
            foreach ($optional in @($optionalContainers)) {
                $exists = & docker ps -a -q -f "name=^$optional$" 2>$null
                if ($exists) { Invoke-Docker 'start' $optional }
            }
            # Modules that are Windows programs, such as the Image maker.
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Set-AWCModule.ps1') -Action StartPrograms | ForEach-Object { Write-Log $_ }
            # A backup of chats, memories and settings once everything is up (Backup-AWC.ps1; seconds, light).
            Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
                "`"$(Join-Path $PSScriptRoot 'Backup-AWC.ps1')`"", '-Quiet', '-WaitSeconds', '90')
        } else {
            Invoke-Docker 'start' $webuiContainer
            Invoke-Docker 'start' $searxContainer
        }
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
        if ($useCompose) {
            # Include the on-demand VMs and every module's profile, so nothing is left running.
            $profiles = @('vm')
            foreach ($file in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'modules') -Filter '*.json' -ErrorAction SilentlyContinue) {
                try { $m = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json; if ($m.install.profile) { $profiles += [string]$m.install.profile } } catch { }
            }
            $profileArgs = @($profiles | Select-Object -Unique | ForEach-Object { '--profile'; $_ })
            Invoke-Compose ($profileArgs + @('stop'))
        } else {
            Invoke-Docker 'stop' $webuiContainer
            Invoke-Docker 'stop' $searxContainer
        }
        if ($useOllama) {
            $processes = @(Get-CimInstance Win32_Process -Filter "Name='ollama.exe'" |
                Where-Object { $_.ExecutablePath -eq $ollamaExe })
            foreach ($process in $processes) { Stop-Process -Id $process.ProcessId -Force }
        }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Set-AWCModule.ps1') -Action StopPrograms
        Write-Log 'Stopped configured containers and the model engine.'
    }
    exit 0
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}
