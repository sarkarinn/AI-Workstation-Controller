<#
.SYNOPSIS
    Backs up what AWC cannot download again: chats and settings, memories, OpenHands
    conversations, the Persistent VM's files, AWC Outputs, config.json and the keys.

.DESCRIPTION
    Uses restic (the official Docker image, pinned by digest), so backups are encrypted,
    de-duplicated snapshots: each one costs only what changed. Kept: 7 daily, 4 weekly and
    6 monthly snapshots. Models, Docker images and caches are left out because they can be
    downloaded again.

      .\Backup-AWC.ps1                      make a snapshot now (Action Backup)
      .\Backup-AWC.ps1 -Action List         list the snapshots
      .\Backup-AWC.ps1 -Action Restore      copy the latest snapshot into a new folder
                                            (Documents\AWC Restore <time>); nothing live is overwritten
      .\Backup-AWC.ps1 -Action Check        check the backup disk's data is intact

    The backup disk is config.json "backup": { "destination": "..." }, or H:\AWC Backups.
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
$restic = 'restic/restic@sha256:136600b6ff6843d61d355f7f71f460a166429f35de6fd11b568fece3c9a4d510'  # 0.19.1
$runtime = Join-Path $root 'runtime'
$log = Join-Path $runtime 'backup.log'
$status = Join-Path $runtime 'backup-last.json'
[void](New-Item -ItemType Directory -Force $runtime)

function Write-Log([string]$Text) {
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Text
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
    if (-not $Quiet) { Write-Host $Text }
}

function Save-Status([bool]$Ok, [string]$Text) {
    @{ ok = $Ok; at = (Get-Date).ToString('o'); text = $Text } | ConvertTo-Json -Compress |
        Set-Content -LiteralPath $status -Encoding UTF8
}

# Where the backups go.
$destination = 'H:\AWC Backups'
$configFile = Join-Path $root 'config.json'
if (Test-Path -LiteralPath $configFile) {
    try {
        $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.backup -and $cfg.backup.destination) { $destination = [string]$cfg.backup.destination }
    } catch { }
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
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    [IO.File]::WriteAllText($password, [Convert]::ToBase64String($bytes))
    Write-Log 'Made a new backup password in stack\secrets\backup-password.txt. Keep a copy somewhere safe.'
}

$ErrorActionPreference = 'Continue'  # docker writes progress to stderr; results are checked by exit code

function Invoke-Restic([string[]]$Mounts, [string[]]$Arguments) {
    $docker = @('run', '--rm', '--network', 'none', '--hostname', 'awc',
                '-e', 'RESTIC_REPOSITORY=/repo', '-e', 'RESTIC_PASSWORD_FILE=/run/backup-password',
                '-e', 'RESTIC_CACHE_DIR=/cache', '-v', 'awc-backup-cache:/cache',
                '-v', "${password}:/run/backup-password:ro", '-v', "${destination}:/repo") + $Mounts + @($restic) + $Arguments
    $out = & docker @docker 2>&1 | ForEach-Object { "$_" }
    return @{ code = $LASTEXITCODE; out = $out }
}

function Get-VolumeAt([string]$Container, [string]$Destination) {
    $json = docker inspect $Container 2>$null | Out-String
    if (-not $json.Trim()) { return $null }
    $m = (($json | ConvertFrom-Json)[0].Mounts | Where-Object { $_.Destination -eq $Destination -and $_.Type -eq 'volume' } | Select-Object -First 1)
    if ($m) { return $m.Name } else { return $null }
}

function Test-Running([string]$Container) { (docker inspect -f '{{.State.Running}}' $Container 2>$null) -eq 'true' }

# A new backup disk needs a repository first.
if (-not (Test-Path -LiteralPath (Join-Path $destination 'config'))) {
    $r = Invoke-Restic @() @('init')
    if ($r.code -ne 0) { $msg = "Could not prepare the backup disk: $($r.out | Select-Object -Last 1)"; Write-Log $msg; Save-Status $false $msg; exit 1 }
    Write-Log "Prepared $destination for backups."
}

switch ($Action) {
    'List' {
        $r = Invoke-Restic @() @('snapshots', '--compact')
        $r.out | Where-Object { $_ -notmatch '^\s*$' } | ForEach-Object { Write-Host $_ }
        exit $r.code
    }
    'Check' {
        $r = Invoke-Restic @() @('check')
        Write-Log ("Check: " + ($(if ($r.code -eq 0) { 'the backups are intact.' } else { "problems found: $($r.out | Select-Object -Last 1)" })))
        exit $r.code
    }
    'Restore' {
        if (-not $To) { $To = Join-Path ([Environment]::GetFolderPath('MyDocuments')) ("AWC Restore {0:yyyy-MM-dd HHmm}" -f (Get-Date)) }
        if ((Test-Path -LiteralPath $To) -and (Get-ChildItem -LiteralPath $To -Force | Select-Object -First 1)) { throw "$To is not empty. Choose a new folder with -To." }
        [void](New-Item -ItemType Directory -Force $To)
        $r = Invoke-Restic @('-v', "${To}:/restore") @('restore', $Snapshot, '--target', '/restore')
        Write-Log ("Restore of $Snapshot into ${To}: " + ($(if ($r.code -eq 0) { 'done.' } else { "failed: $($r.out | Select-Object -Last 1)" })))
        exit $r.code
    }
}

