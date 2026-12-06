$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$folder = Join-Path ([IO.Path]::GetTempPath()) ('awc-smoke-' + [guid]::NewGuid())
$null = [IO.Directory]::CreateDirectory($folder)
$launcher = Join-Path $folder 'Launch-AI-Workstation.vbs'
$initializer = Join-Path $folder 'Initialize-AI-Workstation.ps1'
$config = Join-Path $folder 'config.json'
$marker = Join-Path $folder 'tray.txt'
Copy-Item -LiteralPath (Join-Path $root 'Launch-AI-Workstation.vbs') -Destination $launcher
$source = Get-Content -LiteralPath (Join-Path $root 'Initialize-AI-Workstation.ps1') -Raw
$mock = @'
function Show-LaunchMessage([string]$Text) {
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'dialog.txt'), $Text)
    'No'
}
function Get-Command($Name, $CommandType, $ErrorAction) {
    if ($Name -eq 'ollama.exe') { @{Source = Join-Path $PSScriptRoot 'ollama.exe'} }
    if ($Name -eq 'docker.exe') { @{Source = 'Invoke-FakeDocker'} }
}
function Invoke-FakeDocker {
    $global:LASTEXITCODE = 0
    switch ($args[0]) {
        'info' { 'linux' }
        'ps' {
            'awc-chat-openwebui'
            if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'both-containers')) { 'awc-websearch-searxng' }
        }
        'inspect' {
            $port = if ($args[-1] -eq 'awc-websearch-searxng') { 8181 } else { 3100 }
            '{"8080/tcp":[{"HostPort":"' + $port + '"}]}'
        }
        default { throw "Unexpected Docker command: $($args[0])" }
    }
}
$env:OLLAMA_MODELS = Join-Path $PSScriptRoot 'models'
'@
$pattern = '(?ms)^function Show-LaunchMessage\([^\r\n]*\).*?^\}'
if ([regex]::Matches($source, $pattern).Count -ne 1) { throw 'Could not find the launcher dialog to replace.' }
[IO.File]::WriteAllText($initializer, [regex]::Replace($source, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $mock }))
[IO.File]::WriteAllText((Join-Path $folder 'ollama.exe'), '')
[IO.File]::WriteAllText((Join-Path $folder 'AI-Workstation-Tray.ps1'), '[IO.File]::WriteAllText((Join-Path $PSScriptRoot "tray.txt"), "reached")')

function Invoke-TestLaunch([string]$ExpectedFile) {
    & cscript.exe //NoLogo $launcher
    if ($LASTEXITCODE -ne 0) { throw 'Windows Script Host failed.' }
    $deadline = (Get-Date).AddSeconds(15)
    while (-not (Test-Path -LiteralPath $ExpectedFile) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
    }
    if (-not (Test-Path -LiteralPath $ExpectedFile)) { throw "Launcher did not create $ExpectedFile" }
}

$dialog = Join-Path $folder 'dialog.txt'
Invoke-TestLaunch $dialog
if ((Get-Content -LiteralPath $dialog -Raw) -notmatch 'awc-websearch-searxng container was not found' -or (Test-Path $config) -or (Test-Path $marker)) {
    throw 'Missing dependency did not produce the expected message.'
}
[IO.File]::WriteAllText((Join-Path $folder 'both-containers'), '')
Invoke-TestLaunch $marker
$settings = Get-Content -LiteralPath $config -Raw | ConvertFrom-Json
if ($settings.ollama.host -ne '127.0.0.1' -or $settings.interface.webui_port -ne 3100 -or $settings.interface.searxng_port -ne 8181) {
    throw 'Detected settings are incorrect.'
}
$hash = (Get-FileHash -LiteralPath $config).Hash
Remove-Item -LiteralPath $marker
Invoke-TestLaunch $marker
if ((Get-FileHash -LiteralPath $config).Hash -ne $hash) { throw 'The next launch changed the existing configuration.' }
'Passed missing dependency, automatic configuration, and existing configuration checks.'
