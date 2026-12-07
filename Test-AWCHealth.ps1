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
$ollamaPort = if ($config.ollama.port) { [int]$config.ollama.port } else { 11434 }
$ollamaUrl = "http://127.0.0.1:$ollamaPort"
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
    'start-awc' = { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Workstation-Service.ps1') -Action Start | Out-Null; 'AWC was started (Ollama, Open WebUI, SearXNG, tool server).' }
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

# ---------- 1. The base: Docker and Ollama ----------
$docker = Invoke-Native 'docker' @('info', '--format', '{{.ServerVersion}}')
$dockerOk = $docker.Ok
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Add-Check 'docker' 'Base' 'Docker Desktop' 'fail' 'Docker Desktop is not installed.' 'Install Docker Desktop from https://docs.docker.com/desktop/, then run Setup-AWC.ps1.'
} elseif (-not $dockerOk) {
    Add-Check 'docker' 'Base' 'Docker Desktop' 'fail' 'Docker Desktop is not running, so Open WebUI, search, tools, memory and the VMs are all down.' 'Start Docker Desktop and wait for "Engine running".' 'start-docker'
} else {
    Add-Check 'docker' 'Base' 'Docker Desktop' 'ok' "Running (engine $($docker.Text.Trim()))."
}

$version = Get-Json "$ollamaUrl/api/version"
$exe = if ($config.ollama.executable) { [Environment]::ExpandEnvironmentVariables([string]$config.ollama.executable) } else { '' }
if (-not $version) {
    $installed = $exe -and (Test-Path -LiteralPath $exe)
    Add-Check 'ollama' 'Base' 'Ollama (runs the model)' 'fail' $(if ($installed) { 'Ollama is installed but not running.' } else { 'Ollama was not found.' }) $(if ($installed) { 'Start AWC from the tray (Start AI Workstation).' } else { 'Install Ollama from https://ollama.com/download and set its path in config.json.' }) $(if ($installed) { 'start-awc' } else { '' })
} else {
    Add-Check 'ollama' 'Base' 'Ollama (runs the model)' 'ok' "Running, version $($version.version)."
    $tags = Get-Json "$ollamaUrl/api/tags"
    $names = @($tags.models | ForEach-Object { $_.name })
    if ($names -contains $model) { Add-Check 'model' 'Base' "Chat model $model" 'ok' 'Downloaded.' }
    else { Add-Check 'model' 'Base' "Chat model $model" 'fail' 'Not downloaded.' "Run: ollama pull $model (about 6 GB)." }
    if ($names -contains 'all-minilm:22m') { Add-Check 'embed' 'Base' 'Memory search model (all-minilm:22m)' 'ok' 'Downloaded.' }
    else { Add-Check 'embed' 'Base' 'Memory search model (all-minilm:22m)' 'warn' 'Not downloaded, so memory cannot search.' 'Run: ollama pull all-minilm:22m' }
    $ctx = if ($config.ollama.context_length) { [int]$config.ollama.context_length } else { 0 }
    if ($ctx -ge 16384) { Add-Check 'context' 'Base' 'Context size' 'ok' "$([int]($ctx / 1024))K tokens, so long tool results are not cut off." }
    else { Add-Check 'context' 'Base' 'Context size' 'warn' 'Ollama uses its small default context, which cuts long prompts and causes made-up answers.' 'Set ollama.context_length to 32768 in config.json and restart AWC.' }
    $ps = Get-Json "$ollamaUrl/api/ps"
    $loaded = @($ps.models) | Where-Object { $_.name -eq $model } | Select-Object -First 1
    if ($loaded) {
        $pct = if ($loaded.size -gt 0) { [int](100 * $loaded.size_vram / $loaded.size) } else { 0 }
        $status = if ($pct -ge 90) { 'ok' } else { 'info' }
        Add-Check 'gpu-split' 'Base' 'Model on the graphics card' $status "$pct% of the model is on the graphics card ($([math]::Round($loaded.size_vram / 1GB, 1)) of $([math]::Round($loaded.size / 1GB, 1)) GB); the rest runs from RAM, which is slower." $(if ($pct -lt 90) { 'Close games or GPU jobs (for example MLAT training) to free graphics memory, then ask again.' } else { '' })
    } else {
        Add-Check 'gpu-split' 'Base' 'Model on the graphics card' 'info' 'The model is not loaded right now; Ollama loads it on the first question (about 10 s).'
    }
}
$smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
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
    if (-not $version -or -not $health -or -not (Test-Path $keyPath)) {
        Add-Check 'e2e' 'End to end' 'Model uses a tool' 'skip' 'Skipped: Ollama or the tool server is down (see above).'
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
            $body = @{ model = $model; messages = $messages; tools = @($tool); stream = $false; options = @{ num_predict = 1500; temperature = 0 } }
            $r1 = Invoke-RestMethod -Uri "$ollamaUrl/api/chat" -Method Post -Body ($body | ConvertTo-Json -Depth 10) -ContentType 'application/json' -TimeoutSec 240
            $call = @($r1.message.tool_calls) | Select-Object -First 1
            if (-not $call) { throw 'The model answered without using the tool.' }
            $q = [string]$call.function.arguments.query
            $facts = Invoke-RestMethod -Uri "http://127.0.0.1:$toolsPort/memory/recall" -Method Post -Headers @{ Authorization = "Bearer $key" } -Body (@{ query = $(if ($q) { $q } else { 'projects' }) } | ConvertTo-Json) -ContentType 'application/json' -TimeoutSec 30
            [void]$messages.Add($r1.message)
            [void]$messages.Add(@{ role = 'tool'; tool_name = 'recall_facts'; content = ($facts | ConvertTo-Json -Compress) })
            $body.messages = $messages
            $r2 = Invoke-RestMethod -Uri "$ollamaUrl/api/chat" -Method Post -Body ($body | ConvertTo-Json -Depth 10) -ContentType 'application/json' -TimeoutSec 240
            $secs = [int]((Get-Date) - $started).TotalSeconds
            if (-not $r2.message.content) { throw 'The model did not answer after the tool result.' }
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
