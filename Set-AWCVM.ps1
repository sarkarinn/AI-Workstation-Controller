# AWC VM controls - Windows PowerShell 5.1
# Power, internet on/off, reset to a clean state, or copy a VM workspace to Windows.
# -VM Persistent (keeps its files, awc-vm-persistent) or Non-Persistent (memory only, wiped, awc-vm-nonpersistent).
# The VMs are locked-down Docker containers (Windows 10 Home has no Hyper-V). They are off
# until switched on, so they use nothing when not needed.
# -Action SetOutputs -Destination <folder> changes the AWC Outputs folder (the one Windows
# folder the VMs can see) and recreates both VMs so they use it; it prints one JSON line.
# -Action Rebuild builds the VM image again from stack\vm (after a change to the toolbox list,
# stack\vm\toolbox.txt) and recreates both VMs from it. Progress goes to runtime\vm-build.log;
# it prints one JSON line.
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('On','Off','InternetOn','InternetOff','Reset','CopyFiles','Status','SetOutputs','Rebuild')]
    [string]$Action,
    [ValidateSet('Persistent','Non-Persistent')]
    [string]$VM = 'Persistent',
    [string]$Destination
)
$ErrorActionPreference = 'Stop'
# The AWC Outputs folder is chosen in the control panel and kept in the user's AWC_OUTPUTS
# environment variable; read it fresh so Docker always gets the same folder.
$userOutputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User'); if ($userOutputs) { $env:AWC_OUTPUTS = $userOutputs }
$container = if ($VM -eq 'Non-Persistent') { 'awc-vm-nonpersistent' } else { 'awc-vm-persistent' }
$service = $container
$composeFile = Join-Path $PSScriptRoot 'stack\compose.yaml'
$runtimeDir = Join-Path $PSScriptRoot 'runtime'
[System.IO.Directory]::CreateDirectory($runtimeDir) | Out-Null
$logPath = Join-Path $runtimeDir 'Workstation.log'
function Write-Log([string]$Message) {
    Add-Content -LiteralPath $logPath -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $VM VM: $Message"
}
function Invoke-DockerChecked {
    # Docker reports progress on stderr; only the exit code signals failure.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & docker @args 2>&1 } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "docker $($args -join ' ') failed: $($output -join ' ')" }
    return $output
}
function Reset-BothVMs {
    # A container is fixed when it is created, so both VMs are created again. A VM that was on is
    # switched back on with internet off. The Persistent VM keeps its files: they live in the
    # awc-vm-home volume. The Non-Persistent VM starts empty, as always.
    foreach ($name in 'awc-vm-persistent', 'awc-vm-nonpersistent') {
        $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $wasRunning = (& docker inspect -f '{{.State.Running}}' $name 2>$null) -eq 'true' } finally { $ErrorActionPreference = $previous }
        Invoke-DockerChecked compose -f $composeFile --profile vm rm -s -f $name | Out-Null
        if ($wasRunning) {
            Invoke-DockerChecked compose -f $composeFile --profile vm up -d --no-deps $name | Out-Null
            $script:container = $name
            if (Test-Internet) { Invoke-DockerChecked network disconnect bridge $name | Out-Null }
        } else { Invoke-DockerChecked compose -f $composeFile --profile vm create --no-recreate $name | Out-Null }
    }
}
function Test-Internet {
    $networks = Invoke-DockerChecked inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' $container
    return ([string]$networks -split '\s+') -contains 'bridge'
}

