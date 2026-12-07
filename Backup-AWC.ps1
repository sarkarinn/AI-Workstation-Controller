<#
.SYNOPSIS
    Backs up what AWC cannot download again: chats and settings, memories, OpenHands
    conversations, the Persistent VM's files, AWC Outputs, config.json and the keys.

.DESCRIPTION
    Uses restic (the Windows program, pinned and checked by SHA-256, fetched into tools\restic on
    first use), so backups are encrypted, de-duplicated snapshots: each one costs only what changed.
    Kept: 7 daily, 4 weekly and 6 monthly snapshots. Models, Docker images and caches are left out
    because they can be downloaded again.
    Docker only copies the containers' data onto this disk (runtime\backup-staging); restic itself
    runs on Windows, because Docker Desktop can lose track of a USB disk that sleeps or reconnects.

      .\Backup-AWC.ps1                      make a snapshot now (Action Backup)
      .\Backup-AWC.ps1 -Action List         list the snapshots
      .\Backup-AWC.ps1 -Action Restore      copy the latest snapshot into a new folder
                                            (Documents\AWC Restore <time>); nothing live is overwritten
      .\Backup-AWC.ps1 -Action Check        check the backup disk's data is intact

    The backup disk is config.json "backup": { "destination": "..." } (nothing is backed up until it is set).
    If the disk is not connected, the backup is skipped and the reason is logged.
    The password is stack\secrets\backup-password.txt, made on the first run. Without it the
    backups cannot be opened: keep a copy somewhere safe, away from this PC.
    Workstation-Service.ps1 runs a backup after each start; Update-AWC.ps1 before an update.
#>
param(
    [ValidateSet('Backup', 'List', 'Restore', 'Check')]
    [string]$Action = 'Backup',
    [string]$Snapshot = 'latest',
    [string]$To,
    [int]$WaitSeconds = 0,  # used after a start, so the databases are up first
    [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
if ($WaitSeconds -gt 0) { Start-Sleep -Seconds $WaitSeconds }
$root = $PSScriptRoot
$runtime = Join-Path $root 'runtime'
$log = Join-Path $runtime 'backup.log'
$status = Join-Path $runtime 'backup-last.json'
[void](New-Item -ItemType Directory -Force $runtime)
# restic for Windows. To update: change the version and the SHA-256 together (from the release's SHA256SUMS).
$resticVersion = '0.19.1'
$resticSha = 'da948ad707ed690426473aaba2046cd61f8f90f6f0e7dab6be0d5796531de67d'
$resticDir = Join-Path $root 'tools\restic'
$resticExe = Join-Path $resticDir 'restic.exe'
# The copying is done with the tool server's image, which every AWC install has.
$copyImage = 'awc-tools:1.0'

function Write-Log([string]$Text) {
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Text
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
    if (-not $Quiet) { Write-Host $Text }
}

function Save-Status([bool]$Ok, [string]$Text) {
    @{ ok = $Ok; at = (Get-Date).ToString('o'); text = $Text } | ConvertTo-Json -Compress |
        Set-Content -LiteralPath $status -Encoding UTF8
}

function Stop-Backup([string]$Text) { Write-Log $Text; Save-Status $false $Text; exit 1 }

# Where the backups go: set per PC, because drive letters differ between PCs.
$destination = $null
$configFile = Join-Path $root 'config.json'
if (Test-Path -LiteralPath $configFile) {
    try {
        $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.backup -and $cfg.backup.destination) { $destination = [string]$cfg.backup.destination }
    } catch { }
}
if (-not $destination) {
    $msg = 'Backup skipped: no backup disk is set. Add "backup": { "destination": "X:\\AWC Backups" } to config.json.'
    Write-Log $msg
    if ($Action -eq 'Backup') { Save-Status $false $msg; exit 0 } else { throw $msg }
}
$drive = [IO.Path]::GetPathRoot($destination)
if (-not (Test-Path -LiteralPath $drive)) {
    $msg = "Backup skipped: the backup disk ($drive) is not connected."
    Write-Log $msg
    if ($Action -eq 'Backup') { Save-Status $false $msg; exit 0 } else { throw $msg }
}
[void](New-Item -ItemType Directory -Force $destination)

# The password, made once. It never leaves stack\secrets.
$password = Join-Path $root 'stack\secrets\backup-password.txt'
if (-not (Test-Path -LiteralPath $password)) {
    [void](New-Item -ItemType Directory -Force (Split-Path $password))
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    [IO.File]::WriteAllText($password, [Convert]::ToBase64String($bytes))
    Write-Log 'Made a new backup password in stack\secrets\backup-password.txt. Keep a copy somewhere safe.'
}

# restic itself, fetched once and checked.
if (-not (Test-Path -LiteralPath $resticExe)) {
    [void](New-Item -ItemType Directory -Force $resticDir)
    $zip = Join-Path $resticDir 'restic.zip'
    try {
        $ProgressPreference = 'SilentlyContinue'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -UseBasicParsing -OutFile $zip -Uri "https://github.com/restic/restic/releases/download/v$resticVersion/restic_${resticVersion}_windows_amd64.zip"
    } catch { Stop-Backup "Could not download restic: $($_.Exception.Message)" }
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $resticSha) { Remove-Item -LiteralPath $zip -Force; Stop-Backup 'The restic download did not match its checksum, so it was deleted.' }
    Expand-Archive -LiteralPath $zip -DestinationPath $resticDir -Force
    Remove-Item -LiteralPath $zip -Force
    $exe = Get-ChildItem -LiteralPath $resticDir -Filter 'restic*.exe' | Select-Object -First 1
    if ($exe.FullName -ne $resticExe) { Move-Item -LiteralPath $exe.FullName -Destination $resticExe -Force }
}

