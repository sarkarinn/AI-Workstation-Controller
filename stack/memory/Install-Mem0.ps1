# AWC memory module installer - Windows PowerShell 5.1
# Installs Mem0 (long-term memory) from AWC's own recipe in stack\memory\compose.yaml.
#   1. Gets the Mem0 source into stack\memory\mem0-src: a copy of an existing Mem0 folder
#      (-From), or the official mem0ai/mem0 repository at the commit AWC was tested with,
#      plus AWC's one-line change (awc-mem0.patch: the embedding size setting).
#   2. Writes Mem0's settings (mem0-src\server\.env) with new private passwords, set up to
#      use Ollama on this PC (qwen3.5:9b, and all-minilm for memory search).
#   3. Reuses an older Mem0 install's images and database if they exist, so memories are kept.
#   4. Builds what is missing and starts the three containers (awc-memory-*).
# Run it from the Modules tab of the AWC window, or:
#   .\Set-AWCModule.ps1 -Action Install -Id mem0
#   .\stack\memory\Install-Mem0.ps1 -From E:\path\to\mem0      move an existing install into AWC
param(
    [string]$From,
    [switch]$NoStart
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$src = Join-Path $here 'mem0-src'
$compose = Join-Path $here 'compose.yaml'
$commit = 'ed1f10fc87080f0b67f99be370817504888462ab'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Say([string]$Text) { Write-Output $Text }
function Invoke-Tool([string]$Exe, [string[]]$Arguments) {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $Exe @Arguments 2>&1 | ForEach-Object { Say "   $_" } } finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "$Exe $($Arguments -join ' ') failed." }
}
function Test-Docker([string[]]$Arguments) {
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & docker @Arguments 2>&1 | Out-Null } finally { $ErrorActionPreference = $previous }
    return $LASTEXITCODE -eq 0
}
function New-Secret { -join ((1..32) | ForEach-Object { '{0:x2}' -f (Get-Random -Maximum 256) }) }

# ---------- 1. the source ----------
if (Test-Path -LiteralPath (Join-Path $src 'server\dev.Dockerfile')) {
    Say 'Mem0 source: already in stack\memory\mem0-src.'
} elseif ($From) {
    if (-not (Test-Path -LiteralPath (Join-Path $From 'server\dev.Dockerfile'))) { throw "$From does not look like a Mem0 folder (no server\dev.Dockerfile)." }
    Say "Copying the Mem0 source from $From ..."
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & robocopy $From $src /E /NFL /NDL /NJH /NJS /NP | Out-Null
    $code = $LASTEXITCODE; $ErrorActionPreference = $previous
    if ($code -ge 8) { throw "Copying from $From failed (robocopy code $code)." }
} else {
    # The pinned commit as a zip from GitHub, so Git does not need to be installed.
    Say 'Downloading the Mem0 source (github.com/mem0ai/mem0, the tested version) ...'
    $zip = Join-Path $env:TEMP "awc-mem0-$commit.zip"
    $unpack = Join-Path $env:TEMP "awc-mem0-$commit"
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -UseBasicParsing -Uri "https://codeload.github.com/mem0ai/mem0/zip/$commit" -OutFile $zip
    Remove-Item -LiteralPath $unpack -Recurse -Force -ErrorAction SilentlyContinue
    Expand-Archive -LiteralPath $zip -DestinationPath $unpack -Force
    Move-Item -LiteralPath (Get-ChildItem -LiteralPath $unpack -Directory | Select-Object -First 1).FullName -Destination $src
    Remove-Item -LiteralPath $zip, $unpack -Recurse -Force -ErrorAction SilentlyContinue
    # AWC's one-line change (also in awc-mem0.patch): let the embedding size follow the model.
    $main = Join-Path $src 'server\main.py'
    $text = [IO.File]::ReadAllText($main)
    $anchor = '"collection_name": POSTGRES_COLLECTION_NAME,'
    if ($text -notmatch 'MEM0_EMBEDDING_DIMS') {
        if ($text.IndexOf($anchor) -lt 0) { throw 'The Mem0 source did not look as expected (server\main.py), so AWC''s change could not be applied.' }
        $i = $text.IndexOf($anchor) + $anchor.Length
        $indent = '            '
        $text = $text.Insert($i, "`n$indent" + '"embedding_model_dims": int(os.getenv("MEM0_EMBEDDING_DIMS", "1536")),')
        [IO.File]::WriteAllText($main, $text, $utf8)
    }
    Say 'Mem0 source ready.'
}
[System.IO.Directory]::CreateDirectory((Join-Path $src 'server\history')) | Out-Null

