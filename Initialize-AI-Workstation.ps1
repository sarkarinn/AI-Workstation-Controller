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
    $command = Get-Command ollama.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $ollamaExe = if ($command) { $command.Source } else { Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe' }
    if (-not (Test-Path -LiteralPath $ollamaExe -PathType Leaf)) {
        $choice = Show-LaunchMessage 'Ollama was not found. Select Yes to browse for ollama.exe, No to open the installation guide, or Cancel to exit.' 'YesNoCancel'
        if ($choice -eq 'No') { Start-Process 'https://docs.ollama.com/windows'; return }
        if ($choice -ne 'Yes') { return }
        $picker = New-Object Windows.Forms.OpenFileDialog
        try {
            $picker.Title = 'Locate ollama.exe'
            $picker.Filter = 'Ollama executable (ollama.exe)|ollama.exe'
            if ($picker.ShowDialog() -ne 'OK') { return }
            if ($picker.SafeFileName -ine 'ollama.exe') { throw 'Select ollama.exe.' }
            $ollamaExe = $picker.FileName
        } finally { $picker.Dispose() }
    }

    $models = $env:OLLAMA_MODELS
    if (-not $models) { $models = Join-Path $env:USERPROFILE '.ollama\models' }
    $models = [Environment]::ExpandEnvironmentVariables($models)
    $docker = Get-Command docker.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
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
    if ('open-webui' -cnotin $inventory) {
        if ((Show-LaunchMessage 'The open-webui container was not found. Create it with host port 3000, then launch the controller again. Open the Open WebUI guide?' 'YesNo') -eq 'Yes') {
            Start-Process 'https://docs.openwebui.com/getting-started/quick-start/'
        }
        return
    }
    if ('searxng' -cnotin $inventory) {
        if ((Show-LaunchMessage 'The searxng container was not found. Create it with host port 8080, then launch the controller again. Open the SearXNG guide?' 'YesNo') -eq 'Yes') {
            Start-Process 'https://docs.searxng.org/admin/installation-docker.html'
        }
        return
    }

    # HostConfig describes published ports even when a container is stopped.
    $ports = @{}
    foreach ($name in 'open-webui', 'searxng') {
        $bindings = Invoke-DockerCheck inspect --format '{{json .HostConfig.PortBindings}}' $name | ConvertFrom-Json
        $hostPorts = @($bindings.'8080/tcp' | ForEach-Object { [int]$_.HostPort } |
            Where-Object { $_ -ge 1 -and $_ -le 65535 } | Sort-Object -Unique)
        if ($hostPorts.Count -ne 1) {
            throw "Container $name needs one fixed host port published for 8080/tcp."
        }
        $ports[$name] = $hostPorts[0]
    }

    [IO.Directory]::CreateDirectory($models) | Out-Null
    $settings = [ordered]@{
        ollama = [ordered]@{ executable = $ollamaExe; models = $models; host = '127.0.0.1'; port = 11434 }
        docker = [ordered]@{ webui_container = 'open-webui'; searxng_container = 'searxng' }
        interface = [ordered]@{ webui_port = $ports['open-webui']; searxng_port = $ports['searxng'] }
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
