# AWC wiring board - Windows PowerShell 5.1
# Plugs modules into each other and tells the model how to use them. wiring.json holds
# each plug: connected or not, a plain one-line summary, the instructions pushed into
# the model's prompt, and starter prompts for a new Open WebUI chat.
#
#   .\Set-AWCWiring.ps1 -Action Status                 what each plug is doing now
#   .\Set-AWCWiring.ps1 -Action Connect -Plug webui-vm  plug in (and push the instructions)
#   .\Set-AWCWiring.ps1 -Action Disconnect -Plug webui-vm   unplug: reverses it cleanly
#   .\Set-AWCWiring.ps1 -Action Repair                 push everything again
#   .\Set-AWCWiring.ps1 -Action SetInstructions -Plug webui-vm -Text '...'
#   .\Set-AWCWiring.ps1 -Action SetInstructions -Plug webui-vm -TextFile notes.txt
#   .\Set-AWCWiring.ps1 -Action SetInternetForTasks -Enabled false
# Plugs: webui-vm, webui-memory, webui-search, openhands-vm, openhands-memory.
# Add -Json for machine-readable output (the control panel uses it).
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Status', 'Apply', 'Repair', 'Connect', 'Disconnect', 'SetInstructions', 'SetBasePrompt', 'SetInternetForTasks')]
    [string]$Action,
    [ValidateSet('webui-vm', 'webui-memory', 'webui-search', 'openhands-vm', 'openhands-memory', '')]
    [string]$Plug = '',
    [string]$Text,
    [string]$TextFile,
    [ValidateSet('true', 'false')]
    [string]$Enabled = 'true',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$wiringPath = Join-Path $root 'wiring.json'
$secrets = Join-Path $root 'stack\secrets'
$wiringDir = Join-Path $root 'stack\wiring'
$runtimeDir = Join-Path $root 'runtime'
[System.IO.Directory]::CreateDirectory($runtimeDir) | Out-Null
$feedPath = Join-Path $runtimeDir 'host-activity.log'
$toolsPort = if ($env:AWC_TOOLS_PORT) { $env:AWC_TOOLS_PORT } else { '8765' }
$utf8 = New-Object System.Text.UTF8Encoding($false)
# Text piped to docker must be UTF-8 without a byte-order mark.
$OutputEncoding = $utf8

