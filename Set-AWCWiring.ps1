# AWC wiring board - Windows PowerShell 5.1
# Plugs modules into each other and tells the model how to use them. wiring.json holds
# each plug: connected or not, a plain one-line summary, the instructions pushed into
# the model's prompt, and starter prompts for a new Open WebUI chat.
#
#   .\Set-AWCWiring.ps1 -Action Status                 what each plug is doing now
#   .\Set-AWCWiring.ps1 -Action Connect -Plug webui-vm  plug in (and push the instructions)
#   .\Set-AWCWiring.ps1 -Action Disconnect -Plug webui-vm   unplug: reverses it cleanly
#   .\Set-AWCWiring.ps1 -Action Repair                 push everything again
#   .\Set-AWCWiring.ps1 -Action Test -Plug webui-memory     test one wire live, from inside the app
#                      (also webui-model, openhands-model, mem0-model: built in, test only)
#   .\Set-AWCWiring.ps1 -Action SetInstructions -Plug webui-vm -Text '...'
#   .\Set-AWCWiring.ps1 -Action SetInstructions -Plug webui-vm -TextFile notes.txt
#   .\Set-AWCWiring.ps1 -Action SetInternetForTasks -Enabled false
# Plugs: webui-vm, webui-memory, webui-search, webui-voice, webui-docs, webui-image, webui-windows, openhands-vm, openhands-memory, openhands-windows.
# Add -Json for machine-readable output (the control panel uses it).
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Status', 'Apply', 'Repair', 'Connect', 'Disconnect', 'Test', 'SetInstructions', 'SetBasePrompt', 'SetInternetForTasks')]
    [string]$Action,
    # A plug from wiring.json, or a built-in wire from a module file (modules\*.json), such as
    # webui-model: built-in wires can be tested, not unplugged.
    [ValidatePattern('^[a-z0-9-]*$')]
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
    foreach ($id in 'webui-vm', 'webui-memory', 'webui-search', 'webui-windows') {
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
    foreach ($id in 'webui-vm', 'webui-memory', 'webui-search', 'webui-windows') {
        if ($plugs.$id.connected) {
            $starters += @($plugs.$id.starters)
            $summaries += $plugs.$id.summary
        }
    }
    $results = [ordered]@{}
    $webPayload = [ordered]@{
        model = $w.model; system = (Get-ModelPrompt $w)
        description = $(if ($summaries) { $summaries -join ' ' } else { 'No AWC modules are plugged in.' })
        plugs = [ordered]@{ vm = [bool]$plugs.'webui-vm'.connected; memory = [bool]$plugs.'webui-memory'.connected; search = [bool]$plugs.'webui-search'.connected; voice = [bool]$plugs.'webui-voice'.connected; windows = [bool]$plugs.'webui-windows'.connected; docs = [bool]$plugs.'webui-docs'.connected; image = [bool]$plugs.'webui-image'.connected }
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
    foreach ($id in 'openhands-vm', 'openhands-memory', 'openhands-windows') { if ($plugs.$id.connected -and $plugs.$id.instructions) { $ohParts += $plugs.$id.instructions } }
    $ohPayload = [ordered]@{
        servers = [ordered]@{
            'awc-vm' = $(if ($plugs.'openhands-vm'.connected) { Get-McpUrl 'vm' } else { $null })
            'awc-memory' = $(if ($plugs.'openhands-memory'.connected) { Get-McpUrl 'memory' } else { $null })
            'awc-windows' = $(if ($plugs.'openhands-windows'.connected) { Get-McpUrl 'windows' } else { $null })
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
    $ohCheck = Start-OpenHandsCheck @{ servers = [ordered]@{ 'awc-vm' = (Get-McpUrl 'vm'); 'awc-memory' = (Get-McpUrl 'memory'); 'awc-windows' = (Get-McpUrl 'windows') } }
    $tools = Get-ToolHealth
    $web = Invoke-OpenWebUI 'status' @{ model = $w.model }
    $oh = Receive-OpenHandsCheck $ohCheck
    $ohRunning = Test-Container 'awc-coding-openhands'
    $list = @()
    foreach ($id in 'webui-vm', 'webui-memory', 'webui-search', 'webui-voice', 'webui-docs', 'webui-image', 'webui-windows', 'openhands-vm', 'openhands-memory', 'openhands-windows') {
        $p = $w.plugs.$id
        if (-not $p) { continue }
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
                        if ($tools -and -not $tools.memory) { $problems += 'Mem0 is not answering. Start it with: docker compose -f stack\memory\compose.yaml up -d' }
                    }
                }
            }
            'webui-windows' {
                if (-not $web) { $problems += 'Open WebUI is not running.' }
                else {
                    $present = $web.windows.connection -or $web.windows.on_model
                    if ($wanted) {
                        if (-not $web.windows.connection) { $problems += 'Open WebUI has no connection to the AWC Windows tools.' }
                        if (-not $web.windows.on_model) { $problems += "The Windows tools are not switched on for $($w.model)." }
                    }
                }
            }
            'webui-image' {
                if (-not $web) { $problems += 'Open WebUI is not running.' }
                else {
                    $present = [bool]$web.image.awc
                    if ($wanted) {
                        if (-not $web.image.awc) { $problems += 'Open WebUI''s Image button is not set to use the Image maker.' }
                        if (-not $web.image.reachable) { $problems += 'The tool server''s image door is not answering. Start AWC, or press Repair.' }
                    }
                }
            }
            'webui-docs' {
                if (-not $web) { $problems += 'Open WebUI is not running.' }
                else {
                    $present = [bool]$web.docs.awc
                    if ($wanted) {
                        if (-not $web.docs.awc) { $problems += 'Open WebUI is not set to read documents with Docling.' }
                        if (-not $web.docs.reachable) { $problems += 'Docling is not answering. Start AWC, or install Documents on the Modules tab.' }
                    }
                }
            }
            'webui-voice' {
                if (-not $web) { $problems += 'Open WebUI is not running.' }
                else {
                    $present = [bool]$web.voice.awc
                    if ($wanted) {
                        if (-not $web.voice.awc) { $problems += 'Open WebUI is not set to read answers aloud with Kokoro.' }
                        if (-not $web.voice.reachable) { $problems += 'Kokoro is not answering. Start AWC, or install Voice on the Modules tab.' }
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
                $group = $id -replace '^openhands-', ''
                $name = "awc-$group"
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
        # Web search and voice go straight from Open WebUI, so they do not need the tool server.
        if ($wanted -and -not $tools -and $id -notin 'webui-search', 'webui-voice', 'webui-docs') {
            $problems += 'The AWC tool server is not answering. If it was just restarted, wait a moment and press Check again; otherwise press Repair.'
        }
        if (-not $wanted -and $present) { $problems += 'It is unplugged here but still connected.' }
        $state = if ($problems) { 'Repair' } elseif ($wanted) { 'Connected' } else { 'Disconnected' }
        $list += [ordered]@{ id = $id; title = $p.title; from = $p.from; to = $p.to; connected = $wanted; state = $state
            summary = $p.summary; problems = $problems; notes = $notes }
    }
    return [ordered]@{ checkedAt = (Get-Date).ToString('o'); allow_internet_for_tasks = [bool]$w.allow_internet_for_tasks; plugs = $list }
}

# ---------- live wire test: run from inside the app's own container ----------
function Invoke-WireTest([string]$Id) {
    $w = Read-Wiring
    $key = Get-Secret 'tools-key'
    $bearer = @{ Authorization = "Bearer $key" }
    $tools = 'http://awc-tool-server:8000'
    $health = Get-ToolHealth
    $npOn = $health -and $health.'non-persistent'
    $vmNote = if ($health) { "Persistent VM $(if ($health.persistent) { 'on' } else { 'off' }), Non-Persistent VM $(if ($npOn) { 'on' } else { 'off' })." } else { '' }
    $mcp = { param($group, $method, $params) @{ jsonrpc = '2.0'; id = 1; method = $method; params = $params } }
    $container = 'awc-chat-openwebui'
    $checks = @()
    switch ($Id) {
        'webui-vm' {
            $checks += @{ name = 'Open WebUI can see the VM tools'; url = "$tools/vm/openapi.json"; read = 'openapi' }
            if ($npOn) { $checks += @{ name = 'A command runs in the Non-Persistent VM'; url = "$tools/vm/run"; headers = $bearer; body = @{ vm = 'non-persistent'; command = 'echo AWC wire test ok' }; read = 'run' } }
        }
        'webui-memory' {
            $checks += @{ name = 'Open WebUI can see the memory tools'; url = "$tools/memory/openapi.json"; read = 'openapi' }
            $checks += @{ name = 'Memory answers a search'; url = "$tools/memory/recall"; headers = $bearer; body = @{ query = 'AWC wire test' }; read = 'facts' }
        }
        'webui-windows' { $checks += @{ name = 'Open WebUI can see the Windows tools'; url = "$tools/windows/openapi.json"; read = 'openapi' } }
        'openhands-windows' {
            $container = 'awc-coding-openhands'
            $checks += @{ name = 'OpenHands can see the Windows tools (MCP)'; url = (Get-McpUrl 'windows'); body = (& $mcp 'windows' 'tools/list' @{}); read = 'mcp_list' }
        }
        'webui-image' { $checks += @{ name = 'The Image maker answers through the tool server'; url = "$tools/image/v1/models"; headers = $bearer } }
        'webui-docs' { $checks += @{ name = 'Docling answers'; url = 'http://awc-docs-docling:5001/health' } }
        'webui-voice' {
            $checks += @{ name = 'Kokoro lists its voices'; url = 'http://awc-voice-kokoro:8880/v1/audio/voices' }
            $checks += @{ name = 'Kokoro reads a sentence aloud'; url = 'http://awc-voice-kokoro:8880/v1/audio/speech'; body = @{ model = 'kokoro'; input = 'AWC wire test.'; voice = 'af_heart' }; read = 'ok'; timeout = 60 }
        }
        'webui-search' { $checks += @{ name = 'SearXNG returns results'; url = 'http://awc-websearch-searxng:8080/search?q=weather&format=json'; read = 'results' } }
        'webui-model' { $checks += @{ name = "The model engine offers $($w.model)"; url = 'http://host.docker.internal:11435/v1/models'; read = "model:$($w.model)" } }
        'openhands-vm' {
            $container = 'awc-coding-openhands'
            $url = Get-McpUrl 'vm'
            $checks += @{ name = 'OpenHands can see the VM tools (MCP)'; url = $url; body = (& $mcp 'vm' 'tools/list' @{}); read = 'mcp_list' }
            if ($npOn) { $checks += @{ name = 'A command runs in the Non-Persistent VM'; url = $url; body = (& $mcp 'vm' 'tools/call' @{ name = 'run_in_vm'; arguments = @{ vm = 'non-persistent'; command = 'echo AWC wire test ok' } }); read = 'mcp_call' } }
        }
        'openhands-memory' {
            $container = 'awc-coding-openhands'
            $url = Get-McpUrl 'memory'
            $checks += @{ name = 'OpenHands can see the memory tools (MCP)'; url = $url; body = (& $mcp 'memory' 'tools/list' @{}); read = 'mcp_list' }
            $checks += @{ name = 'Memory answers a search'; url = $url; body = (& $mcp 'memory' 'tools/call' @{ name = 'recall_facts'; arguments = @{ query = 'AWC wire test' } }); read = 'mcp_call' }
        }
        'openhands-model' { $container = 'awc-coding-openhands'; $checks += @{ name = "The model engine offers $($w.model)"; url = 'http://host.docker.internal:11435/v1/models'; read = "model:$($w.model)" } }
        'mem0-model' {
            $container = 'awc-memory-mem0'
            $checks += @{ name = 'The model engine makes a memory-search embedding (all-minilm)'; url = 'http://host.docker.internal:11435/v1/embeddings'; body = @{ model = 'all-minilm:22m'; input = 'AWC wire test' }; read = 'embed' }
        }
        default {
            # A built-in wire that a module file describes, with its own test: a web address the
            # app's container must reach (modules\README.md, "test").
            $spec = $null
            foreach ($file in Get-ChildItem -LiteralPath (Join-Path $root 'modules') -Filter '*.json' -ErrorAction SilentlyContinue) {
                try { foreach ($mw in @((Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).wires)) { if ($mw.id -eq $Id -and $mw.test) { $spec = $mw.test } } } catch { }
            }
            if (-not $spec) { throw "Unknown wire: $Id" }
            $container = [string]$spec.container
            $checks += @{ name = $(if ($spec.name) { [string]$spec.name } else { "$container reaches $($spec.url)" }); url = [string]$spec.url; read = $(if ($spec.read) { [string]$spec.read } else { 'ok' }) }
        }
    }
    $started = Get-Date
    if (-not (Test-Container $container)) {
        return [ordered]@{ ok = $false; wire = $Id; steps = @(@{ name = "$container is running"; ok = $false; detail = 'It is switched off. Start AWC from the tray, or see the Health tab.'; seconds = 0 }) }
    }
    $cp = Invoke-Native 'docker' @('cp', (Join-Path $wiringDir 'probe.py'), "${container}:/tmp/awc_probe.py")
    if (-not $cp.Ok) { throw "Could not reach $container : $($cp.Text)" }
    $r = Invoke-Native 'docker' @('exec', '-i', $container, 'python', '/tmp/awc_probe.py') (@{ checks = $checks } | ConvertTo-Json -Depth 10 -Compress)
    $result = Read-JsonLine $r.Text
    if (-not $result) { throw "The test did not run in $container." }
    $out = [ordered]@{ ok = [bool]$result.ok; wire = $Id; steps = @($result.steps); note = $(if ($Id -like '*-vm') { $vmNote } else { '' }); seconds = [math]::Round(((Get-Date) - $started).TotalSeconds, 1) }
    if ($Id -like '*-vm' -and -not $npOn) { $out.note = "$vmNote The command test was skipped because the Non-Persistent VM is off; tasks switch it on by themselves." }
    Add-FeedEvent $(if ($out.ok) { 'wire test passed' } else { 'wire test failed' }) $Id $(if ($out.ok) { 'done' } else { 'warning' })
    return $out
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
            if (-not (Read-Wiring).plugs.$Plug) { throw 'That wire is built in: it can be tested, not unplugged.' }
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
        'Test' {
            if (-not $Plug) { throw 'Name a wire with -Plug.' }
            $t = Invoke-WireTest $Plug
            $lines = foreach ($s in $t.steps) { "{0}  {1}: {2} ({3} s)" -f $(if ($s.ok) { 'OK  ' } else { 'FAIL' }), $s.name, $s.detail, $s.seconds }
            Write-Result $t ((@($lines) + @($t.note)) -join "`n")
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
