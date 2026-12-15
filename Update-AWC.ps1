# AWC updater - Windows PowerShell 5.1
# Checks for newer Open WebUI and SearXNG images, backs up first, installs them,
# checks they work, and puts the old versions back if they do not.
# Also refreshes the VM and tool images (with new yt-dlp, Firefox and ad-block lists)
# and reports whether llama.cpp has a newer build than the pinned one.
#
#   .\Update-AWC.ps1            check, show what is new, ask before installing
#   .\Update-AWC.ps1 -CheckOnly only report what is new
#   .\Update-AWC.ps1 -Yes       install without asking
param(
    [switch]$CheckOnly,
    [switch]$Yes
)
$ErrorActionPreference = 'Stop'
# The AWC Outputs folder is chosen in the control panel and kept in the user's AWC_OUTPUTS
# environment variable; read it fresh so Docker always gets the same folder.
$userOutputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User'); if ($userOutputs) { $env:AWC_OUTPUTS = $userOutputs }
$root = $PSScriptRoot
$stack = Join-Path $root 'stack'
$composeFile = Join-Path $stack 'compose.yaml'
$envFile = Join-Path $stack '.env'
$previousEnv = Join-Path $stack '.env.previous'
$settings = Get-Content -LiteralPath (Join-Path $root 'config.json') -Raw | ConvertFrom-Json
$webuiPort = if ($settings.interface.webui_port) { [int]$settings.interface.webui_port } else { 3000 }
$searxngPort = if ($settings.interface.searxng_port) { [int]$settings.interface.searxng_port } else { 8080 }
$logPath = Join-Path $root 'runtime\Workstation.log'

$images = @(
    @{ Key='OPEN_WEBUI_IMAGE'; Name='Open WebUI'; Repo='ghcr.io/open-webui/open-webui'; Tag='main'; Service='awc-chat-openwebui' },
    @{ Key='SEARXNG_IMAGE'; Name='SearXNG'; Repo='searxng/searxng'; Tag='latest'; Service='awc-websearch-searxng' }
)

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Write-Log([string]$Message) {
    try { Add-Content -LiteralPath $logPath -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] Update: $Message" } catch {}
}
function Invoke-Docker {
    # Docker prints progress on stderr; only the exit code means failure.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & docker @args 2>&1 } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "docker $($args -join ' ') failed: $(($output | Select-Object -Last 3) -join ' ')" }
    return $output
}
function Read-EnvValues {
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $envFile) {
        if ($line -match '^\s*([A-Z_]+)=(.+)$') { $values[$Matches[1]] = $Matches[2].Trim() }
    }
    return $values
}
function Set-EnvValue([string]$Key, [string]$Value) {
    $lines = Get-Content -LiteralPath $envFile
    $lines = $lines | ForEach-Object { if ($_ -match "^$Key=") { "$Key=$Value" } else { $_ } }
    [IO.File]::WriteAllLines($envFile, [string[]]$lines, (New-Object Text.UTF8Encoding $false))
}
function Get-PinnedDigest([string]$Repo, [string]$Tag) {
    $digests = Invoke-Docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "${Repo}:$Tag"
    $match = $digests | Where-Object { $_ -like "$Repo@sha256:*" } | Select-Object -First 1
    if (!$match) { throw "No digest found for ${Repo}:$Tag" }
    return [string]$match
}
function Test-Url([string]$Url) {
    try { return (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5).StatusCode -eq 200 } catch { return $false }
}
function Wait-Healthy([int]$Seconds = 180) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if ((Test-Url "http://127.0.0.1:$webuiPort/health") -and (Test-Url "http://127.0.0.1:$searxngPort/")) { return $true }
        Start-Sleep -Seconds 3
    }
    return $false
}
function Ask([string]$Question) {
    if ($Yes) { return $true }
    $answer = Read-Host "$Question [y/n]"
    return $answer -match '^(y|yes)$'
}

Say ''
Say 'AI Workstation updates' 'Cyan'
Say '======================' 'Cyan'
$null = Invoke-Docker info --format '{{.ServerVersion}}'

# 1. Open WebUI and SearXNG
$current = Read-EnvValues
$changes = @()
foreach ($image in $images) {
    Say "Checking $($image.Name)..."
    Invoke-Docker pull "$($image.Repo):$($image.Tag)" | Out-Null
    $latest = Get-PinnedDigest $image.Repo $image.Tag
    if ($latest -ne $current[$image.Key]) {
        Say "  New version available." 'Yellow'
        $changes += @{ Image=$image; Digest=$latest }
    } else {
        Say "  Up to date." 'Green'
    }
}

