# AWC health checks - Windows PowerShell 5.1
# Checks every part of AWC in the order it depends on, and says in plain words how to
# fix anything that is wrong. Nothing is changed unless you ask for a fix.
#
#   .\Test-AWCHealth.ps1                 quick checks (a few seconds)
#   .\Test-AWCHealth.ps1 -Full           also asks the model to use a tool end to end
#   .\Test-AWCHealth.ps1 -Fix <id>       run the fix for one check (ids are listed in the output)
#   .\Test-AWCHealth.ps1 -Json           machine-readable output (the control panel uses it)
param(
    [switch]$Full,
    [string]$Fix,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
# The AWC Outputs folder is chosen in the control panel and kept in the user's AWC_OUTPUTS
# environment variable; read it fresh so Docker always gets the same folder.
$userOutputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User'); if ($userOutputs) { $env:AWC_OUTPUTS = $userOutputs }
$root = $PSScriptRoot
$stack = Join-Path $root 'stack'
$secrets = Join-Path $stack 'secrets'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = $utf8
$toolsPort = if ($env:AWC_TOOLS_PORT) { $env:AWC_TOOLS_PORT } else { '8765' }
$config = $null
try { $config = Get-Content -LiteralPath (Join-Path $root 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
$wiring = $null
try { $wiring = Get-Content -LiteralPath (Join-Path $root 'wiring.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
$model = if ($wiring.model) { $wiring.model } else { 'qwen3.5:9b' }
$webuiPort = if ($config.interface.webui_port) { [int]$config.interface.webui_port } else { 3000 }
$memoryCommand = 'docker compose -f stack\memory\compose.yaml up -d'

function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $Exe @Arguments 2>&1 } catch { $out = $_.Exception.Message } finally { $ErrorActionPreference = $previous }
    return @{ Ok = ($LASTEXITCODE -eq 0); Text = (($out | ForEach-Object { "$_" }) -join "`n") }
}
function Get-Json([string]$Url, [int]$Timeout = 5) {
    try { return Invoke-RestMethod -Uri $Url -TimeoutSec $Timeout -UseBasicParsing } catch { return $null }
}
$script:results = New-Object System.Collections.ArrayList
function Add-Check([string]$Id, [string]$Area, [string]$Name, [string]$Status, [string]$Detail, [string]$Fix = '', [string]$FixId = '') {
    # Status: ok, info, warn, fail, skip
    [void]$script:results.Add([ordered]@{ id = $Id; area = $Area; name = $Name; status = $Status; detail = $Detail; fix = $Fix; fixId = $FixId })
}
function Get-ContainerState([string]$Name) {
    $r = Invoke-Native 'docker' @('inspect', $Name)
    if (-not $r.Ok) { return $null }
    $i = ($r.Text | ConvertFrom-Json)[0]
    return @{ Running = [bool]$i.State.Running; Health = [string]$i.State.Health.Status; Status = [string]$i.State.Status
        Internet = [bool]($i.NetworkSettings.Networks.PSObject.Properties.Name -contains 'bridge') }
}

# ---------- fixes ----------
$fixes = @{
    'start-docker' = { $exe = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'; if (Test-Path $exe) { Start-Process $exe; 'Docker Desktop is starting. Wait for "Engine running", then check again.' } else { 'Docker Desktop is not installed: https://docs.docker.com/desktop/' } }
    'start-awc' = { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Workstation-Service.ps1') -Action Start | Out-Null; 'AWC was started (model engine, Open WebUI, SearXNG, tool server).' }
    'start-tools' = { (Invoke-Native 'docker' @('compose', '-f', (Join-Path $stack 'compose.yaml'), 'up', '-d', 'awc-tool-server')).Text }
    'start-memory' = { Push-Location $root; try { (Invoke-Native 'cmd.exe' @('/c', $memoryCommand)).Text } finally { Pop-Location } }
    'repair-wiring' = { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Set-AWCWiring.ps1') -Action Repair }
    'build-vm' = { (Invoke-Native 'docker' @('compose', '-f', (Join-Path $stack 'compose.yaml'), '--profile', 'vm', 'build', 'awc-vm-persistent')).Text }
    'fix-search' = {
        $add = "`n# Added by AWC: more engines, because DuckDuckGo often answers with a CAPTCHA.`nengines:`n  - name: brave`n    disabled: false`n  - name: bing`n    disabled: false`n  - name: startpage`n    disabled: false`n  - name: wikipedia`n    disabled: false`n"
        $has = Invoke-Native 'docker' @('exec', 'awc-websearch-searxng', 'grep', '-c', 'Added by AWC', '/etc/searxng/settings.yml')
        if ($has.Text.Trim() -eq '0' -or -not $has.Ok) {
            $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            $add | & docker exec -i awc-websearch-searxng sh -c 'cp /etc/searxng/settings.yml /etc/searxng/settings.before-awc-engines.yml; cat >> /etc/searxng/settings.yml' 2>&1 | Out-Null
            $ErrorActionPreference = $previous
        }
        Invoke-Native 'docker' @('restart', 'awc-websearch-searxng') | Out-Null
        'SearXNG now also uses Brave, Bing, Startpage and Wikipedia, and was restarted.'
    }
    'start-tray' = { Start-Process 'wscript.exe' -ArgumentList ('"' + (Join-Path $root 'Launch-AI-Workstation.vbs') + '"'); 'The AWC tray is starting.' }
}
if ($Fix) {
    if (-not $fixes.ContainsKey($Fix)) { Write-Error "There is no automatic fix called '$Fix'."; exit 1 }
    $out = & $fixes[$Fix]
    if ($Json) { @{ ok = $true; fix = $Fix; output = ($out | Out-String).Trim() } | ConvertTo-Json -Compress } else { $out }
    exit 0
}

# ---------- 1. The base: Docker and the model engine ----------
$docker = Invoke-Native 'docker' @('info', '--format', '{{.ServerVersion}}')
$dockerOk = $docker.Ok
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Add-Check 'docker' 'Base' 'Docker Desktop' 'fail' 'Docker Desktop is not installed.' 'Install Docker Desktop from https://docs.docker.com/desktop/, then run Setup-AWC.ps1.'
} elseif (-not $dockerOk) {
    Add-Check 'docker' 'Base' 'Docker Desktop' 'fail' 'Docker Desktop is not running, so Open WebUI, search, tools, memory and the VMs are all down.' 'Start Docker Desktop and wait for "Engine running".' 'start-docker'
} else {
    Add-Check 'docker' 'Base' 'Docker Desktop' 'ok' "Running (engine $($docker.Text.Trim()))."
}

# The model engine: llama-swap (127.0.0.1:11435) in front of llama.cpp's llama-server.
$engineUrl = 'http://127.0.0.1:11435'
$swapExe = Join-Path $root 'stack\llama\bin\llama-swap.exe'
if (-not (Get-Json "$engineUrl/health")) {
    $installed = Test-Path -LiteralPath $swapExe
    Add-Check 'engine' 'Base' 'Model engine (llama.cpp)' 'fail' $(if ($installed) { 'Installed but not running.' } else { 'Not installed.' }) $(if ($installed) { 'Start AWC from the tray (Start AI Workstation).' } else { 'Install "llama.cpp" on the Modules tab (or run stack\llama\Install-LlamaCpp.ps1).' }) $(if ($installed) { 'start-awc' } else { '' })
} else {
    Add-Check 'engine' 'Base' 'Model engine (llama.cpp)' 'ok' 'Running (llama-swap on port 11435).'
    $names = @((Get-Json "$engineUrl/v1/models").data | ForEach-Object { $_.id })
    $files = Join-Path $root 'stack\llama\models'
    if ($names -contains $model -and (Test-Path (Join-Path $files 'Qwen3.5-9B-Q4_K_M.gguf'))) { Add-Check 'model' 'Base' "Chat model $model" 'ok' 'Downloaded.' }
    else { Add-Check 'model' 'Base' "Chat model $model" 'fail' 'Not downloaded.' 'Install "llama.cpp" again on the Modules tab (about 6 GB).' }
    if ($names -contains 'all-minilm:22m' -and (Test-Path (Join-Path $files 'all-MiniLM-L6-v2-f16.gguf'))) { Add-Check 'embed' 'Base' 'Memory search model (all-minilm:22m)' 'ok' 'Downloaded.' }
    else { Add-Check 'embed' 'Base' 'Memory search model (all-minilm:22m)' 'warn' 'Missing, so memory cannot search.' 'Install "llama.cpp" again on the Modules tab.' }
    $yaml = try { Get-Content -LiteralPath (Join-Path $root 'stack\llama\llama-swap.yaml') -Raw } catch { '' }
    $ctx = if ($yaml -match '--ctx-size (\d+)') { [int]$Matches[1] } else { 0 }
    if ($ctx -ge 16384) { Add-Check 'context' 'Base' 'Context size' 'ok' "$([int]($ctx / 1024))K tokens. A prompt that does not fit is refused, never cut silently." }
    else { Add-Check 'context' 'Base' 'Context size' 'warn' 'The context window is small, so long tasks will not fit.' 'Set --ctx-size 32768 in stack\llama\llama-swap.yaml and restart AWC.' }
    $loaded = @((Get-Json "$engineUrl/running").running) | Where-Object { $_.model -eq $model } | Select-Object -First 1
    if ($loaded) { Add-Check 'gpu-split' 'Base' 'Model on the graphics card' 'ok' "Loaded ($($loaded.state)). It is set to sit entirely on the graphics card." }
    else { Add-Check 'gpu-split' 'Base' 'Model on the graphics card' 'info' 'Not loaded right now; it loads on the first question (about 6 s).' }
}$smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
if ($smi) {
    $q = Invoke-Native $smi.Source @('--query-gpu=name,memory.used,memory.total', '--format=csv,noheader,nounits')
    if ($q.Ok) {
        $f = $q.Text.Split(',') | ForEach-Object { $_.Trim() }
        $free = [int]$f[2] - [int]$f[1]
        Add-Check 'gpu' 'Base' "Graphics card ($($f[0]))" $(if ($free -lt 1024 -and -not $loaded) { 'warn' } else { 'ok' }) "$([math]::Round([int]$f[1] / 1024, 1)) of $([math]::Round([int]$f[2] / 1024, 1)) GB in use." $(if ($free -lt 1024 -and -not $loaded) { 'Something else is using the graphics card; the model will run slowly until it is closed.' } else { '' })
    }
}

# ---------- 2. The modules ----------
if ($dockerOk) {
    $web = Get-ContainerState 'awc-chat-openwebui'
    if (-not $web) { Add-Check 'webui' 'Modules' 'Open WebUI (chat page)' 'fail' 'Not installed.' 'Run Setup-AWC.ps1.' }
    elseif (-not $web.Running) { Add-Check 'webui' 'Modules' 'Open WebUI (chat page)' 'fail' 'Stopped.' 'Start AWC from the tray.' 'start-awc' }
    elseif ($web.Health -and $web.Health -ne 'healthy') { Add-Check 'webui' 'Modules' 'Open WebUI (chat page)' 'warn' "Running but $($web.Health)." 'Wait a minute; if it stays like this, restart AWC from the tray.' }
    else { Add-Check 'webui' 'Modules' 'Open WebUI (chat page)' 'ok' "Running at http://localhost:$webuiPort." }

    $sx = Get-ContainerState 'awc-websearch-searxng'
    if (-not $sx -or -not $sx.Running) { Add-Check 'search' 'Modules' 'Web search (SearXNG)' 'fail' 'Not running.' 'Start AWC from the tray.' 'start-awc' }
    else {
        $port = if ($config.interface.searxng_port) { [int]$config.interface.searxng_port } else { 8080 }
        $s = Get-Json "http://127.0.0.1:$port/search?q=weather&format=json" 20
        $n = @($s.results).Count
        if ($n -gt 0) { Add-Check 'search' 'Modules' 'Web search (SearXNG)' 'ok' "Working ($n results for a test search)." }
        else { Add-Check 'search' 'Modules' 'Web search (SearXNG)' 'fail' 'Running, but a test search found nothing (search sites may be blocking it).' 'Let SearXNG use more search sites.' 'fix-search' }
    }

    $health = Get-Json "http://127.0.0.1:$toolsPort/health" 8
    if (-not $health) { Add-Check 'tools' 'Modules' 'AWC tool server' 'fail' 'Not answering, so the assistant has no VM or memory tools.' 'Start the tool server.' 'start-tools' }
    else { Add-Check 'tools' 'Modules' 'AWC tool server' 'ok' "Running (version $($health.version))." }

    $mem = Get-ContainerState 'awc-memory-mem0'
    if (-not $mem -or -not $mem.Running) { Add-Check 'memory' 'Modules' 'Memory (Mem0)' 'fail' 'Not running, so the assistant cannot remember or recall.' 'Start the memory service.' 'start-memory' }
    elseif ($health -and -not $health.memory) { Add-Check 'memory' 'Modules' 'Memory (Mem0)' 'warn' 'Running, but the tool server cannot reach it yet.' 'Wait a minute, or restart the memory service.' 'start-memory' }
    else {
        $keyFile = Join-Path $secrets 'mem0-key.txt'
        $keyOk = (Test-Path $keyFile) -and ((Get-Content $keyFile -Raw).Trim() -ne 'not-configured')
        Add-Check 'memory' 'Modules' 'Memory (Mem0)' $(if ($keyOk) { 'ok' } else { 'warn' }) $(if ($keyOk) { 'Running.' } else { 'Running, but AWC has no Mem0 key.' }) $(if (-not $keyOk) { 'Run Setup-AWC.ps1 -Mem0KeyFile <file with the key>.' } else { '' })
    }

    $image = Invoke-Native 'docker' @('image', 'inspect', 'awc-vm:1.0', '--format', '{{.Size}}')
    if (-not $image.Ok) { Add-Check 'vm-image' 'VMs' 'VM image' 'fail' 'The VM image has not been built.' 'Build it (takes a few minutes).' 'build-vm' }
    else { Add-Check 'vm-image' 'VMs' 'VM image' 'ok' "Built ($([math]::Round([double]$image.Text.Trim() / 1GB, 1)) GB, with Firefox, ffmpeg and yt-dlp)." }
    foreach ($v in @(@{ Id = 'vm-persistent'; Name = 'Persistent VM'; C = 'awc-vm-persistent'; Key = 'persistent' }, @{ Id = 'vm-non-persistent'; Name = 'Non-Persistent VM'; C = 'awc-vm-nonpersistent'; Key = 'non-persistent' })) {
        $st = Get-ContainerState $v.C
        if (-not $st -or -not $st.Running) { Add-Check $v.Id 'VMs' $v.Name 'info' 'Off. That is normal: switch it on from the tray when you want it; tasks start the Non-Persistent VM by themselves.' }
        elseif ($health -and -not $health.($v.Key)) { Add-Check $v.Id 'VMs' $v.Name 'warn' 'On, but the tool server cannot reach it.' 'Switch it off and on again from the tray.' }
        else { Add-Check $v.Id 'VMs' $v.Name $(if ($st.Internet) { 'warn' } else { 'ok' }) $(if ($st.Internet) { 'On, with internet on. Switch internet off when you no longer need it.' } else { 'On, no internet.' }) }
    }
}

# ---------- 3. The wiring ----------
if ($dockerOk) {
    $w = Invoke-Native 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'Set-AWCWiring.ps1'), '-Action', 'Status', '-Json')
    $line = ($w.Text -split "`n" | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1)
    $ws = if ($line) { $line | ConvertFrom-Json } else { $null }
    foreach ($p in @($ws.plugs)) {
        $st = switch ($p.state) { 'Connected' { 'ok' } 'Disconnected' { 'info' } default { 'fail' } }
        $detail = switch ($p.state) { 'Connected' { "Plugged in. $($p.summary) $((@($p.notes)) -join ' ')" } 'Disconnected' { 'Unplugged on the wiring board.' } default { (@($p.problems) -join ' ') } }
        Add-Check ('plug-' + $p.id) 'Wiring' $p.title $st $detail.Trim() $(if ($st -eq 'fail') { 'Repair the wiring (pushes every plug again).' } else { '' }) $(if ($st -eq 'fail') { 'repair-wiring' } else { '' })
    }
}

# ---------- 4. The tray (it lends internet to VM tasks) ----------
$tray = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'AI-Workstation-Tray\.ps1|Initialize-AI-Workstation\.ps1' }
if ($tray) { Add-Check 'tray' 'Wiring' 'AWC tray' 'ok' 'Running. It switches the Non-Persistent VM''s internet on for tasks, and off afterwards.' }
else { Add-Check 'tray' 'Wiring' 'AWC tray' 'warn' 'Not running, so tasks that need internet (clip video, read a page, check a site) will fail.' 'Start the AWC tray.' 'start-tray' }

# Backups (Backup-AWC.ps1 writes runtime\backup-last.json after each run)
$backupFile = Join-Path $PSScriptRoot 'runtime\backup-last.json'
if (Test-Path -LiteralPath $backupFile) {
    try {
        $b = Get-Content -LiteralPath $backupFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $age = (Get-Date) - [datetime]$b.at
        $when = if ($age.TotalHours -lt 24) { 'today' } else { '{0:N0} days ago' -f $age.TotalDays }
        if (-not $b.ok) { Add-Check 'backup' 'Wiring' 'Backups' 'warn' "The last backup ($when) did not finish: $($b.text)" 'Connect the backup disk, then run Backup-AWC.ps1.' }
        elseif ($age.TotalDays -gt 7) { Add-Check 'backup' 'Wiring' 'Backups' 'warn' "The last backup was $when." 'Connect the backup disk, then run Backup-AWC.ps1.' }
        else { Add-Check 'backup' 'Wiring' 'Backups' 'ok' "Last backup $when. $($b.text)" }
    } catch { Add-Check 'backup' 'Wiring' 'Backups' 'warn' 'The backup record could not be read.' }
} else { Add-Check 'backup' 'Wiring' 'Backups' 'warn' 'No backup has been made yet.' 'Run Backup-AWC.ps1.' }

# ---------- 5. End to end: the model uses a tool ----------
if ($Full) {
    $keyPath = Join-Path $secrets 'tools-key.txt'
    if (-not (Get-Json "$engineUrl/health") -or -not $health -or -not (Test-Path $keyPath)) {
        Add-Check 'e2e' 'End to end' 'Model uses a tool' 'skip' 'Skipped: the model engine or the tool server is down (see above).'
    } else {
        $started = Get-Date
        try {
            $key = (Get-Content $keyPath -Raw).Trim()
            $tool = @{ type = 'function'; function = @{ name = 'recall_facts'; description = 'Search previously saved facts in long-term memory.'
                parameters = @{ type = 'object'; properties = @{ query = @{ type = 'string'; description = 'What to look for.' } }; required = @('query') } } }
            $messages = New-Object System.Collections.ArrayList
            # The same instructions the chat model gets from the wiring board.
            $system = (@($wiring.base_prompt, $wiring.plugs.'webui-memory'.instructions) | Where-Object { $_ }) -join "`n`n"
            [void]$messages.Add(@{ role = 'system'; content = $system })
            [void]$messages.Add(@{ role = 'user'; content = 'What do you remember about my projects? Answer in one short sentence.' })
            $body = @{ model = $model; messages = $messages; tools = @($tool); stream = $false; max_tokens = 1500; temperature = 0 }
            $r1 = Invoke-RestMethod -Uri "$engineUrl/v1/chat/completions" -Method Post -Body ($body | ConvertTo-Json -Depth 10) -ContentType 'application/json' -TimeoutSec 240
            $reply = $r1.choices[0].message
            $call = @($reply.tool_calls) | Select-Object -First 1
            if (-not $call) { throw 'The model answered without using the tool.' }
            $q = [string](([string]$call.function.arguments | ConvertFrom-Json).query)
            $facts = Invoke-RestMethod -Uri "http://127.0.0.1:$toolsPort/memory/recall" -Method Post -Headers @{ Authorization = "Bearer $key" } -Body (@{ query = $(if ($q) { $q } else { 'projects' }) } | ConvertTo-Json) -ContentType 'application/json' -TimeoutSec 30
            [void]$messages.Add(@{ role = 'assistant'; content = $reply.content; tool_calls = @($reply.tool_calls) })
            [void]$messages.Add(@{ role = 'tool'; tool_call_id = $call.id; content = ($facts | ConvertTo-Json -Compress) })
            $body.messages = $messages
            $r2 = Invoke-RestMethod -Uri "$engineUrl/v1/chat/completions" -Method Post -Body ($body | ConvertTo-Json -Depth 10) -ContentType 'application/json' -TimeoutSec 240
            $secs = [int]((Get-Date) - $started).TotalSeconds
            if (-not $r2.choices[0].message.content) { throw 'The model did not answer after the tool result.' }
            Add-Check 'e2e' 'End to end' 'Model uses a tool' 'ok' "The model called recall_facts, memory answered with $(@($facts.facts).Count) fact(s), and the model replied ($secs s)."
        } catch {
            Add-Check 'e2e' 'End to end' 'Model uses a tool' 'fail' $_.Exception.Message 'Check the items above. If they are all fine, restart AWC from the tray and run this again.'
        }
    }
}

# ---------- report ----------
$counts = @{ fail = @($results | Where-Object { $_.status -eq 'fail' }).Count; warn = @($results | Where-Object { $_.status -eq 'warn' }).Count }
$summary = if ($counts.fail) { "$($counts.fail) problem(s) need fixing." } elseif ($counts.warn) { "Working, with $($counts.warn) thing(s) to look at." } else { 'Everything is working.' }
if ($Json) {
    [ordered]@{ checkedAt = (Get-Date).ToString('o'); summary = $summary; failures = $counts.fail; warnings = $counts.warn; checks = $results } | ConvertTo-Json -Depth 6 -Compress
} else {
    $colours = @{ ok = 'Green'; info = 'Gray'; warn = 'Yellow'; fail = 'Red'; skip = 'DarkGray' }
    $words = @{ ok = 'OK  '; info = 'NOTE'; warn = 'WARN'; fail = 'FAIL'; skip = 'SKIP' }
    $area = ''
    foreach ($c in $results) {
        if ($c.area -ne $area) { $area = $c.area; Write-Host ''; Write-Host $area -ForegroundColor Cyan }
        Write-Host ("  [{0}] {1}: {2}" -f $words[$c.status], $c.name, $c.detail) -ForegroundColor $colours[$c.status]
        if ($c.fix) { Write-Host ("         Fix: {0}{1}" -f $c.fix, $(if ($c.fixId) { "  (.\Test-AWCHealth.ps1 -Fix $($c.fixId))" } else { '' })) -ForegroundColor $colours[$c.status] }
    }
    Write-Host ''
    Write-Host $summary -ForegroundColor $(if ($counts.fail) { 'Red' } elseif ($counts.warn) { 'Yellow' } else { 'Green' })
}
if ($counts.fail) { exit 1 } else { exit 0 }
