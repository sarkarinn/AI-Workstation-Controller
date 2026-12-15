# AWC modules - Windows PowerShell 5.1
# Every part of AWC (Ollama, Open WebUI, OpenHands, SearXNG, Mem0, the VMs, and any added
# later) describes itself in a file in the modules folder: what it is, how to install it, how
# to tell it is installed and running, and which wires it has to other modules. The Modules
# tab and the Wiring board of the AWC window are built from these files, so a new module
# appears by itself once its file is there. See modules\README.md for the file format.
#
#   .\Set-AWCModule.ps1 -Action List                 every module: installed? running?
#   .\Set-AWCModule.ps1 -Action Install -Id searxng  install one module
#   .\Set-AWCModule.ps1 -Action StartPrograms        start installed modules that are Windows programs
#   .\Set-AWCModule.ps1 -Action StopPrograms         stop them (Workstation-Service.ps1 calls both)
#   .\Set-AWCModule.ps1 -Action StopPrograms -Id llamacpp   only that one (the Status tab's model engine button)
# Add -Json for machine-readable output (the AWC window uses it). List also saves its result
# in runtime\modules.json, which the window reads when it opens.
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('List', 'Install', 'StartPrograms', 'StopPrograms')]
    [string]$Action,
    [string]$Id,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$modulesDir = Join-Path $root 'modules'
$runtimeDir = Join-Path $root 'runtime'
[System.IO.Directory]::CreateDirectory($runtimeDir) | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)
$logPath = Join-Path $runtimeDir 'module-install.log'
$feedPath = Join-Path $runtimeDir 'host-activity.log'

function Add-FeedEvent([string]$ActionText, [string]$Detail, [string]$Level = 'info') {
    try {
        $entry = [ordered]@{ at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); source = 'AWC'; module = 'modules'
            label = 'Modules'; action = $ActionText; detail = $Detail; level = $Level }
        [System.IO.File]::AppendAllText($feedPath, ($entry | ConvertTo-Json -Compress) + "`n", $utf8)
    } catch { }
}
function Read-Modules {
    foreach ($file in Get-ChildItem -LiteralPath $modulesDir -Filter '*.json' | Sort-Object Name) {
        try {
            $m = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($m.id -and $m.name) { $m }
        } catch { Write-Warning "Skipped $($file.Name): $($_.Exception.Message)" }
    }
}
function Invoke-Quiet([string]$Exe, [string[]]$Arguments) {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $Exe @Arguments 2>$null } catch { $out = @() } finally { $ErrorActionPreference = $previous }
    return @{ Ok = ($LASTEXITCODE -eq 0); Lines = @($out | ForEach-Object { "$_" }) }
}
function Get-OllamaExe {
    $configPath = Join-Path $root 'config.json'
    if (Test-Path -LiteralPath $configPath) {
        try {
            $exe = [Environment]::ExpandEnvironmentVariables([string](Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).ollama.executable)
            if ($exe -and (Test-Path -LiteralPath $exe)) { return $exe }
        } catch { }
    }
    $found = Get-Command ollama -ErrorAction SilentlyContinue
    if ($found) { return $found.Source }
    $default = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
    if (Test-Path -LiteralPath $default) { return $default }
    return $null
}
function Test-Url([string]$Url) {
    if (-not $Url) { return $null }
    try { Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3 | Out-Null; return $true } catch {
        # Any HTTP answer, even an error page, means something is listening.
        if ($_.Exception.Response) { return $true }
        return $false
    }
}

