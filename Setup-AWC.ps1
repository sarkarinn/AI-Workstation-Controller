# AWC setup - Windows PowerShell 5.1
# Prepares a PC for the AI Workstation Controller and starts the stack. Safe to run again.
#   1. Checks Docker Desktop and Ollama.
#   2. Creates private keys in stack\secrets (never shared, ignored by Git).
#   3. Downloads the recommended model if it is missing.
#   4. Builds and starts Open WebUI, SearXNG and the tool server, and builds the VM image.
#   5. Pushes the wiring (wiring.json) into Open WebUI and OpenHands, then runs the health checks.
#
#   .\Setup-AWC.ps1 -Verify    changes nothing: checks whether this PC and this Windows
#                              account are ready for AWC, and what is missing. Use it to
#                              test a fresh install from another Windows account.
param(
    [string]$Model = 'qwen3.5:9b',
    [string]$Mem0KeyFile,
    [switch]$SkipModel,
    [switch]$Verify
)
$ErrorActionPreference = 'Stop'
# The AWC Outputs folder is chosen in the control panel and kept in the user's AWC_OUTPUTS
# environment variable; read it fresh so Docker always gets the same folder.
$userOutputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User'); if ($userOutputs) { $env:AWC_OUTPUTS = $userOutputs }
$root = $PSScriptRoot
$stack = Join-Path $root 'stack'
$secrets = Join-Path $stack 'secrets'

function Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Fail([string]$Text) { Write-Host "Setup stopped: $Text" -ForegroundColor Red; exit 1 }
function New-Secret { -join ((1..32) | ForEach-Object { '{0:x2}' -f (Get-Random -Maximum 256) }) }
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Exe @Arguments 2>&1 | ForEach-Object { Write-Host "   $_" } } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { Fail "$Exe $($Arguments -join ' ') failed." }
}
function Test-Native([string]$Exe, [string[]]$Arguments) {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $Exe @Arguments 2>&1 } catch { $out = $_.Exception.Message } finally { $ErrorActionPreference = $previous }
    return @{ Ok = ($LASTEXITCODE -eq 0); Text = (($out | ForEach-Object { "$_" }) -join "`n") }
}

