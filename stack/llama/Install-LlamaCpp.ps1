<#
.SYNOPSIS
    Installs the model engine: llama.cpp's llama-server (CUDA 12 build, which still supports
    Pascal cards such as the GTX 1080), llama-swap in front of it, and the models AWC uses,
    all from pinned, checksummed downloads.

.DESCRIPTION
    Everything goes under stack\llama (ignored by Git, apart from this script and llama-swap.yaml):
      bin\     llama-server.exe, the CUDA runtime and llama-swap.exe  (about 1.2 GB)
      models\  Qwen 3.5 9B (Q4_K_M), its vision projector and all-MiniLM-L6-v2 for Mem0  (about 6.3 GB)
    Downloads resume if interrupted, and each file's SHA-256 is checked before it is used.
    Nothing runs on the graphics card during the install. llama-swap loads a model only when
    something asks for it, and unloads it after it has been idle (see llama-swap.yaml).
#>
param([switch]$Json)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$here = $PSScriptRoot
$bin = Join-Path $here 'bin'
$downloads = Join-Path $here 'downloads'

# Pinned versions. To update: change the tag or revision and the SHA-256 together.
$llamaTag = 'b13263'
$swapTag = 'v282'
$qwenRev = '3885219b6810b007914f3a7950a8d1b469d598a5'
$miniRev = '544f204f2eaa2d71361ffc74d6df7170285b286a'
$files = @(
    @{ url = "https://github.com/ggml-org/llama.cpp/releases/download/$llamaTag/llama-$llamaTag-bin-win-cuda-12.4-x64.zip"
       sha = '1bb711fa771c09d4c363e84bb4b4f2725cfdb1ce1367555924bd8985c658c360'; to = 'downloads\llama-bin.zip'; unzip = $true; done = 'llama-server.exe' }
    @{ url = "https://github.com/ggml-org/llama.cpp/releases/download/$llamaTag/cudart-llama-bin-win-cuda-12.4-x64.zip"
       sha = '8c79a9b226de4b3cacfd1f83d24f962d0773be79f1e7b75c6af4ded7e32ae1d6'; to = 'downloads\cudart.zip'; unzip = $true; done = 'cudart64_*.dll' }
    @{ url = "https://github.com/mostlygeek/llama-swap/releases/download/$swapTag/llama-swap_$($swapTag.TrimStart('v'))_windows_amd64.zip"
       sha = 'd5d2eea487f06311119a2add87243cb5d2e309ae0ecf199813d6cdaa76f26ef4'; to = 'downloads\llama-swap.zip'; unzip = $true; done = 'llama-swap.exe' }
    @{ url = "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/$qwenRev/Qwen3.5-9B-Q4_K_M.gguf"
       sha = '03b74727a860a56338e042c4420bb3f04b2fec5734175f4cb9fa853daf52b7e8'; to = 'models\Qwen3.5-9B-Q4_K_M.gguf' }
    @{ url = "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/$qwenRev/mmproj-F16.gguf"
       sha = 'f70dc3509053962b0d0d3ee8a7eacebf5d60aa560cad78254ae8698516ae029f'; to = 'models\Qwen3.5-9B-mmproj-F16.gguf' }
    @{ url = "https://huggingface.co/second-state/All-MiniLM-L6-v2-Embedding-GGUF/resolve/$miniRev/all-MiniLM-L6-v2-ggml-model-f16.gguf"
       sha = '797b70c4edf85907fe0a49eb85811256f65fa0f7bf52166b147fd16be2be4662'; to = 'models\all-MiniLM-L6-v2-f16.gguf' }
)

function Say([string]$Text) { if (-not $Json) { Write-Host $Text } }

foreach ($f in $files) {
    $target = Join-Path $here $f.to
    $name = Split-Path $target -Leaf
    [void](New-Item -ItemType Directory -Force (Split-Path $target))
    if ($f.done -and (Get-ChildItem -LiteralPath $bin -Recurse -Filter $f.done -ErrorAction SilentlyContinue)) { continue }
    $ok = (Test-Path -LiteralPath $target) -and ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $f.sha)
    if (-not $ok) {
        Say "Downloading $name ..."
        $partial = $target + '.part'
        # A stalled connection (under 10 KB/s for a minute) is dropped and resumed, up to 6 times.
        for ($try = 1; $try -le 6; $try++) {
            & curl.exe -L --fail --silent --show-error --connect-timeout 30 --speed-limit 10000 --speed-time 60 -C - -o $partial $f.url
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Seconds (5 * $try)
        }
        if ($LASTEXITCODE -ne 0) { throw "Could not download $name (curl exit $LASTEXITCODE). Run Install again to resume." }
        $hash = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash
        if ($hash -ne $f.sha) {
            Remove-Item -LiteralPath $partial -Force
            throw "$name did not match its checksum, so it was deleted. Run Install again."
        }
        Move-Item -LiteralPath $partial -Destination $target -Force
    }
    if ($f.unzip) {
        Say "Unpacking $name ..."
        Expand-Archive -LiteralPath $target -DestinationPath $bin -Force
    }
}

foreach ($exe in 'llama-server.exe', 'llama-swap.exe') {
    if (-not (Test-Path -LiteralPath (Join-Path $bin $exe))) { throw "$exe was not in the download." }
}
# The zips are only needed to install; the unpacked copy is what runs.
Remove-Item -LiteralPath $downloads -Recurse -Force -ErrorAction SilentlyContinue
$out = @{ ok = $true; server = (Join-Path $bin 'llama-swap.exe'); text = 'Model engine (llama.cpp) installed.' }
if ($Json) { $out | ConvertTo-Json -Compress } else { Say $out.text }