try {
    # Switching a VM on or off by hand means the user owns it now: the monitor will not switch
    # off a VM it no longer started itself. (The monitor writes this file again after its own On.)
    if ($VM -eq 'Non-Persistent' -and $Action -in @('On', 'Off')) {
        Remove-Item -LiteralPath (Join-Path $runtimeDir 'signals\vm-non-persistent-started-for-task.json') -ErrorAction SilentlyContinue
    }
    switch ($Action) {
        'On' {
            # The shared folder for finished files must exist before the VM starts.
            $outputs = if ($env:AWC_OUTPUTS) { $env:AWC_OUTPUTS } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs' }
            [System.IO.Directory]::CreateDirectory($outputs) | Out-Null
            Invoke-DockerChecked compose -f $composeFile --profile vm up -d --no-deps $service | Out-Null
            # Always start with internet off, even if it was on when switched off.
            if (Test-Internet) { Invoke-DockerChecked network disconnect bridge $container | Out-Null }
            Write-Log 'switched on (internet off).'
            Write-Output 'running=true'
        }
        'Off' {
            Invoke-DockerChecked compose -f $composeFile --profile vm stop $service | Out-Null
            Write-Log 'switched off.'
            Write-Output 'running=false'
        }
        'InternetOn' {
            if (-not (Test-Internet)) { Invoke-DockerChecked network connect bridge $container | Out-Null }
            if (-not (Test-Internet)) { throw 'Internet did not switch on.' }
            Write-Log 'internet switched on.'
            Write-Output 'internet=on'
        }
        'InternetOff' {
            if (Test-Internet) { Invoke-DockerChecked network disconnect bridge $container | Out-Null }
            if (Test-Internet) { throw 'Internet did not switch off.' }
            Write-Log 'internet switched off.'
            Write-Output 'internet=off'
        }
        'Reset' {
            if ($VM -eq 'Non-Persistent') {
                # Its storage lives in memory, so a restart erases it.
                if (Test-Internet) { Invoke-DockerChecked network disconnect bridge $container | Out-Null }
                Invoke-DockerChecked restart $container | Out-Null
            } else {
                # Remove the container and its home volume, then create both again empty.
                Invoke-DockerChecked compose -f $composeFile --profile vm rm -s -f awc-vm-persistent | Out-Null
                Invoke-DockerChecked volume rm awc-vm-home | Out-Null
                Invoke-DockerChecked compose -f $composeFile --profile vm up -d --no-deps awc-vm-persistent | Out-Null
            }
            Write-Log 'reset to a clean state (internet off).'
            Write-Output 'reset=done'
        }
        'CopyFiles' {
            if (-not $Destination) {
                $Destination = Join-Path ([Environment]::GetFolderPath('MyDocuments')) ("AWC VM Files\$VM " + (Get-Date -Format 'yyyy-MM-dd HHmmss'))
            }
            [System.IO.Directory]::CreateDirectory($Destination) | Out-Null
            Invoke-DockerChecked cp "${container}:/home/agent/workspace/." $Destination | Out-Null
            Write-Log "workspace copied to $Destination."
            Start-Process explorer.exe -ArgumentList ('"' + $Destination + '"')
        }
        'SetOutputs' {
            if (-not $Destination) { throw 'Name the new folder with -Destination.' }
            $full = [System.IO.Path]::GetFullPath($Destination)
            [System.IO.Directory]::CreateDirectory($full) | Out-Null
            $probe = Join-Path $full ('.awc-write-test-' + [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($probe, 'ok'); Remove-Item -LiteralPath $probe -Force
            [Environment]::SetEnvironmentVariable('AWC_OUTPUTS', $full, 'User')
            $env:AWC_OUTPUTS = $full
            Reset-BothVMs
            Write-Log "AWC Outputs folder set to $full."
            Write-Output (@{ ok = $true; outputs = $full } | ConvertTo-Json -Compress)
        }
        'Rebuild' {
            $started = Get-Date
            $buildLog = Join-Path $runtimeDir 'vm-build.log'
            $env:AWC_LISTS_DATE = Get-Date -Format 'yyyy-MM-dd'
            Write-Log 'rebuilding the VM image from the toolbox list.'
            $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            # Written line by line and readable while it is written, so the control panel can show progress.
            $writer = New-Object System.IO.StreamWriter((New-Object System.IO.FileStream($buildLog, 'Create', 'Write', 'ReadWrite')), (New-Object System.Text.UTF8Encoding($false)))
            $writer.AutoFlush = $true
            try { & docker compose -f $composeFile --profile vm build --progress plain awc-vm-persistent *>&1 | ForEach-Object { $writer.WriteLine("$_") } }
            finally { $writer.Dispose(); $ErrorActionPreference = $previous }
            if ($LASTEXITCODE -ne 0) {
                $tail = (Get-Content -LiteralPath $buildLog -Tail 6) -join ' '
                throw "The VM image did not build. The end of runtime\vm-build.log says: $tail"
            }
            Reset-BothVMs
            $size = (Invoke-DockerChecked image inspect -f '{{.Size}}' awc-vm:1.0 | Select-Object -Last 1)
            $gb = [Math]::Round([double]$size / 1GB, 1)
            Write-Log "rebuilt the VM image ($gb GB) in $([int]((Get-Date) - $started).TotalMinutes) min."
            Write-Output (@{ ok = $true; size_gb = $gb; minutes = [int]((Get-Date) - $started).TotalMinutes } | ConvertTo-Json -Compress)
        }
        'Status' {
            $running = Invoke-DockerChecked inspect -f '{{.State.Running}}' $container
            $internet = if (Test-Internet) { 'on' } else { 'off' }
            Write-Output "running=$running internet=$internet"
        }
    }
    exit 0
} catch {
    Write-Log "ERROR ($Action): $($_.Exception.Message)"
    if ($Action -in @('SetOutputs', 'Rebuild')) { Write-Output (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress); exit 1 }
    Write-Error $_.Exception.Message
    exit 1
}