# ---------- 2. settings ----------
$envPath = Join-Path $src 'server\.env'
if (Test-Path -LiteralPath $envPath) {
    Say 'Mem0 settings: kept the existing server\.env.'
} else {
    $lines = @(
        'POSTGRES_HOST=postgres', 'POSTGRES_PORT=5432', 'POSTGRES_DB=postgres', 'POSTGRES_USER=postgres',
        "POSTGRES_PASSWORD=$(New-Secret)", 'POSTGRES_COLLECTION_NAME=memories', "JWT_SECRET=$(New-Secret)",
        '# Mem0 talks to Ollama through its OpenAI-compatible address; the key is not checked.',
        'OPENAI_API_KEY=ollama', 'OPENAI_BASE_URL=http://host.docker.internal:11434/v1',
        'MEM0_DEFAULT_LLM_MODEL=qwen3.5:9b', 'MEM0_DEFAULT_EMBEDDER_MODEL=all-minilm:22m', 'MEM0_EMBEDDING_DIMS=384',
        'AUTH_DISABLED=false', 'MEM0_TELEMETRY=false', 'APP_DB_NAME=mem0_app')
    [System.IO.File]::WriteAllText($envPath, (($lines -join "`n") + "`n"), $utf8)
    Say 'Mem0 settings: written, with new private passwords.'
}

# ---------- 3. reuse an older install's images and database ----------
$settings = @()
$images = @(@('AWC_MEM0_IMAGE', 'awc-mem0-dashboard-pilot-mem0:latest'), @('AWC_MEM0_DASHBOARD_IMAGE', 'awc-mem0-dashboard-pilot-mem0-dashboard:latest'))
$reuse = @($images | Where-Object { Test-Docker @('image', 'inspect', $_[1]) }).Count -eq $images.Count
if ($reuse) { foreach ($pair in $images) { $settings += "$($pair[0])=$($pair[1])" } }
if (Test-Docker @('volume', 'inspect', 'awc-mem0-dashboard-pilot_postgres_db')) {
    $settings += 'AWC_MEMORY_DB_VOLUME=awc-mem0-dashboard-pilot_postgres_db'
    Say 'Keeping the memories in the existing Mem0 database.'
}
[System.IO.File]::WriteAllText((Join-Path $here '.env'), (($settings -join "`n") + "`n"), $utf8)

# ---------- 4. the memory-search model ----------
try {
    $tags = Invoke-RestMethod 'http://127.0.0.1:11434/api/tags' -TimeoutSec 5
    if (-not (@($tags.models | ForEach-Object { $_.name }) -contains 'all-minilm:22m')) {
        Say 'Downloading all-minilm:22m (about 46 MB) for memory search ...'
        Invoke-RestMethod 'http://127.0.0.1:11434/api/pull' -Method Post -Body '{"model":"all-minilm:22m","stream":false}' -ContentType 'application/json' -TimeoutSec 600 | Out-Null
    }
} catch { Say 'Ollama is not running, so all-minilm:22m was not checked. Start AWC, then run: ollama pull all-minilm:22m' }

# ---------- 5. build and start ----------
if ($NoStart) { Say 'Ready. Start it with: docker compose -f stack\memory\compose.yaml up -d'; exit 0 }
$composeArgs = @('compose', '-f', $compose, 'up', '-d')
if ($reuse) { $composeArgs += '--no-build'; Say 'Starting Mem0 (existing images) ...' }
else { $composeArgs += '--build'; Say 'Building and starting Mem0 (about 10 minutes the first time) ...' }
Invoke-Tool 'docker' $composeArgs
$deadline = (Get-Date).AddMinutes(3)
do {
    Start-Sleep -Seconds 3
    $up = $false
    try { Invoke-RestMethod 'http://127.0.0.1:8888/auth/setup-status' -TimeoutSec 3 | Out-Null; $up = $true } catch { }
} while (-not $up -and (Get-Date) -lt $deadline)
if (-not $up) { throw 'Mem0 did not answer on port 8888 within 3 minutes. See: docker logs awc-memory-mem0' }
Say 'Mem0 is running: dashboard on http://localhost:3088.'