# ---------------------------------------------------------------- check-only mode
if ($Verify) {
    $problems = 0
    function Report([string]$Name, [string]$Status, [string]$Detail, [string]$Fix = '') {
        $colour = @{ ok = 'Green'; warn = 'Yellow'; fail = 'Red'; info = 'Gray' }[$Status]
        $word = @{ ok = 'OK  '; warn = 'WARN'; fail = 'FAIL'; info = 'NOTE' }[$Status]
        Write-Host ("  [{0}] {1}: {2}" -f $word, $Name, $Detail) -ForegroundColor $colour
        if ($Fix) { Write-Host "         Fix: $Fix" -ForegroundColor $colour }
        if ($Status -eq 'fail') { $script:problems++ }
    }
    Write-Host "AWC check-only setup for Windows account '$env:USERNAME' on $env:COMPUTERNAME. Nothing will be changed." -ForegroundColor Cyan

    Step 'This Windows account'
    $os = Get-CimInstance Win32_OperatingSystem
    Report 'Windows' 'info' "$($os.Caption) $($os.Version)"
    $mem = [math]::Round($os.TotalVisibleMemorySize / 1MB)
    Report 'Memory' $(if ($mem -ge 16) { 'ok' } else { 'warn' }) "$mem GB of RAM." $(if ($mem -lt 16) { 'AWC needs about 16 GB to run the model, Docker and the VMs together.' } else { '' })
    $drive = Get-PSDrive -Name ($root.Substring(0, 1))
    $freeGb = [math]::Round($drive.Free / 1GB)
    Report 'Free disk' $(if ($freeGb -ge 25) { 'ok' } else { 'warn' }) "$freeGb GB free on $($drive.Name):." $(if ($freeGb -lt 25) { 'The model, images and VMs need about 25 GB.' } else { '' })
    $writable = $true
    try { $probe = Join-Path $root ".verify-$PID.tmp"; [IO.File]::WriteAllText($probe, 'x'); Remove-Item $probe } catch { $writable = $false }
    Report 'AWC folder' $(if ($writable) { 'ok' } else { 'fail' }) "$root is $(if ($writable) { '' } else { 'not ' })writable by this account." $(if (-not $writable) { 'Copy AWC to a folder this account owns, or give it write access.' } else { '' })
    $docs = [Environment]::GetFolderPath('MyDocuments')
    Report 'Outputs folder' 'info' "Finished files from the VMs will go to $docs\AWC Outputs."
    $policy = Get-ExecutionPolicy -Scope CurrentUser
    Report 'Script policy' 'info' "PowerShell policy for this account is $policy. The launcher uses -ExecutionPolicy Bypass, so scripts still run."

    Step 'Docker Desktop'
    $dockerCmd = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $dockerCmd) { Report 'Docker' 'fail' 'Not installed, or not on this account''s PATH.' 'Install Docker Desktop from https://docs.docker.com/desktop/.' }
    else {
        $info = Test-Native 'docker' @('info', '--format', '{{.ServerVersion}}')
        if (-not $info.Ok) {
            $denied = $info.Text -match 'access is denied|permission'
            Report 'Docker' 'fail' $(if ($denied) { 'Installed, but this account may not use it.' } else { 'Installed, but not running for this account.' }) $(if ($denied) { 'Add this account to the "docker-users" group (Computer Management > Local Users and Groups), then sign out and in.' } else { 'Start Docker Desktop while signed in as this account.' })
        } else {
            Report 'Docker' 'ok' "Running (engine $($info.Text.Trim()))."
            Report 'Shared engine' 'info' 'Docker is shared by every Windows account on this PC, so containers started by another account are visible here too. Setup reuses them rather than making a second copy.'
            foreach ($c in 'awc-chat-openwebui', 'awc-websearch-searxng', 'awc-tool-server', 'awc-memory-mem0') {
                $s = Test-Native 'docker' @('inspect', '-f', '{{.State.Status}}', $c)
                Report $c $(if ($s.Ok -and $s.Text.Trim() -eq 'running') { 'ok' } else { 'info' }) $(if ($s.Ok) { $s.Text.Trim() } else { 'not created yet (Setup-AWC.ps1 creates it)' })
            }
            $img = Test-Native 'docker' @('image', 'inspect', 'awc-vm:1.0', '--format', '{{.Id}}')
            Report 'VM image' $(if ($img.Ok) { 'ok' } else { 'info' }) $(if ($img.Ok) { 'Built.' } else { 'Not built yet (Setup-AWC.ps1 builds it, about 10 minutes).' })
        }
    }
    $wsl = Join-Path $env:USERPROFILE '.wslconfig'
    Report 'Docker memory cap' $(if (Test-Path $wsl) { 'ok' } else { 'info' }) $(if (Test-Path $wsl) { "$wsl exists." } else { 'No .wslconfig for this account; Docker may use up to half the RAM. Optional: copy the one from the main account.' })

    Step 'Ollama'
    $configPath = Join-Path $root 'config.json'
    $exe = $null
    if (Test-Path $configPath) { $exe = [Environment]::ExpandEnvironmentVariables([string](Get-Content $configPath -Raw | ConvertFrom-Json).ollama.executable) }
    if (-not $exe -or -not (Test-Path -LiteralPath $exe)) { $found = Get-Command ollama -ErrorAction SilentlyContinue; $exe = if ($found) { $found.Source } else { Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe' } }
    if (-not (Test-Path -LiteralPath $exe)) { Report 'Ollama' 'fail' 'Not found for this account.' 'Install Ollama from https://ollama.com/download, or set ollama.executable in config.json to a copy this account can run.' }
    else {
        Report 'Ollama' 'ok' "Found at $exe."
        try {
            $v = Invoke-RestMethod 'http://127.0.0.1:11434/api/version' -TimeoutSec 3
            Report 'Ollama server' 'ok' "Already running (version $($v.version)). AWC will use it, even if another Windows account started it."
            $tags = Invoke-RestMethod 'http://127.0.0.1:11434/api/tags' -TimeoutSec 5
            $has = @($tags.models | ForEach-Object { $_.name }) -contains $Model
            Report "Model $Model" $(if ($has) { 'ok' } else { 'info' }) $(if ($has) { 'Downloaded.' } else { 'Not downloaded (Setup-AWC.ps1 downloads it, about 6 GB).' })
        } catch {
            Report 'Ollama server' 'info' 'Not running. AWC starts it when you press Start.'
            $models = Join-Path $env:USERPROFILE '.ollama\models'
            Report 'Model files' 'info' $(if (Test-Path $models) { "This account has its own model folder ($models)." } else { "This account has no model folder yet; Ollama keeps models per account unless OLLAMA_MODELS points to a shared folder." })
        }
    }

    Step 'AWC files'
    foreach ($f in 'config.json', 'wiring.json', 'stack\.env', 'stack\compose.yaml') {
        $exists = Test-Path (Join-Path $root $f)
        Report $f $(if ($exists) { 'ok' } elseif ($f -eq 'config.json') { 'info' } else { 'fail' }) $(if ($exists) { 'Present.' } elseif ($f -eq 'config.json') { 'Missing; the first launch creates it.' } else { 'Missing.' }) $(if (-not $exists -and $f -ne 'config.json') { 'Get a complete copy of AWC.' } else { '' })
    }
    foreach ($s in 'tools-key', 'vm-token', 'mcp-key', 'mem0-key') {
        $exists = Test-Path (Join-Path $secrets "$s.txt")
        Report "Key $s" $(if ($exists) { 'ok' } else { 'info' }) $(if ($exists) { 'Present (private, not shown).' } else { 'Not created yet (Setup-AWC.ps1 creates it).' })
    }
    $readable = $true
    try { if (Test-Path (Join-Path $secrets 'tools-key.txt')) { [void](Get-Content (Join-Path $secrets 'tools-key.txt') -Raw) } } catch { $readable = $false }
    if (-not $readable) { Report 'Keys readable' 'fail' 'This account cannot read stack\secrets.' 'Run setup from the account that owns the folder, or give this account access.' }

    Step 'Ports'
    foreach ($port in 3000, 8080, 8765, 8888, 11434) {
        $listen = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
        $owner = if ($listen) { (Get-Process -Id $listen.OwningProcess -ErrorAction SilentlyContinue).ProcessName } else { '' }
        Report "Port $port" 'info' $(if ($listen) { "In use by $owner (fine if it is AWC's own service)." } else { 'Free.' })
    }

    Write-Host ''
    if ($problems) { Write-Host "$problems thing(s) must be fixed before AWC can run for this account." -ForegroundColor Red; exit 1 }
    Write-Host 'This account is ready. Run .\Setup-AWC.ps1 (without -Verify) to install, or Launch-AI-Workstation.vbs if AWC is already set up.' -ForegroundColor Green
    if (Test-Path (Join-Path $root 'Test-AWCHealth.ps1')) { Write-Host 'Then check everything end to end with: .\Test-AWCHealth.ps1 -Full' }
    exit 0
}

# ---------------------------------------------------------------- install
Step 'Checking Docker Desktop'
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { Fail 'Docker Desktop is not installed. Install it from https://docs.docker.com/desktop/ and run this again.' }
if (-not (Test-Native 'docker' @('info')).Ok) { Fail 'Docker Desktop is not running. Start it, wait for it to say "Engine running", then run this again.' }
Write-Host '   Docker is running.'

Step 'Checking Ollama'
$configPath = Join-Path $root 'config.json'
$ollama = $null
if (Test-Path -LiteralPath $configPath) {
    $ollama = [Environment]::ExpandEnvironmentVariables([string](Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).ollama.executable)
}
if (-not $ollama -or -not (Test-Path -LiteralPath $ollama)) {
    $found = Get-Command ollama -ErrorAction SilentlyContinue
    $ollama = if ($found) { $found.Source } else { Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe' }
}
if (-not (Test-Path -LiteralPath $ollama)) { Fail 'Ollama is not installed. Install it from https://ollama.com/download and run this again.' }
Write-Host "   Ollama: $ollama"
if (-not (Test-Path -LiteralPath $configPath)) {
    Write-Host '   No config.json yet: the first launch of Launch-AI-Workstation.vbs creates it.'
}
# Ollama's own app starts at sign-in with a 4K window, which silently cuts long prompts (made-up
# answers). Setting these for the user means every Ollama start uses AWC's settings, not only AWC's.
$ollamaEnv = @{ OLLAMA_CONTEXT_LENGTH = '32768'; OLLAMA_FLASH_ATTENTION = '1'; OLLAMA_KV_CACHE_TYPE = 'q8_0' }
$restartOllama = $false
foreach ($name in $ollamaEnv.Keys) {
    if ([Environment]::GetEnvironmentVariable($name, 'User') -ne $ollamaEnv[$name]) {
        [Environment]::SetEnvironmentVariable($name, $ollamaEnv[$name], 'User'); $restartOllama = $true
    }
    Set-Item -Path "env:$name" -Value $ollamaEnv[$name]
}
if ($restartOllama) {
    Write-Host '   Set Ollama to a 32K context for this account.'
    $running = @(Get-Process -Name 'ollama', 'ollama app' -ErrorAction SilentlyContinue)
    if ($running) {
        # Restart it so the new window size applies now, not after the next sign-in.
        $running | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden
        Start-Sleep -Seconds 3
        Write-Host '   Restarted Ollama with the new settings.'
    }
}
if (-not (Test-Native $ollama @('list')).Ok) {
    Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden
    Start-Sleep -Seconds 4
}

Step 'Creating private keys'
[System.IO.Directory]::CreateDirectory($secrets) | Out-Null
# Keys from before the VMs were renamed are kept under their new name.
$oldToken = Join-Path $secrets 'sandbox-token.txt'
if ((Test-Path $oldToken) -and -not (Test-Path (Join-Path $secrets 'vm-token.txt'))) { Copy-Item $oldToken (Join-Path $secrets 'vm-token.txt') }
foreach ($name in 'tools-key', 'vm-token', 'mcp-key') {
    $path = Join-Path $secrets "$name.txt"
    if (-not (Test-Path -LiteralPath $path)) { [IO.File]::WriteAllText($path, (New-Secret)); Write-Host "   Created $name." }
    else { Write-Host "   Kept existing $name." }
}
$mem0Path = Join-Path $secrets 'mem0-key.txt'
if ($Mem0KeyFile) { [IO.File]::WriteAllText($mem0Path, (Get-Content -LiteralPath $Mem0KeyFile -Raw).Trim()) }
if (-not (Test-Path -LiteralPath $mem0Path)) {
    [IO.File]::WriteAllText($mem0Path, 'not-configured')
    Write-Host '   Memory tools are off until a Mem0 API key is supplied (-Mem0KeyFile).'
}
# First-run tool connections for a brand-new Open WebUI. Afterwards the wiring board manages them.
$toolsKey = (Get-Content -LiteralPath (Join-Path $secrets 'tools-key.txt') -Raw).Trim()
$connections = @(
    @{ url = 'http://awc-tool-server:8000'; path = 'vm/openapi.json'; type = 'openapi'; auth_type = 'bearer'; key = $toolsKey
        config = @{ enable = $true }; info = @{ id = 'awc-vm'; name = 'AWC VMs'; description = 'Two safe Linux VMs and their functions' } },
    @{ url = 'http://awc-tool-server:8000'; path = 'memory/openapi.json'; type = 'openapi'; auth_type = 'bearer'; key = $toolsKey
        config = @{ enable = $true }; info = @{ id = 'awc-memory'; name = 'AWC memory'; description = 'Long-term memory' } }
)
[IO.File]::WriteAllText((Join-Path $secrets 'webui.env'), "TOOL_SERVER_CONNECTIONS=$(ConvertTo-Json @($connections) -Compress -Depth 5)`n")

if (-not $SkipModel) {
    Step "Checking the model ($Model)"
    $list = (Test-Native $ollama @('list')).Text
    if ($list -match 'could not connect') {
        Write-Host '   Ollama is not running, so the model check was skipped. Start AWC, then run: ollama pull ' $Model
    } elseif ($list -match [regex]::Escape($Model)) {
        Write-Host '   Already downloaded.'
    } else {
        Write-Host '   Downloading (about 6 GB). This can take a while.'
        Invoke-Native $ollama @('pull', $Model)
    }
}

Step 'Building and starting the AWC stack'
foreach ($volume in 'open-webui', 'searxng-data') { Invoke-Native 'docker' @('volume', 'create', $volume) }
# Build every image, including the on-demand VMs (about 10 minutes the first time), then
# start the always-on services. The VMs stay off until switched on or needed by a task.
$env:AWC_LISTS_DATE = Get-Date -Format 'yyyy-MM-dd'
Invoke-Native 'docker' @('compose', '-f', (Join-Path $stack 'compose.yaml'), '--profile', 'vm', 'build')
Invoke-Native 'docker' @('compose', '-f', (Join-Path $stack 'compose.yaml'), 'up', '-d')

Step 'Waiting for Open WebUI'
$deadline = (Get-Date).AddMinutes(3)
do {
    Start-Sleep -Seconds 5
    $health = (Test-Native 'docker' @('inspect', '-f', '{{.State.Health.Status}}', 'awc-chat-openwebui')).Text.Trim()
} while ($health -ne 'healthy' -and (Get-Date) -lt $deadline)
Write-Host "   Open WebUI: $health"

Step 'Wiring the modules together'
$wiring = Test-Native 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'Set-AWCWiring.ps1'), '-Action', 'Apply', '-Json')
if ($wiring.Text -match 'no account yet') {
    Write-Host '   Open http://localhost:3000 and create your account (the first one is the admin).' -ForegroundColor Yellow
    Write-Host '   Then open the AWC control panel from the tray and press Repair on the Wiring tab, or run: .\Set-AWCWiring.ps1 -Action Repair' -ForegroundColor Yellow
} else {
    Write-Host '   Done: Open WebUI and OpenHands know about the VMs, memory and web search.'
}

Step 'Health checks'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Test-AWCHealth.ps1')
$search = Test-Native 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'Test-AWCHealth.ps1'), '-Json')
if ($search.Text -match '"fixId":"fix-search"') {
    Write-Host '   Web search found nothing, so SearXNG is being given more search sites.'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Test-AWCHealth.ps1') -Fix fix-search
}
Write-Host ''
Write-Host 'Done. Double-click Launch-AI-Workstation.vbs to start the tray.' -ForegroundColor Green
Write-Host 'In Open WebUI, start a new chat: the starter prompts show what the assistant can do with the VMs, memory and search.'
Write-Host 'The AWC control panel (right-click the tray robot) has the wiring board, live activity and health checks.'