$ErrorActionPreference = 'Continue'  # native programs write progress to stderr; results are checked by exit code

function Invoke-Restic([string[]]$Arguments) {
    $env:RESTIC_REPOSITORY = $destination
    $env:RESTIC_PASSWORD_FILE = $password
    $out = & $resticExe @Arguments 2>&1 | ForEach-Object { "$_" }
    return @{ code = $LASTEXITCODE; out = $out }
}

function Get-VolumeAt([string]$Container, [string]$Destination) {
    $json = docker inspect $Container 2>$null | Out-String
    if (-not $json.Trim()) { return $null }
    $m = (($json | ConvertFrom-Json)[0].Mounts | Where-Object { $_.Destination -eq $Destination -and $_.Type -eq 'volume' } | Select-Object -First 1)
    if ($m) { return $m.Name } else { return $null }
}

function Test-Running([string]$Container) { (docker inspect -f '{{.State.Running}}' $Container 2>$null) -eq 'true' }

# Copies a Docker volume into a staging folder (tar, so the excluded parts are never copied).
function Copy-Volume([string]$Volume, [string]$Name, [string[]]$Exclude = @()) {
    $out = Join-Path $staging $Name
    [void](New-Item -ItemType Directory -Force $out)
    $ex = ($Exclude | ForEach-Object { "--exclude='$_'" }) -join ' '
    docker run --rm --network none --user 0 --entrypoint sh -v "${Volume}:/src:ro" -v "${out}:/out" $copyImage -c "tar -C /src $ex -cf - . | tar -C /out -xf -" 2>&1 | Out-Null
    return $LASTEXITCODE -eq 0
}

# A new backup disk needs a repository first.
if (-not (Test-Path -LiteralPath (Join-Path $destination 'config'))) {
    $r = Invoke-Restic @('init')
    if ($r.code -ne 0) { Stop-Backup "Could not prepare the backup disk: $($r.out | Select-Object -Last 1)" }
    Write-Log "Prepared $destination for backups."
}

switch ($Action) {
    'List' {
        $r = Invoke-Restic @('snapshots', '--compact')
        $r.out | Where-Object { $_ -notmatch '^\s*$' } | ForEach-Object { Write-Host $_ }
        exit $r.code
    }
    'Check' {
        $r = Invoke-Restic @('check')
        Write-Log ("Check: " + ($(if ($r.code -eq 0) { 'the backups are intact.' } else { "problems found: $($r.out | Select-Object -Last 1)" })))
        exit $r.code
    }
    'Restore' {
        if (-not $To) { $To = Join-Path ([Environment]::GetFolderPath('MyDocuments')) ("AWC Restore {0:yyyy-MM-dd HHmm}" -f (Get-Date)) }
        if ((Test-Path -LiteralPath $To) -and (Get-ChildItem -LiteralPath $To -Force | Select-Object -First 1)) { throw "$To is not empty. Choose a new folder with -To." }
        [void](New-Item -ItemType Directory -Force $To)
        $r = Invoke-Restic @('restore', $Snapshot, '--target', $To)
        Write-Log ("Restore of $Snapshot into ${To}: " + ($(if ($r.code -eq 0) { 'done.' } else { "failed: $($r.out | Select-Object -Last 1)" })))
        exit $r.code
    }
}

# ---- Backup ----
$started = Get-Date
$staging = Join-Path $runtime 'backup-staging'
Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
$copies = Join-Path $staging 'consistent-copies'
[void](New-Item -ItemType Directory -Force $copies)
$notes = @()

