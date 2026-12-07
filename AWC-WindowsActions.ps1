# AWC Windows actions - loaded into the AWC tray (Windows PowerShell 5.1)
# The assistant runs in containers and cannot touch Windows. For the few things it may do on
# this PC, the tool server writes a request to runtime\signals\windows\<id>.json, and the tray
# asks the person first, in a small window on top of everything:
#
#     The assistant asks to: take a picture of your screen.   [Allow]  [Deny]
#
# Only after Allow does the tray do it, and it writes the answer to <id>.answer.json. Nothing
# is remembered between requests: every action asks. Unanswered requests are denied after two
# minutes. The actions:
#   screenshot      a picture of the screen the mouse is on, or of all screens (saved as <id>.png)
#   open_app        open a program from the Start menu, by name
#   list_folder     list a folder inside the allowed folders
#   read_file       read a text file inside the allowed folders (up to 200 KB)
#   write_file      write a text file inside the allowed folders (never overwrites unless asked)
#   read_clipboard  the text on the clipboard
#   write_clipboard put text on the clipboard
# The allowed folders are config.json "windows": { "allowed_folders": [...] }, or by default
# AWC Outputs, Documents, Desktop, Downloads and Pictures. The AWC folder itself never is.
param([string]$Root, [System.Windows.Forms.Form]$Owner)

$requestDir = Join-Path $Root 'runtime\signals\windows'
[System.IO.Directory]::CreateDirectory($requestDir) | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)
$script:asking = $null
$script:queue = New-Object System.Collections.Generic.List[string]

