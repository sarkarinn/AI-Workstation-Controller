$ErrorActionPreference = 'Stop'
$configPath = Join-Path $PSScriptRoot 'config.json'
$trayPath = Join-Path $PSScriptRoot 'AI-Workstation-Tray.ps1'
if (Test-Path -LiteralPath $configPath -PathType Leaf) {
    & $trayPath
    return
}

Add-Type -AssemblyName System.Windows.Forms
function Show-LaunchMessage([string]$Text, [string]$Buttons = 'OK', [string]$Icon = 'Information') {
    [Windows.Forms.MessageBox]::Show($Text, 'AI Workstation Controller', $Buttons, $Icon)
}

function Invoke-DockerCheck {
    $output = & $docker.Source @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw ('Docker check failed: ' + ($output -join [Environment]::NewLine)) }
    $output
}

try {
    # The model engine (llama.cpp behind llama-swap) is installed by Setup-AWC.cmd into stack\llama.
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'stack\llama\bin\llama-swap.exe') -PathType Leaf)) {
        Show-LaunchMessage 'The model engine (llama.cpp) is not installed yet. Double-click Setup-AWC.cmd, then launch the controller again.' 'OK' | Out-Null
        return
    }    $docker = Get-Command docker.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $docker) {
        if ((Show-LaunchMessage 'Docker Desktop is required. Open the Windows installation guide?' 'YesNo') -eq 'Yes') {
            Start-Process 'https://docs.docker.com/desktop/setup/install/windows-install/'
        }
        return
    }
    if ((Invoke-DockerCheck info --format '{{.OSType}}') -ne 'linux') {
        throw 'Switch Docker Desktop to Linux containers and launch the controller again.'
    }

    $inventory = @(Invoke-DockerCheck ps -a --format '{{.Names}}')
    foreach ($needed in 'awc-chat-openwebui', 'awc-websearch-searxng') {
        if ($needed -cnotin $inventory) {
            Show-LaunchMessage "The $needed container was not found. Run Setup-AWC.ps1 (right-click, Run with PowerShell), then launch the controller again." 'OK' | Out-Null
            return
        }
    }

    # HostConfig describes published ports even when a container is stopped.
    $ports = @{}
    foreach ($name in 'awc-chat-openwebui', 'awc-websearch-searxng') {
        $bindings = Invoke-DockerCheck inspect --format '{{json .HostConfig.PortBindings}}' $name | ConvertFrom-Json
        $hostPorts = @($bindings.'8080/tcp' | ForEach-Object { [int]$_.HostPort } |
            Where-Object { $_ -ge 1 -and $_ -le 65535 } | Sort-Object -Unique)
        if ($hostPorts.Count -ne 1) {
            throw "Container $name needs one fixed host port published for 8080/tcp."
        }
        $ports[$name] = $hostPorts[0]
    }

    $settings = [ordered]@{
        engine = 'llamacpp'
        docker = [ordered]@{ webui_container = 'awc-chat-openwebui'; searxng_container = 'awc-websearch-searxng' }
        interface = [ordered]@{ webui_port = $ports['awc-chat-openwebui']; searxng_port = $ports['awc-websearch-searxng'] }
        monitor = [ordered]@{ interval_seconds = 5 }
    }
    $temp = Join-Path $PSScriptRoot ('config.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temp, ($settings | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
        # Move publishes the complete file without overwriting an existing config.
        [IO.File]::Move($temp, $configPath)
    } finally {
        if (Test-Path -LiteralPath $temp -PathType Leaf) { Remove-Item -LiteralPath $temp }
    }
} catch {
    Show-LaunchMessage ("The controller could not start. If Docker Desktop is stopped, start it and try again." + [Environment]::NewLine + $_.Exception.Message) 'OK' 'Error' | Out-Null
    return
}
& $trayPath