# Open WebUI: a consistent copy of the database while it runs, plus its uploads and search index.
$webuiVolume = Get-VolumeAt 'awc-chat-openwebui' '/app/backend/data'
if (-not $webuiVolume) { $webuiVolume = 'open-webui' }
$webuiExclude = @('./cache', './webui.before-*.db')
if (Test-Running 'awc-chat-openwebui') {
    docker exec awc-chat-openwebui python -c "import sqlite3; s=sqlite3.connect('/app/backend/data/webui.db'); d=sqlite3.connect('/tmp/awc-webui-backup.db'); s.backup(d); d.close()" 2>$null
    docker cp awc-chat-openwebui:/tmp/awc-webui-backup.db (Join-Path $copies 'webui.db') 2>$null | Out-Null
    docker exec awc-chat-openwebui rm -f /tmp/awc-webui-backup.db 2>$null
    if (Test-Path -LiteralPath (Join-Path $copies 'webui.db')) { $webuiExclude += './webui.db*' }
}
if (docker volume ls -q --filter "name=^$webuiVolume$") {
    if (-not (Copy-Volume $webuiVolume 'open-webui' $webuiExclude)) { $notes += 'Open WebUI files could not be copied' }
} else { $notes += 'Open WebUI not found' }

# Mem0: a database dump while it runs; the raw database files only when it is stopped.
if (Test-Running 'awc-memory-database') {
    docker exec awc-memory-database sh -c "pg_dumpall -U postgres > /tmp/awc-mem0.sql" 2>$null
    docker cp awc-memory-database:/tmp/awc-mem0.sql (Join-Path $copies 'mem0.sql') 2>$null | Out-Null
    docker exec awc-memory-database rm -f /tmp/awc-mem0.sql 2>$null
}
if (-not (Test-Path -LiteralPath (Join-Path $copies 'mem0.sql'))) {
    $pg = Get-VolumeAt 'awc-memory-database' '/var/lib/postgresql/data'
    if ($pg -and -not (Test-Running 'awc-memory-database')) { [void](Copy-Volume $pg 'mem0-database') }
    elseif (docker ps -a -q -f name=^awc-memory-database$) { $notes += 'Mem0 left out (no dump)' }
}
$mem0History = Join-Path $root 'stack\memory\mem0-src\server\history'
if (Test-Path -LiteralPath $mem0History) { Copy-Item -LiteralPath $mem0History -Destination (Join-Path $staging 'mem0-history') -Recurse -Force }

# OpenHands: settings, profiles and conversations, and its projects.
foreach ($pair in @(@('/home/openhands/.openhands', 'openhands'), @('/projects', 'openhands-projects'))) {
    $v = Get-VolumeAt 'awc-coding-openhands' $pair[0]
    if ($v) { if (-not (Copy-Volume $v $pair[1])) { $notes += "OpenHands $($pair[1]) could not be copied" } }
}

# The Persistent VM's home.
if (docker volume ls -q --filter name=^awc-vm-home$) { [void](Copy-Volume 'awc-vm-home' 'persistent-vm-home') }

# Windows files: config.json, the keys and AWC Outputs (backed up where they are).
Copy-Item -LiteralPath $configFile -Destination (Join-Path $copies 'config.json') -ErrorAction SilentlyContinue
$paths = @($staging, (Join-Path $root 'stack\secrets'))
$outputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User')
if (-not $outputs) { $outputs = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs' }
if (Test-Path -LiteralPath $outputs) { $paths += $outputs }

$r = Invoke-Restic (@('backup', '--host', 'awc', '--tag', 'awc') + $paths)
Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
if ($r.code -ne 0 -and $r.code -ne 3) {  # 3: done, but some files could not be read
    Stop-Backup "Backup failed: $($r.out | Select-Object -Last 2 | Out-String)".Trim()
}
$added = ($r.out | Where-Object { $_ -match '^Added to the repository' } | Select-Object -First 1)
$f = Invoke-Restic @('forget', '--host', 'awc', '--tag', 'awc', '--group-by', 'host,tags',
                     '--keep-daily', '7', '--keep-weekly', '4', '--keep-monthly', '6', '--prune')
$size = '{0:N0} MB' -f ((Get-ChildItem -LiteralPath $destination -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB)
$msg = "Backup done in {0:N0} s to {1}. {2} The backup disk holds {3} in all.{4}" -f ((Get-Date) - $started).TotalSeconds, $destination,
    $(if ($added) { $added.Trim() + '.' } else { '' }), $size, $(if ($notes) { ' Note: ' + ($notes -join '; ') + '.' } else { '' })
if ($r.code -eq 3) { $msg += ' Some files could not be read (see runtime\backup.log).'; $r.out | Where-Object { $_ -match 'error' } | Select-Object -First 5 | ForEach-Object { Write-Log "  $_" } }
if ($f.code -ne 0) { $msg += ' Tidying old snapshots failed; it will be tried again next time.' }
Write-Log $msg
Save-Status $true $msg
exit 0