function Get-AllowedFolders {
    $docs = [Environment]::GetFolderPath('MyDocuments')
    $outputs = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User'); if (-not $outputs) { $outputs = Join-Path $docs 'AWC Outputs' }
    $list = @($outputs, $docs, [Environment]::GetFolderPath('Desktop'), (Join-Path $env:USERPROFILE 'Downloads'), [Environment]::GetFolderPath('MyPictures'))
    try {
        $cfg = Get-Content -LiteralPath (Join-Path $Root 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.windows.allowed_folders) { $list = @($cfg.windows.allowed_folders | ForEach-Object { [Environment]::ExpandEnvironmentVariables([string]$_) }) }
    } catch { }
    @($list | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\') })
}
# A path is allowed when it is inside an allowed folder and not inside the AWC folder (its keys).
function Resolve-AllowedPath([string]$Path) {
    if (-not $Path) { throw 'No path was given.' }
    $folders = Get-AllowedFolders
    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    if (-not [System.IO.Path]::IsPathRooted($expanded)) { $expanded = Join-Path $folders[0] $expanded }
    $full = [System.IO.Path]::GetFullPath($expanded).TrimEnd('\')
    $awc = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
    if ($full -eq $awc -or $full.StartsWith($awc + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'The AWC folder is never open to the assistant.' }
    foreach ($f in $folders) { if ($full -eq $f -or $full.StartsWith($f + '\', [StringComparison]::OrdinalIgnoreCase)) { return $full } }
    throw "That is outside the folders the assistant may use: $($folders -join '; ')."
}
function Find-StartMenuApp([string]$Name) {
    $roots = @([Environment]::GetFolderPath('CommonStartMenu'), [Environment]::GetFolderPath('StartMenu'))
    $links = @(foreach ($r in $roots) { Get-ChildItem -LiteralPath $r -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue })
    $want = $Name.Trim().ToLowerInvariant()
    $exact = @($links | Where-Object { $_.BaseName.ToLowerInvariant() -eq $want })
    if ($exact) { return $exact[0] }
    $part = @($links | Where-Object { $_.BaseName.ToLowerInvariant().Contains($want) -and $_.BaseName -notmatch 'uninstall|readme|help|website' } | Sort-Object { $_.BaseName.Length })
    if ($part) { return $part[0] }
    return $null
}

# The words in the "asks to" window: plain, and showing exactly what will happen.
function Get-AskText($Req) {
    $a = $Req.args
    switch ([string]$Req.action) {
        'screenshot' { $(if ($a.all_screens) { 'take a picture of all your screens' } else { 'take a picture of the screen your mouse is on' }) + $(if ($a.question) { ", to answer: `"$($a.question)`"" } else { '' }) }
        'open_app' { $app = Find-StartMenuApp ([string]$a.name); if ($app) { "open $($app.BaseName)" } else { "open `"$($a.name)`" (no such program was found, so this will fail)" } }
        'list_folder' { "see the list of files in $($a.path)" }
        'read_file' { "read the file $($a.path)" }
        'write_file' { "$(if ($a.overwrite) { 'write (and replace if it exists)' } else { 'write a new file' }) $($a.path) ($(([string]$a.text).Length) characters)" }
        'read_clipboard' { 'read the text on your clipboard' }
        'write_clipboard' { "put this on your clipboard: `"$(([string]$a.text).Substring(0, [Math]::Min(120, ([string]$a.text).Length)))`"" }
        default { "do something AWC does not know ($($Req.action)), which will be refused" }
    }
}

function Invoke-WindowsAction($Req, [string]$Id) {
    $a = $Req.args
    switch ([string]$Req.action) {
        'screenshot' {
            # The screen the mouse is on (the one being looked at), or every screen when asked.
            $bounds = if ($a.all_screens) { [System.Windows.Forms.SystemInformation]::VirtualScreen } else { [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position).Bounds }
            # The window asking was already closed, so it is not in the picture.
            $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            try { $g.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size) } finally { $g.Dispose() }
            $png = Join-Path $requestDir "$Id.png"
            $bmp.Save($png, [System.Drawing.Imaging.ImageFormat]::Png)
            # A smaller copy for the model: at most 1568 pixels wide, as a JPEG.
            $scale = [Math]::Min(1.0, 1568.0 / $bounds.Width)
            $small = New-Object System.Drawing.Bitmap([int]($bounds.Width * $scale), [int]($bounds.Height * $scale))
            $gs = [System.Drawing.Graphics]::FromImage($small)
            try { $gs.InterpolationMode = 'HighQualityBicubic'; $gs.DrawImage($bmp, 0, 0, $small.Width, $small.Height) } finally { $gs.Dispose() }
            $small.Save((Join-Path $requestDir "$Id.jpg"), [System.Drawing.Imaging.ImageFormat]::Jpeg); $small.Dispose(); $bmp.Dispose()
            $saved = $null
            if ($a.save) {
                $outDir = Join-Path (Get-AllowedFolders)[0] 'Screenshots'
                [System.IO.Directory]::CreateDirectory($outDir) | Out-Null
                $saved = Join-Path $outDir ("Screen $(Get-Date -Format 'yyyy-MM-dd HHmmss').png")
                Copy-Item -LiteralPath $png -Destination $saved
            }
            return @{ ok = $true; image = "$Id.png"; model_image = "$Id.jpg"; width = $bounds.Width; height = $bounds.Height; saved = $saved }
        }
        'open_app' {
            $app = Find-StartMenuApp ([string]$a.name)
            if (-not $app) { return @{ ok = $false; error = "No program called `"$($a.name)`" is in the Start menu." } }
            Start-Process -FilePath $app.FullName
            return @{ ok = $true; opened = $app.BaseName }
        }
        'list_folder' {
            $path = Resolve-AllowedPath ([string]$a.path)
            $items = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop | Select-Object -First 300 | ForEach-Object {
                @{ name = $_.Name; folder = $_.PSIsContainer; bytes = $(if ($_.PSIsContainer) { $null } else { $_.Length }); changed = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm') } })
            return @{ ok = $true; path = $path; items = $items }
        }
        'read_file' {
            $path = Resolve-AllowedPath ([string]$a.path)
            $info = Get-Item -LiteralPath $path -ErrorAction Stop
            if ($info.Length -gt 200KB) { return @{ ok = $false; error = "The file is $([int]($info.Length / 1KB)) KB; the limit is 200 KB." } }
            return @{ ok = $true; path = $path; text = [System.IO.File]::ReadAllText($path) }
        }
        'write_file' {
            $path = Resolve-AllowedPath ([string]$a.path)
            if ((Test-Path -LiteralPath $path) -and -not $a.overwrite) { return @{ ok = $false; error = 'That file already exists. Ask to overwrite it, or choose another name.' } }
            [System.IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
            [System.IO.File]::WriteAllText($path, [string]$a.text, $utf8)
            return @{ ok = $true; path = $path }
        }
        'read_clipboard' { return @{ ok = $true; text = [string][System.Windows.Forms.Clipboard]::GetText() } }
        'write_clipboard' { [System.Windows.Forms.Clipboard]::SetText([string]$a.text); return @{ ok = $true } }
        default { return @{ ok = $false; error = "Unknown action: $($Req.action)" } }
    }
}

function Write-Answer([string]$Id, $Answer) {
    $path = Join-Path $requestDir "$Id.answer.json"
    $tmp = "$path.tmp"
    [System.IO.File]::WriteAllText($tmp, ($Answer | ConvertTo-Json -Depth 6 -Compress), $utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

# The "asks to" window: on top, keyboard friendly (Enter allows only after a moment, Esc denies).
function Show-Ask([string]$Id, $Req) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'AWC: the assistant asks first'; $f.TopMost = $true; $f.ShowInTaskbar = $true
    $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.StartPosition = 'CenterScreen'
    $f.BackColor = [System.Drawing.Color]::FromArgb(53, 57, 62); $f.ForeColor = [System.Drawing.Color]::FromArgb(238, 240, 242)
    $f.Font = New-Object System.Drawing.Font('Segoe UI', 11); $f.ClientSize = New-Object System.Drawing.Size(520, 190)
    $from = if ($Req.source) { [string]$Req.source } else { 'The assistant' }
    $label = New-Object System.Windows.Forms.Label
    $label.SetBounds(20, 18, 480, 110); $label.Text = "$from asks to:`n`n$(Get-AskText $Req)."
    $f.Controls.Add($label)
    $allow = New-Object System.Windows.Forms.Button; $allow.Text = 'Allow'; $allow.SetBounds(270, 140, 110, 34)
    $deny = New-Object System.Windows.Forms.Button; $deny.Text = 'Deny'; $deny.SetBounds(392, 140, 110, 34)
    foreach ($b in $allow, $deny) { $b.FlatStyle = 'Flat'; $b.BackColor = [System.Drawing.Color]::FromArgb(65, 70, 76); $b.ForeColor = $f.ForeColor; $f.Controls.Add($b) }
    $f.CancelButton = $deny
    # Deny has the focus, so a stray Enter or Space never allows anything.
    # (Handlers use the sender: this function has returned by the time they run.)
    $f.add_Shown({ param($s) $s.CancelButton.Focus(); $s.Activate() })
    $script:asking = @{ Id = $Id; Req = $Req; Form = $f; Until = (Get-Date).AddMinutes(2) }
    $allow.add_Click({ Complete-Ask $true })
    $deny.add_Click({ Complete-Ask $false })
    $f.add_FormClosed({ param($s) if ($script:asking -and $script:asking.Form -eq $s) { Complete-Ask $false } })
    $f.Show()
    # The tray starts hidden, and Windows hides the first window a hidden-started program shows,
    # so show it explicitly and bring it to the front.
    if ('AIWorkstationTaskbar' -as [type]) {
        [void][AIWorkstationTaskbar]::ShowWindow($f.Handle, 5); [void][AIWorkstationTaskbar]::SetForegroundWindow($f.Handle)
    }
    [System.Media.SystemSounds]::Question.Play()
}
function Complete-Ask([bool]$Allowed) {
    $ask = $script:asking
    if (-not $ask) { return }
    $script:asking = $null
    try { if ($ask.Form.Visible) { $ask.Form.Close() } } catch { }
    try { $ask.Form.Dispose() } catch { }
    $answer = if (-not $Allowed) { @{ ok = $false; denied = $true; error = 'The user said no.' } }
              else { try { Invoke-WindowsAction $ask.Req $ask.Id } catch { @{ ok = $false; error = $_.Exception.Message } } }
    try { Write-Answer $ask.Id $answer } catch { }
    Remove-Item -LiteralPath (Join-Path $requestDir "$($ask.Id).json") -ErrorAction SilentlyContinue
}

# Called by the tray's timer: one question at a time, oldest first.
function Read-AWCWindowsRequests {
    if ($script:asking) {
        if ((Get-Date) -gt $script:asking.Until) { Complete-Ask $false }
        return
    }
    $files = @(Get-ChildItem -LiteralPath $requestDir -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.answer.json' } | Sort-Object Name)
    foreach ($file in $files) {
        $id = $file.BaseName
        if ([System.IO.File]::Exists((Join-Path $requestDir "$id.answer.json"))) { continue }
        $req = $null
        try { $req = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json } catch { }
        if (-not $req) { continue }
        # A request older than two minutes was given up by the tool server.
        if ($file.LastWriteTime -lt (Get-Date).AddMinutes(-2)) { Remove-Item -LiteralPath $file.FullName -ErrorAction SilentlyContinue; continue }
        # A path outside the allowed folders is refused at once: there is nothing to ask.
        if ([string]$req.action -in 'list_folder', 'read_file', 'write_file') {
            try { [void](Resolve-AllowedPath ([string]$req.args.path)) } catch {
                try { Write-Answer $id @{ ok = $false; error = $_.Exception.Message } } catch { }
                Remove-Item -LiteralPath $file.FullName -ErrorAction SilentlyContinue
                continue
            }
        }
        Show-Ask $id $req
        return
    }
}