# 2. The model engine: llama.cpp and llama-swap are pinned in stack\llama\Install-LlamaCpp.ps1
# (tag and checksum together), so this only tells you when a newer build exists.
try {
    $installer = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'stack\llama\Install-LlamaCpp.ps1') -Raw
    $pinned = if ($installer -match "\`$llamaTag = '(b\d+)'") { $Matches[1] } else { '?' }
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/ggml-org/llama.cpp/releases/latest' -TimeoutSec 10 -Headers @{ 'User-Agent' = 'awc-updater' }
    $newest = [string]$release.tag_name
    if ($newest -match '^b\d+$' -and $pinned -match '^b\d+$' -and [int]$newest.Substring(1) -gt [int]$pinned.Substring(1)) {
        Say "llama.cpp: $pinned pinned, $newest available. It updates when AWC's pinned version is moved on (a new tag and checksum in stack\llama\Install-LlamaCpp.ps1)." 'Yellow'
    } else {
        Say "llama.cpp: $pinned is current." 'Green'
    }
} catch {
    Say "llama.cpp: could not check for a new version ($($_.Exception.Message))." 'DarkYellow'
}Say 'Not covered here: the Memory (Mem0) service and OpenHands, which are pinned to tested versions.' 'DarkGray'

if ($CheckOnly) { Say ''; Say 'Check only: nothing was changed.'; exit 0 }

# 3. Install the new images, with a backup and an automatic rollback
if ($changes.Count -and (Ask 'Install the new versions now? Chats and settings are backed up first.')) {
    $backupDir = Join-Path $root ('backups\updates\' + (Get-Date -Format 'yyyy-MM-dd_HHmmss'))
    [IO.Directory]::CreateDirectory($backupDir) | Out-Null
    Say "Backing up to $backupDir"
    Copy-Item -LiteralPath $envFile -Destination $previousEnv -Force
    Copy-Item -LiteralPath $envFile -Destination (Join-Path $backupDir '.env')
    # SQLite's own backup call gives a consistent copy while Open WebUI is running.
    Invoke-Docker exec awc-chat-openwebui python -c "import sqlite3; s=sqlite3.connect('/app/backend/data/webui.db'); d=sqlite3.connect('/tmp/webui-backup.db'); s.backup(d); d.close(); s.close()" | Out-Null
    Invoke-Docker cp 'awc-chat-openwebui:/tmp/webui-backup.db' (Join-Path $backupDir 'webui.db') | Out-Null
    Invoke-Docker exec awc-chat-openwebui rm -f /tmp/webui-backup.db | Out-Null
    Write-Log "backup written to $backupDir."
    # And a full snapshot on the backup disk (Backup-AWC.ps1), if it is connected.
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Backup-AWC.ps1') -Quiet | Out-Null

    foreach ($change in $changes) { Set-EnvValue $change.Image.Key $change.Digest }
    $services = $changes | ForEach-Object { $_.Image.Service }
    Say "Installing: $(($changes | ForEach-Object { $_.Image.Name }) -join ', ')"
    Invoke-Docker compose -f $composeFile up -d @services | Out-Null
    Say 'Waiting for the services to answer (Open WebUI can take a minute or two after an update)...'
    if (Wait-Healthy) {
        Say 'Update installed and working.' 'Green'
        Write-Log "installed $(($changes | ForEach-Object { $_.Digest }) -join ', ')."
    } else {
        Say 'The new version did not start properly. Putting the previous version back...' 'Red'
        Copy-Item -LiteralPath $previousEnv -Destination $envFile -Force
        if ($services -contains 'awc-chat-openwebui') {
            Invoke-Docker compose -f $composeFile stop awc-chat-openwebui | Out-Null
            Invoke-Docker compose -f $composeFile rm -f awc-chat-openwebui | Out-Null
            Invoke-Docker compose -f $composeFile create awc-chat-openwebui | Out-Null
            Invoke-Docker cp (Join-Path $backupDir 'webui.db') 'awc-chat-openwebui:/app/backend/data/webui.db' | Out-Null
        }
        Invoke-Docker compose -f $composeFile up -d @services | Out-Null
        if (Wait-Healthy) { Say 'Previous version restored and working.' 'Yellow' } else { Say "Still not answering. The backup is in $backupDir." 'Red' }
        Write-Log 'update failed; rolled back.'
    }
} elseif ($changes.Count) {
    Say 'Skipped. Nothing was changed.'
}

# 4. VMs and tool server: rebuild on the latest Python base image, with fresh tools and filter lists
if (Ask 'Refresh the VM and tool images too (newer yt-dlp, Firefox and ad-block lists)? The VMs are switched off; files in the Persistent VM are kept.') {
    Say 'Rebuilding the VM and tool images (about 5 minutes)...'
    # A new date makes Docker fetch the ad-block and malware lists again.
    $env:AWC_LISTS_DATE = Get-Date -Format 'yyyy-MM-dd'
    Invoke-Docker compose -f $composeFile --profile vm build --pull awc-vm-persistent awc-tool-server | Out-Null
    # The VMs stay off; they pick up the new image the next time they are switched on.
    Invoke-Docker compose -f $composeFile --profile vm rm -s -f awc-vm-persistent awc-vm-nonpersistent | Out-Null
    Invoke-Docker compose -f $composeFile up -d awc-tool-server | Out-Null
    Say 'VM and tool images refreshed. Files in the Persistent VM are kept.' 'Green'
    Write-Log 'VM and tool images rebuilt.'
}
Say ''
Say 'Done.' 'Cyan'
