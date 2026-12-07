<#
.SYNOPSIS
    Installs the Image maker module: stable-diffusion.cpp's sd-server (CUDA build for Windows)
    and the Z-Image Turbo model, all from pinned, checksummed downloads.

.DESCRIPTION
    Everything goes under stack\image (ignored by Git):
      bin\     sd-server.exe and the CUDA runtime  (about 1 GB)
      models\  Z-Image Turbo Q4_K, its Qwen3 4B text encoder and the FLUX VAE  (about 6.2 GB)
    Downloads resume if interrupted, and each file's SHA-256 is checked before it is used.
    Nothing runs on the graphics card during the install. AWC starts sd-server with the rest of
    the workstation; it holds no model in memory until a picture is asked for.
#>
param([switch]$Json)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$here = $PSScriptRoot
$bin = Join-Path $here 'bin'
$models = Join-Path $here 'models'
$downloads = Join-Path $here 'downloads'

# Pinned versions. To update: change the tag or revision and the SHA-256 together.
$sdTag = 'master-1203-da1c031'
$files = @(
    @{ url = "https://github.com/leejet/stable-diffusion.cpp/releases/download/$sdTag/sd-master-da1c031-bin-win-cuda12-x64.zip"
       sha = '56024e6e0d0021e545566fc35ddc7034c482dfbc2fda79e59aac3a53e7725507'; to = 'downloads\sd-bin.zip'; unzip = $true; done = 'sd-server.exe' }
    @{ url = "https://github.com/leejet/stable-diffusion.cpp/releases/download/$sdTag/cudart-sd-bin-win-cu12-x64.zip"
       sha = 'fe20366827d357c00797eebb58244dddab7fd9a348d70090c3871004c320f38d'; to = 'downloads\cudart.zip'; unzip = $true; done = 'cudart64_*.dll' }
    @{ url = 'https://huggingface.co/leejet/Z-Image-Turbo-GGUF/resolve/c61c0e422dc8b541b7548cf33a4ef8302b0f8085/z_image_turbo-Q4_K.gguf'
       sha = '14b375ab4f226bc5378f68f37e899ef3c2242b8541e61e2bc1aff40976086fbd'; to = 'models\diffusion_models\z_image_turbo-Q4_K.gguf' }
    @{ url = 'https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/a06e946bb6b655725eafa393f4a9745d460374c9/Qwen3-4B-Instruct-2507-Q4_K_M.gguf'
       sha = '3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597'; to = 'models\text_encoders\Qwen3-4B-Instruct-2507-Q4_K_M.gguf' }
    @{ url = 'https://huggingface.co/Comfy-Org/z_image_turbo/resolve/6fc90a3b1b653e935a0d175e260736de25b84df5/split_files/vae/ae.safetensors'
       sha = 'afc8e28272cd15db3919bacdb6918ce9c1ed22e96cb12c4d5ed0fba823529e38'; to = 'models\vae\ae.safetensors' }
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

$exe = Get-ChildItem -LiteralPath $bin -Recurse -Filter 'sd-server.exe' | Select-Object -First 1
if (-not $exe) { throw 'sd-server.exe was not in the download.' }
# The zips are only needed to install; the unpacked copy is what runs.
Remove-Item -LiteralPath $downloads -Recurse -Force -ErrorAction SilentlyContinue
$out = @{ ok = $true; server = $exe.FullName; text = 'Image maker installed.' }
if ($Json) { $out | ConvertTo-Json -Compress } else { Say $out.text }