# ---- Backup ----
$started = Get-Date
$staging = Join-Path $runtime 'backup-staging'
Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
[void](New-Item -ItemType Directory -Force $staging)
$mounts = @('-v', "${staging}:/data/consistent-copies:ro")
$excludes = @()
$notes = @()

# Open WebUI: a consistent copy of the database while it runs, plus its uploads and search index.
$webuiVolume = Get-VolumeAt 'awc-chat-openwebui' '/app/backend/data'
if (-not $webuiVolume) { $webuiVolume = 'open-webui' }
if (Test-Running 'awc-chat-openwebui') {
    docker exec awc-chat-openwebui python -c "import sqlite3; s=sqlite3.connect('/app/backend/data/webui.db'); d=sqlite3.connect('/tmp/awc-webui-backup.db'); s.backup(d); d.close()" 2>$null
    docker cp awc-chat-openwebui:/tmp/awc-webui-backup.db (Join-Path $staging 'webui.db') 2>$null | Out-Null
    docker exec awc-chat-openwebui rm -f /tmp/awc-webui-backup.db 2>$null
    if (Test-Path -LiteralPath (Join-Path $staging 'webui.db')) { $excludes += @('--exclude', '/data/open-webui/webui.db*') }
    else { $notes += 'Open WebUI database copied as files' }
}
$mounts += @('-v', "${webuiVolume}:/data/open-webui:ro")
$excludes += @('--exclude', '/data/open-webui/cache', '--exclude', '/data/open-webui/webui.before-*.db')

# Mem0: a database dump while it runs; the raw database files only when it is stopped.
if (Test-Running 'awc-memory-database') {
    docker exec awc-memory-database sh -c "pg_dumpall -U postgres > /tmp/awc-mem0.sql" 2>$null
    docker cp awc-memory-database:/tmp/awc-mem0.sql (Join-Path $staging 'mem0.sql') 2>$null | Out-Null
    docker exec awc-memory-database rm -f /tmp/awc-mem0.sql 2>$null
}
if (-not (Test-Path -LiteralPath (Join-Path $staging 'mem0.sql'))) {
    $pg = Get-VolumeAt 'awc-memory-database' '/var/lib/postgresql/data'
    if ($pg -and -not (Test-Running 'awc-memory-database')) { $mounts += @('-v', "${pg}:/data/mem0-database:ro") }
    else { $notes += 'Mem0 left out (no dump)' }
}
$mem0History = Join-Path $root 'stack\memory\mem0-src\server\history'
if (Test-Path -LiteralPath $mem0History) { $mounts += @('-v', "${mem0History}:/data/mem0-history:ro") }

# OpenHands: settings, profiles and conversations, and its projects.
foreach ($pair in @(@('/home/openhands/.openhands', 'openhands'), @('/projects', 'openhands-projects'))) {
    $v = Get-VolumeAt 'awc-coding-openhands' $pair[0]
    if ($v) { $mounts += @('-v', "${v}:/data/$($pair[1]):ro") } else { $notes += "OpenHands $($pair[1]) not found" }
}

# The Persistent VM's home.
if (docker volume ls -q --filter name=^awc-vm-home$) { $mounts += @('-v', 'awc-vm-home:/data/persistent-vm-home:ro') }

# Windows files: AWC Outputs, config.json and the keys.
$outputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User')
if (-not $outputs) { $outputs = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs' }
if (Test-Path -LiteralPath $outputs) { $mounts += @('-v', "${outputs}:/data/awc-outputs:ro") }
Copy-Item -LiteralPath $configFile -Destination (Join-Path $staging 'config.json') -ErrorAction SilentlyContinue
$mounts += @('-v', "$(Join-Path $root 'stack\secrets'):/data/secrets:ro")

$r = Invoke-Restic $mounts (@('backup', '/data', '--host', 'awc', '--tag', 'awc') + $excludes)
Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
if ($r.code -ne 0 -and $r.code -ne 3) {  # 3: done, but some files could not be read
    $msg = "Backup failed: $($r.out | Select-Object -Last 2 | Out-String)".Trim()
    Write-Log $msg; Save-Status $false $msg; exit 1
}
$added = ($r.out | Where-Object { $_ -match '^Added to the repository' } | Select-Object -First 1)
$f = Invoke-Restic @() @('forget', '--host', 'awc', '--tag', 'awc', '--keep-daily', '7', '--keep-weekly', '4', '--keep-monthly', '6', '--prune')
$size = '{0:N0} MB' -f ((Get-ChildItem -LiteralPath $destination -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1MB)
$msg = "Backup done in {0:N0} s to {1}. {2} The backup disk holds {3} in all.{4}" -f ((Get-Date) - $started).TotalSeconds, $destination,
    $(if ($added) { $added.Trim() + '.' } else { '' }), $size, $(if ($notes) { ' Note: ' + ($notes -join '; ') + '.' } else { '' })
if ($r.code -eq 3) { $msg += ' Some files could not be read (see runtime\backup.log).'; $r.out | Where-Object { $_ -match 'error' } | Select-Object -First 5 | ForEach-Object { Write-Log "  $_" } }
if ($f.code -ne 0) { $msg += ' Tidying old snapshots failed; it will be tried again next time.' }
Write-Log $msg
Save-Status $true $msg
exit 0