function Get-ModuleList {
    $docker = [bool](Get-Command docker -ErrorAction SilentlyContinue)
    $containers = @{}; $images = @{}
    if ($docker) {
        $ps = Invoke-Quiet 'docker' @('ps', '-a', '--format', '{{.Names}}|{{.State}}')
        foreach ($line in $ps.Lines) { $parts = $line -split '\|'; if ($parts.Count -ge 2) { $containers[$parts[0]] = $parts[1] } }
        $im = Invoke-Quiet 'docker' @('images', '--format', '{{.Repository}}:{{.Tag}}')
        foreach ($line in $im.Lines) { $images[$line] = $true }
    }
    $list = @()
    foreach ($m in Read-Modules) {
        $installed = $false; $running = $null; $detail = ''
        if ($m.detect.container) {
            $state = $containers[[string]$m.detect.container]
            $installed = [bool]$state
            $running = $state -eq 'running'
            $detail = if ($state) { "container $($m.detect.container): $state" } else { 'not installed' }
        } elseif ($m.detect.image) {
            $installed = [bool]$images[[string]$m.detect.image]
            $detail = if ($installed) { "image $($m.detect.image) built" } else { 'not installed' }
        } elseif ($m.detect.file) {
            $installed = Test-Path -LiteralPath (Join-Path $root ([string]$m.detect.file))
            $detail = if ($installed) { [string]$m.detect.file } else { 'not installed' }
        } elseif ($m.detect.always) {
            $installed = $true; $detail = 'part of AWC'
        } elseif ($m.detect.ollama) {
            $exe = Get-OllamaExe
            $installed = [bool]$exe
            $detail = if ($exe) { $exe } else { 'not installed' }
        }
        if ($installed -and $m.health.url) { $running = Test-Url ([string]$m.health.url) }
        if (-not $docker -and ($m.detect.container -or $m.detect.image)) { $detail = 'Docker Desktop is not installed or not running' }
        $list += [ordered]@{ id = $m.id; name = $m.name; installed = $installed; running = $running; detail = $detail }
    }
    $result = [ordered]@{ checkedAt = (Get-Date).ToString('o'); docker = $docker; modules = $list }
    try { [System.IO.File]::WriteAllText((Join-Path $runtimeDir 'modules.json'), ($result | ConvertTo-Json -Depth 5), $utf8) } catch { }
    return $result
}

function Write-Log([string]$Text) {
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $Text"
    [System.IO.File]::AppendAllText($logPath, $line + "`r`n", $utf8)
    if (-not $Json) { Write-Host $Text }
}
function Invoke-Logged([string]$Exe, [string[]]$Arguments) {
    Write-Log "> $Exe $($Arguments -join ' ')"
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $Exe @Arguments 2>&1 | ForEach-Object { Write-Log "  $_" } } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "$Exe $($Arguments -join ' ') failed (exit $LASTEXITCODE). The log is in runtime\module-install.log." }
}

# Plugs a new module needs, such as webui-voice, are plugged in once it is installed.
function Connect-Plugs($M) {
    foreach ($plug in @($M.install.plug_in)) {
        if (-not $plug) { continue }
        Write-Log "Plugging in $plug."
        $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Set-AWCWiring.ps1') -Action Connect -Plug $plug -Json 2>&1 } finally { $ErrorActionPreference = $previous }
        Write-Log "  $(($out | Select-Object -Last 1))"
    }
}
# A module that is a Windows program rather than a container (such as the Image maker) has a
# "run" block: exe and args relative to the AWC folder ({root} is replaced with its full path).
# It starts hidden with AWC and its output goes to runtime\<id>.log.
function Get-ProgramPath($M) { [System.IO.Path]::GetFullPath((Join-Path $root ([string]$M.run.exe))) }
function Get-ModuleProcesses($M) {
    $exe = Get-ProgramPath $M
    @(Get-CimInstance Win32_Process -Filter ("Name='" + (Split-Path $exe -Leaf) + "'") -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and ([System.IO.Path]::GetFullPath($_.ExecutablePath) -eq $exe) })
}
function Start-ModuleProgram($M) {
    $exe = Get-ProgramPath $M
    if (-not (Test-Path -LiteralPath $exe)) { return "$($M.name) is not installed." }
    if ((Get-ModuleProcesses $M).Count) { return "$($M.name) is already running." }
    $arguments = @($M.run.args | ForEach-Object { $a = ([string]$_).Replace('{root}', $root); if ($a -match '\s') { '"' + $a + '"' } else { $a } }) -join ' '
    $log = Join-Path $runtimeDir ($M.id + '.log')
    if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 10MB) { Move-Item -LiteralPath $log -Destination ($log + '.old') -Force }
    $workDir = if ($M.run.dir) { Join-Path $root ([string]$M.run.dir) } else { Split-Path $exe }
    Start-Process -FilePath $exe -ArgumentList $arguments -WorkingDirectory $workDir -WindowStyle Hidden -RedirectStandardOutput $log -RedirectStandardError ($log + '.err') | Out-Null
    return "Started $($M.name)."
}
function Install-Module($M) {
    $how = [string]$M.install.how
    switch ($how) {
        'link' {
            Start-Process ([string]$M.install.url)
            Write-Log "Opened $($M.install.url). $($M.install.note)"
            return "Opened the download page for $($M.name). $($M.install.note)"
        }
        'compose' {
            if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'Docker Desktop is needed. Install it from https://docs.docker.com/desktop/ and start it.' }
            $file = Join-Path $root ([string]$M.install.file)
            $base = @('compose', '-f', $file)
            if ($M.install.profile) { $base += @('--profile', [string]$M.install.profile) }
            foreach ($volume in @($M.install.volumes)) { if ($volume) { Invoke-Logged 'docker' @('volume', 'create', [string]$volume) } }
            # The tool server and VMs need their private keys; Setup-AWC.ps1 makes them on a fresh PC.
            if ($file -like '*stack\compose.yaml' -and -not (Test-Path -LiteralPath (Join-Path $root 'stack\secrets\tools-key.txt'))) {
                throw 'AWC''s private keys are not made yet. Run .\Setup-AWC.ps1 once first; it installs the core modules too.'
            }
            $services = @($M.install.services | ForEach-Object { [string]$_ })
            if ($M.install.build) { $env:AWC_LISTS_DATE = Get-Date -Format 'yyyy-MM-dd'; Invoke-Logged 'docker' ($base + @('build') + $services) }
            if ($M.install.start -ne $false) { Invoke-Logged 'docker' ($base + @('--progress', 'quiet', 'up', '-d') + $services) }
            else { Invoke-Logged 'docker' ($base + @('create') + $services) }
            Connect-Plugs $M
            return "$($M.name) is installed."
        }
        'script' {
            $script = Join-Path $root ([string]$M.install.script)
            Invoke-Logged 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script)
            if ($M.run.exe -and $M.install.start -ne $false) { Write-Log (Start-ModuleProgram $M) }
            Connect-Plugs $M
            return "$($M.name) is installed."
        }
        default { throw "$($M.name) has no install recipe ('$how')." }
    }
}