function Add-FeedEvent([string]$ActionText, [string]$Detail, [string]$Level = 'info') {
    try {
        $entry = [ordered]@{ at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); source = 'AWC'; module = 'wiring'
            label = 'Wiring'; action = $ActionText; detail = $Detail; level = $Level }
        [System.IO.File]::AppendAllText($feedPath, ($entry | ConvertTo-Json -Compress) + "`n", $utf8)
    } catch { }
}
function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$InputText) {
    # Native tools report progress on stderr; only the exit code means failure.
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if ($PSBoundParameters.ContainsKey('InputText')) { $out = $InputText | & $Exe @Arguments 2>&1 }
        else { $out = & $Exe @Arguments 2>&1 }
    } finally { $ErrorActionPreference = $previous }
    return @{ Ok = ($LASTEXITCODE -eq 0); Text = (($out | ForEach-Object { "$_" }) -join "`n") }
}
function Read-JsonLine([string]$Text) {
    $line = ($Text -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
    if (-not $line) { return $null }
    try { return $line | ConvertFrom-Json } catch { return $null }
}
function Read-Wiring { Get-Content -LiteralPath $wiringPath -Raw -Encoding UTF8 | ConvertFrom-Json }
function Save-Wiring($Wiring) {
    $text = $Wiring | ConvertTo-Json -Depth 8
    # Keep the file readable: PowerShell 5.1 escapes these characters needlessly.
    foreach ($code in '0027', '003c', '003e', '0026') {
        $text = $text.Replace(('\' + 'u' + $code), [string][char][Convert]::ToInt32($code, 16))
    }
    [System.IO.File]::WriteAllText($wiringPath, $text, $utf8)
}
function Get-Secret([string]$Name) { (Get-Content -LiteralPath (Join-Path $secrets "$Name.txt") -Raw).Trim() }
function Test-Container([string]$Name) {
    $r = Invoke-Native 'docker' @('inspect', '-f', '{{.State.Running}}', $Name)
    return $r.Ok -and $r.Text.Trim() -eq 'true'
}
function Get-OpenHandsVolume {
    $r = Invoke-Native 'docker' @('inspect', 'awc-coding-openhands')
    if (-not $r.Ok) { return $null }
    $mount = ($r.Text | ConvertFrom-Json)[0].Mounts | Where-Object { $_.Destination -eq '/home/openhands/.openhands' } | Select-Object -First 1
    if ($mount) { return $mount.Name } else { return $null }
}
function Get-McpUrl([string]$Group, [string]$HostName = 'host.docker.internal') {
    "http://${HostName}:$toolsPort/mcp/$(Get-Secret 'mcp-key')/$Group"
}

function Invoke-OpenWebUI([string]$Verb, $Payload) {
    if (-not (Test-Container 'awc-chat-openwebui')) { return $null }
    $cp = Invoke-Native 'docker' @('cp', (Join-Path $wiringDir 'openwebui_wiring.py'), 'awc-chat-openwebui:/tmp/awc_wiring.py')
    if (-not $cp.Ok) { return $null }
    $r = Invoke-Native 'docker' @('exec', '-i', 'awc-chat-openwebui', 'python', '/tmp/awc_wiring.py', $Verb) ($Payload | ConvertTo-Json -Depth 8 -Compress)
    return Read-JsonLine $r.Text
}
function Invoke-OpenHands([string]$Verb, $Payload) {
    $volume = Get-OpenHandsVolume
    if (-not $volume) { return $null }
    $r = Invoke-Native 'docker' @('run', '--rm', '-i', '--network', 'none', '--user', '0', '-v', "${volume}:/oh",
        '-v', "${wiringDir}:/w:ro", 'awc-vm:1.0', 'python', '/w/openhands_wiring.py', $Verb) ($Payload | ConvertTo-Json -Depth 8 -Compress)
    return Read-JsonLine $r.Text
}
# The OpenHands check starts a small container, which takes a few seconds, so Status starts it
# first and lets it run while Open WebUI is checked.
function Start-OpenHandsCheck($Payload) {
    $volume = Get-OpenHandsVolume
    if (-not $volume) { return $null }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'docker'
    $psi.Arguments = "run --rm -i --network none --user 0 -v `"${volume}:/oh`" -v `"${wiringDir}:/w:ro`" awc-vm:1.0 python /w/openhands_wiring.py status"
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Write(($Payload | ConvertTo-Json -Depth 8 -Compress)); $proc.StandardInput.Close()
    return @{ Process = $proc; Output = $proc.StandardOutput.ReadToEndAsync(); Errors = $proc.StandardError.ReadToEndAsync() }
}
function Receive-OpenHandsCheck($Started) {
    if (-not $Started) { return $null }
    if (-not $Started.Process.WaitForExit(60000)) { try { $Started.Process.Kill() } catch { }; return $null }
    return Read-JsonLine $Started.Output.Result
}
function Get-ToolHealth {
    try { return Invoke-RestMethod -Uri "http://127.0.0.1:$toolsPort/health" -TimeoutSec 8 } catch { return $null }
}
function Test-Mcp([string]$Group) {
    try {
        $body = '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
        $r = Invoke-RestMethod -Uri (Get-McpUrl $Group '127.0.0.1') -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 8
        return @($r.result.tools).Count
    } catch { return 0 }
}

function Get-ModelPrompt($Wiring) {
    $parts = @($Wiring.base_prompt)
    foreach ($id in 'webui-vm', 'webui-memory', 'webui-search') {
        $p = $Wiring.plugs.$id
        if ($p.connected -and $p.instructions) { $parts += $p.instructions }
    }
    return ($parts -join "`n`n")
}

function Invoke-Apply {
    $w = Read-Wiring
    $plugs = $w.plugs
    $starters = @()
    $summaries = @()
    foreach ($id in 'webui-vm', 'webui-memory', 'webui-search') {
        if ($plugs.$id.connected) {
            $starters += @($plugs.$id.starters)
            $summaries += $plugs.$id.summary
        }
    }
    $results = [ordered]@{}
    $webPayload = [ordered]@{
        model = $w.model; system = (Get-ModelPrompt $w)
        description = $(if ($summaries) { $summaries -join ' ' } else { 'No AWC modules are plugged in.' })
        plugs = [ordered]@{ vm = [bool]$plugs.'webui-vm'.connected; memory = [bool]$plugs.'webui-memory'.connected; search = [bool]$plugs.'webui-search'.connected }
        tools_url = 'http://awc-tool-server:8000'; tools_key = (Get-Secret 'tools-key'); starters = @($starters | Where-Object { $_ })
    }
    $web = Invoke-OpenWebUI 'apply' $webPayload
    $results.openwebui = if ($web) { $web } else { @{ ok = $false; error = 'Open WebUI is not running.' } }
    if ($web.restart) {
        Invoke-Native 'docker' @('restart', 'awc-chat-openwebui') | Out-Null
        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 3
            $h = Invoke-Native 'docker' @('inspect', '-f', '{{.State.Health.Status}}', 'awc-chat-openwebui')
        } while ($h.Text.Trim() -ne 'healthy' -and (Get-Date) -lt $deadline)
        $results.openwebui | Add-Member -NotePropertyName restarted -NotePropertyValue ($h.Text.Trim() -eq 'healthy') -Force
    }
    $ohParts = @()
    foreach ($id in 'openhands-vm', 'openhands-memory') { if ($plugs.$id.connected -and $plugs.$id.instructions) { $ohParts += $plugs.$id.instructions } }
    $ohPayload = [ordered]@{
        servers = [ordered]@{
            'awc-vm' = $(if ($plugs.'openhands-vm'.connected) { Get-McpUrl 'vm' } else { $null })
            'awc-memory' = $(if ($plugs.'openhands-memory'.connected) { Get-McpUrl 'memory' } else { $null })
        }
        suffix = ($ohParts -join "`n`n")
    }
    $oh = Invoke-OpenHands 'apply' $ohPayload
    $results.openhands = if ($oh) { $oh } else { @{ ok = $false; error = 'OpenHands is not installed.' } }
    if ($oh.ok -and $oh.changed -and (Test-Container 'awc-coding-openhands')) {
        Invoke-Native 'docker' @('restart', 'awc-coding-openhands') | Out-Null
        $results.openhands | Add-Member -NotePropertyName restarted -NotePropertyValue $true -Force
    }
    return $results
}

function Get-Status {
    $w = Read-Wiring
    $ohCheck = Start-OpenHandsCheck @{ servers = [ordered]@{ 'awc-vm' = (Get-McpUrl 'vm'); 'awc-memory' = (Get-McpUrl 'memory') } }
    $tools = Get-ToolHealth
    $web = Invoke-OpenWebUI 'status' @{ model = $w.model }
    $oh = Receive-OpenHandsCheck $ohCheck
    $ohRunning = Test-Container 'awc-coding-openhands'
    $list = @()
    foreach ($id in 'webui-vm', 'webui-memory', 'webui-search', 'openhands-vm', 'openhands-memory') {
        $p = $w.plugs.$id
        $wanted = [bool]$p.connected
        $problems = @()
        $notes = @()
        $present = $false
        switch ($id) {
            'webui-vm' {
                if (-not $web) { $problems += 'Open WebUI is not running.' }
                else {
                    $present = $web.vm.connection -or $web.vm.on_model
                    if ($wanted) {
                        if (-not $web.vm.connection) { $problems += 'Open WebUI has no connection to the AWC VM tools.' }
                        if (-not $web.vm.on_model) { $problems += "The VM tools are not switched on for $($w.model)." }
                        if ($web.vm.connection -and -not $web.vm.reachable) { $problems += 'Open WebUI cannot reach the tool server.' }
                    }
                }
                if ($wanted -and $tools -and -not $tools.persistent -and -not $tools.'non-persistent') { $notes += 'Both VMs are off. That is fine: the assistant asks for one when it needs it, and tasks start the Non-Persistent VM.' }
            }
            'webui-memory' {
                if (-not $web) { $problems += 'Open WebUI is not running.' }
                else {
                    $present = $web.memory.connection -or $web.memory.on_model
                    if ($wanted) {
                        if (-not $web.memory.connection) { $problems += 'Open WebUI has no connection to the AWC memory tools.' }
                        if (-not $web.memory.on_model) { $problems += "The memory tools are not switched on for $($w.model)." }
                        if ($tools -and -not $tools.memory) { $problems += 'Mem0 is not answering. Start it with the command in stack\memory\mem0.override.yaml.' }
                    }
                }
            }
            'webui-search' {
                if (-not $web) { $problems += 'Open WebUI is not running.' }
                else {
                    $present = [bool]$web.search.enabled
                    if ($wanted) {
                        if (-not $web.search.enabled) { $problems += 'Web search is switched off in Open WebUI.' }
                        elseif ($web.search.results -lt 1) { $problems += 'SearXNG returned no results. Check that awc-websearch-searxng is running and has internet.' }
                    }
                }
            }
            default {
                $name = if ($id -eq 'openhands-vm') { 'awc-vm' } else { 'awc-memory' }
                $group = if ($id -eq 'openhands-vm') { 'vm' } else { 'memory' }
                if (-not $oh) { $problems += 'OpenHands is not installed.' }
                else {
                    $s = $oh.$name
                    $present = [bool]$s.present
                    if ($wanted) {
                        if (-not $s.present) { $problems += 'OpenHands has no MCP connection to AWC.' }
                        elseif (-not $s.url_matches) { $problems += 'OpenHands has an old AWC address.' }
                        if ($s.present -and -not $s.on_profile) { $problems += "The active OpenHands profile does not use it." }
                        if ((Test-Mcp $group) -lt 1) { $problems += 'The tool server does not answer MCP requests.' }
                    }
                }
                if (-not $ohRunning) { $notes += 'OpenHands is switched off; it uses this plug when started.' }
            }
        }
        # Web search goes straight from Open WebUI to SearXNG, so it does not need the tool server.
        if ($wanted -and -not $tools -and $id -ne 'webui-search') {
            $problems += 'The AWC tool server is not answering. If it was just restarted, wait a moment and press Check again; otherwise press Repair.'
        }
        if (-not $wanted -and $present) { $problems += 'It is unplugged here but still connected.' }
        $state = if ($problems) { 'Repair' } elseif ($wanted) { 'Connected' } else { 'Disconnected' }
        $list += [ordered]@{ id = $id; title = $p.title; from = $p.from; to = $p.to; connected = $wanted; state = $state
            summary = $p.summary; problems = $problems; notes = $notes }
    }
    return [ordered]@{ checkedAt = (Get-Date).ToString('o'); allow_internet_for_tasks = [bool]$w.allow_internet_for_tasks; plugs = $list }
}

function Write-Result($Value, [string]$Friendly) {
    if ($Json) { $Value | ConvertTo-Json -Depth 8 -Compress } else { Write-Output $Friendly }
}

if ($TextFile) {
    $Text = [System.IO.File]::ReadAllText($TextFile, $utf8).Trim()
    if ($TextFile.StartsWith([System.IO.Path]::GetTempPath())) { Remove-Item -LiteralPath $TextFile -ErrorAction SilentlyContinue }
}
$allow = $Enabled -eq 'true'
try {
    switch ($Action) {
        'Status' {
            $s = Get-Status
            $lines = foreach ($p in $s.plugs) { "{0,-26} {1,-12} {2}" -f $p.title, $p.state, (@($p.problems) + @($p.notes) -join ' ') }
            Write-Result $s ($lines -join "`n")
        }
        { $_ -in 'Apply', 'Repair' } {
            if ($Action -eq 'Repair' -and -not (Get-ToolHealth)) {
                Invoke-Native 'docker' @('compose', '-f', (Join-Path $root 'stack\compose.yaml'), 'up', '-d', 'awc-tool-server') | Out-Null
            }
            $r = Invoke-Apply
            Add-FeedEvent $(if ($Action -eq 'Repair') { 'repaired' } else { 'applied' }) 'All plugs pushed to Open WebUI and OpenHands.' 'done'
            Write-Result $r 'Wiring pushed to Open WebUI and OpenHands.'
        }
        { $_ -in 'Connect', 'Disconnect' } {
            if (-not $Plug) { throw 'Name a plug with -Plug.' }
            $w = Read-Wiring
            $w.plugs.$Plug.connected = ($Action -eq 'Connect')
            Save-Wiring $w
            $r = Invoke-Apply
            Add-FeedEvent $(if ($Action -eq 'Connect') { 'plugged in' } else { 'unplugged' }) $w.plugs.$Plug.title 'done'
            Write-Result $r "$($w.plugs.$Plug.title): $($Action.ToLower())ed."
        }
        'SetInstructions' {
            if (-not $Plug) { throw 'Name a plug with -Plug.' }
            $w = Read-Wiring
            $w.plugs.$Plug.instructions = [string]$Text
            Save-Wiring $w
            $r = Invoke-Apply
            Add-FeedEvent 'instructions changed' $w.plugs.$Plug.title 'done'
            Write-Result $r "New instructions for $($w.plugs.$Plug.title) are in place."
        }
        'SetBasePrompt' {
            $w = Read-Wiring
            $w.base_prompt = [string]$Text
            Save-Wiring $w
            $r = Invoke-Apply
            Add-FeedEvent 'base prompt changed' '' 'done'
            Write-Result $r 'The base prompt is in place.'
        }
        'SetInternetForTasks' {
            $w = Read-Wiring
            $w.allow_internet_for_tasks = $allow
            Save-Wiring $w
            Add-FeedEvent $(if ($allow) { 'internet for tasks allowed' } else { 'internet for tasks blocked' }) '' 'info'
            Write-Result @{ ok = $true; allow_internet_for_tasks = $allow } "Internet for VM tasks: $(if ($allow) { 'allowed' } else { 'blocked' })."
        }
    }
    exit 0
} catch {
    if ($Json) { @{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress } else { Write-Error $_.Exception.Message }
    exit 1
}
