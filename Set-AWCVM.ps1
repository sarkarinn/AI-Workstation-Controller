# AWC VM controls - Windows PowerShell 5.1
# Power, internet on/off, reset to a clean state, or copy a VM workspace to Windows.
# -VM Persistent (keeps its files, awc-vm-persistent) or Non-Persistent (memory only, wiped, awc-vm-nonpersistent).
# The VMs are locked-down Docker containers (Windows 10 Home has no Hyper-V). They are off
# until switched on, so they use nothing when not needed.
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('On','Off','InternetOn','InternetOff','Reset','CopyFiles','Status')]
    [string]$Action,
    [ValidateSet('Persistent','Non-Persistent')]
    [string]$VM = 'Persistent',
    [string]$Destination
)
$ErrorActionPreference = 'Stop'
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
function Test-Internet {
    $networks = Invoke-DockerChecked inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' $container
    return ([string]$networks -split '\s+') -contains 'bridge'
}

try {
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
        'Status' {
            $running = Invoke-DockerChecked inspect -f '{{.State.Running}}' $container
            $internet = if (Test-Internet) { 'on' } else { 'off' }
            Write-Output "running=$running internet=$internet"
        }
    }
    exit 0
} catch {
    Write-Log "ERROR ($Action): $($_.Exception.Message)"
    Write-Error $_.Exception.Message
    exit 1
}