try {
    switch ($Action) {
        'List' {
            $r = Get-ModuleList
            if ($Json) { $r | ConvertTo-Json -Depth 5 -Compress }
            else { foreach ($m in $r.modules) { "{0,-12} {1,-14} {2}" -f $m.name, $(if (-not $m.installed) { 'not installed' } elseif ($m.running) { 'running' } elseif ($null -eq $m.running) { 'installed' } else { 'stopped' }), $m.detail } }
        }
        'StartPrograms' {
            foreach ($m in Read-Modules) { if ($m.run.exe -and $m.install.start -ne $false -and (-not $Id -or $m.id -eq $Id)) { $text = Start-ModuleProgram $m; if (-not $Json) { $text } } }
        }
        'StopPrograms' {
            foreach ($m in Read-Modules) {
                if (-not $m.run.exe -or ($Id -and $m.id -ne $Id)) { continue }
                foreach ($p in Get-ModuleProcesses $m) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
                # Programs the module starts itself (llama-swap starts llama-server), so none is left holding the graphics card.
                foreach ($child in @($m.run.children)) {
                    if (-not $child) { continue }
                    foreach ($p in Get-ModuleProcesses ([pscustomobject]@{ run = [pscustomobject]@{ exe = [string]$child } })) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
                }
            }
        }
        'Install' {
            $m = Read-Modules | Where-Object { $_.id -eq $Id } | Select-Object -First 1
            if (-not $m) { throw "No module called '$Id' in the modules folder." }
            [System.IO.File]::WriteAllText($logPath, '', $utf8)
            Write-Log "Installing $($m.name) ($($m.size))."
            Add-FeedEvent 'installing' $m.name 'info'
            $text = Install-Module $m
            if ($m.after_install) { $text += " Next: $($m.after_install)" }
            Write-Log $text
            Add-FeedEvent 'installed' $m.name 'done'
            if ($Json) { @{ ok = $true; id = $m.id; text = $text } | ConvertTo-Json -Compress } else { Write-Output $text }
        }
    }
    exit 0
} catch {
    try { Write-Log "FAILED: $($_.Exception.Message)" } catch { }
    if ($Action -eq 'Install') { Add-FeedEvent 'install failed' "$Id : $($_.Exception.Message)" 'warning' }
    if ($Json) { @{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress } else { Write-Error $_.Exception.Message }
    exit 1
}
