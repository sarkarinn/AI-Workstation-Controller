# Draws the AWC robot (every mood) as vector shapes and adds a sharp 256 x 256 picture to each
# icon in icons\, so the robot in the AWC window stays crisp when it is shown large. The smaller
# pictures already in the icons (16 to 128 pixels, used by the tray) are kept as they are.
#   .\tools\New-RobotIcons.ps1               update every icon (a backup goes to backups\icons-<date>)
#   .\tools\New-RobotIcons.ps1 -Preview x.png  draw a sheet of all moods instead, for checking
# Windows PowerShell 5.1.
param([string]$Preview)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$root = Split-Path $PSScriptRoot -Parent
$iconDir = Join-Path $root 'icons'

function C([string]$Hex) { [System.Drawing.ColorTranslator]::FromHtml($Hex) }
# Accent (glyph and ears) and screen colour for each family of moods, as in the original icons.
$palette = @{
    green  = @{ Accent = C '#43FF41'; Screen = C '#071A0C' }
    cyan   = @{ Accent = C '#22D8F2'; Screen = C '#061A22' }
    purple = @{ Accent = C '#D58BF5'; Screen = C '#1D0D27' }
    red    = @{ Accent = C '#FF3B4E'; Screen = C '#2B0A12' }
    amber  = @{ Accent = C '#F5B428'; Screen = C '#2C1D06' }
    grey   = @{ Accent = C '#C9D2DC'; Screen = C '#111823' }
}
$moods = [ordered]@{
    ready = 'green'; analysing = 'green'; thinking = 'green'; typing = 'green'; working = 'green'; loading = 'green'
    busy = 'cyan'; starting = 'cyan'
    'do-not-disturb' = 'purple'; 'file-operation' = 'purple'; maintenance = 'purple'; scanning = 'purple'; syncing = 'purple'; updating = 'purple'
    disconnected = 'red'; error = 'red'
    stopping = 'amber'; warning = 'amber'
    idle = 'grey'; offline = 'grey'
}

function New-RoundRect([float]$X, [float]$Y, [float]$W, [float]$H, [float]$R) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = 2 * $R
    $p.AddArc($X, $Y, $d, $d, 180, 90); $p.AddArc($X + $W - $d, $Y, $d, $d, 270, 90)
    $p.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, 0, 90); $p.AddArc($X, $Y + $H - $d, $d, $d, 90, 90)
    $p.CloseFigure(); return $p
}
function New-Pen($Color, [float]$Width) {
    $pen = New-Object System.Drawing.Pen($Color, $Width)
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'; $pen.LineJoin = 'Round'
    return $pen
}

# All drawing is in a 128 x 128 design space; the caller scales it to the wanted size.
function Draw-Robot($G, [string]$Mood) {
    $pal = $palette[$moods[$Mood]]
    $a = $pal.Accent
    $frame = C '#F0F6FC'; $ring = C '#8D9AAA'; $earOuter = C '#D3DEE6'
    # Ears
    foreach ($x in 3, 113) {
        $ear = New-RoundRect $x 44 12 40 5; $b = New-Object System.Drawing.SolidBrush($earOuter); $G.FillPath($b, $ear); $b.Dispose(); $ear.Dispose()
        $in = New-RoundRect ($x + 2.5) 47.5 7 33 3; $b = New-Object System.Drawing.SolidBrush($a); $G.FillPath($b, $in); $b.Dispose(); $in.Dispose()
    }
    # Head: a soft outer glow, the white frame, the grey ring and the screen
    $glow = New-RoundRect 11 15 106 98 24; $b = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(70, 230, 240, 250)); $G.FillPath($b, $glow); $b.Dispose(); $glow.Dispose()
    $head = New-RoundRect 13 17 102 94 22; $b = New-Object System.Drawing.SolidBrush($frame); $G.FillPath($b, $head); $b.Dispose(); $head.Dispose()
    $ringPath = New-RoundRect 17.5 21.5 93 85 17; $b = New-Object System.Drawing.SolidBrush($ring); $G.FillPath($b, $ringPath); $b.Dispose(); $ringPath.Dispose()
    $screen = New-RoundRect 21 25 86 78 14; $b = New-Object System.Drawing.SolidBrush($pal.Screen); $G.FillPath($b, $screen); $b.Dispose(); $screen.Dispose()
    $fill = New-Object System.Drawing.SolidBrush($a)
    $pen = New-Pen $a 7
    switch ($Mood) {
        'ready' {
            $G.DrawLines($pen, [System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(32, 58)), (New-Object System.Drawing.PointF(41, 50)), (New-Object System.Drawing.PointF(50, 58))))
            $G.DrawLines($pen, [System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(78, 58)), (New-Object System.Drawing.PointF(87, 50)), (New-Object System.Drawing.PointF(96, 58))))
            $G.DrawArc($pen, 54, 66, 20, 14, 20, 140)
        }
        'analysing' {
            $bars = @(@(36, 74, 9, 12), @(50, 64, 9, 22), @(64, 54, 9, 32), @(78, 42, 10, 44))
            foreach ($r in $bars) { $p = New-RoundRect $r[0] $r[1] $r[2] $r[3] 1.5; $G.FillPath($fill, $p); $p.Dispose() }
        }
        'busy' {
            $pen.Width = 6; $G.DrawEllipse($pen, 36, 48, 32, 32); $G.FillEllipse($fill, 47, 59, 10, 10)
            $pen.Width = 4; $G.DrawEllipse($pen, 72, 40, 16, 16); $G.FillEllipse($fill, 77.5, 45.5, 5, 5)
        }
        'disconnected' {
            $G.DrawLines($pen, [System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(36, 50)), (New-Object System.Drawing.PointF(56, 50)), (New-Object System.Drawing.PointF(74, 76)), (New-Object System.Drawing.PointF(94, 76))))
            $G.DrawLine($pen, 64, 54, 72, 46)
        }
        'do-not-disturb' {
            $moon = New-Object System.Drawing.Drawing2D.GraphicsPath
            $moon.AddEllipse(40, 38, 48, 48)
            $cut = New-Object System.Drawing.Drawing2D.GraphicsPath; $cut.AddEllipse(56, 30, 42, 42)
            $region = New-Object System.Drawing.Region($moon); $region.Exclude($cut)
            $G.FillRegion($fill, $region); $region.Dispose(); $moon.Dispose(); $cut.Dispose()
        }
        'error' {
            $pen.Width = 6.5
            foreach ($cx in 43, 85) { $G.DrawLine($pen, ($cx - 7), 48, ($cx + 7), 62); $G.DrawLine($pen, ($cx + 7), 48, ($cx - 7), 62) }
            $G.DrawLine($pen, 57, 80, 71, 80)
        }
        'file-operation' {
            $pen.Width = 6
            $folder = New-Object System.Drawing.Drawing2D.GraphicsPath
            $folder.AddLines([System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(34, 46)), (New-Object System.Drawing.PointF(54, 46)), (New-Object System.Drawing.PointF(59, 52)), (New-Object System.Drawing.PointF(94, 52)), (New-Object System.Drawing.PointF(94, 82)), (New-Object System.Drawing.PointF(34, 82))))
            $folder.CloseFigure(); $G.DrawPath($pen, $folder); $folder.Dispose()
            $G.DrawLine($pen, 34, 60, 94, 60)
        }
        'idle' {
            $pen.Width = 5
            $G.DrawArc($pen, 34, 54, 16, 12, 10, 160); $G.DrawArc($pen, 78, 54, 16, 12, 10, 160)
            $font = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
            $G.DrawString('z', $font, $fill, 84, 28); $font.Dispose()
        }
        'loading' {
            $pen.Width = 5
            $battery = New-RoundRect 32 52 60 24 4; $G.DrawPath($pen, $battery); $battery.Dispose()
            $G.FillRectangle($fill, 94, 59, 5, 10)
            foreach ($x in 38, 52, 66) { $G.FillRectangle($fill, $x, 57, 10, 14) }
        }
        'maintenance' {
            $pen.Width = 9
            $G.DrawLine($pen, 46, 84, 74, 56)
            $head = New-Object System.Drawing.Drawing2D.GraphicsPath; $head.AddEllipse(66, 36, 28, 28)
            $notch = New-Object System.Drawing.Drawing2D.GraphicsPath; $notch.AddPolygon([System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(84, 30)), (New-Object System.Drawing.PointF(98, 30)), (New-Object System.Drawing.PointF(98, 46)), (New-Object System.Drawing.PointF(84, 50)), (New-Object System.Drawing.PointF(78, 44))))
            $region = New-Object System.Drawing.Region($head); $region.Exclude($notch)
            $G.FillRegion($fill, $region); $region.Dispose(); $head.Dispose(); $notch.Dispose()
        }
        'offline' {
            $p = New-Object System.Drawing.SolidBrush($a)
            $G.FillRectangle($p, 35, 57, 17, 7); $G.FillRectangle($p, 76, 57, 17, 7); $p.Dispose()
        }
        'scanning' {
            $pen.Width = 7; $G.DrawEllipse($pen, 38, 38, 32, 32)
            $pen.Width = 8; $G.DrawLine($pen, 67, 67, 86, 86)
        }
        'starting' { foreach ($x in 40, 64, 88) { $G.FillEllipse($fill, ($x - 6), 58, 12, 12) } }
        'stopping' { foreach ($x in 40, 64, 88) { $G.FillEllipse($fill, ($x - 6), 58, 12, 12) } }
        'syncing' {
            $pen.Width = 5.5
            $cloud = New-Object System.Drawing.Drawing2D.GraphicsPath
            $cloud.AddArc(32, 56, 22, 22, 90, 180)
            $cloud.AddArc(44, 38, 32, 32, 190, 160)
            $cloud.AddArc(72, 52, 26, 26, 280, 170)
            $cloud.CloseFigure()
            $G.DrawPath($pen, $cloud); $cloud.Dispose()
            $pen.Width = 6
            $G.DrawLine($pen, 64, 88, 64, 64); $G.DrawLine($pen, 55, 72, 64, 63); $G.DrawLine($pen, 73, 72, 64, 63)
        }
        { $_ -in 'thinking', 'updating' } {
            $pen.Width = 8; $G.DrawArc($pen, 42, 42, 44, 44, 40, 290)
            $tri = [System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(80, 34)), (New-Object System.Drawing.PointF(96, 46)), (New-Object System.Drawing.PointF(78, 52)))
            $G.FillPolygon($fill, $tri)
        }
        'typing' {
            $pen.Width = 7
            $G.DrawLines($pen, [System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(36, 50)), (New-Object System.Drawing.PointF(50, 62)), (New-Object System.Drawing.PointF(36, 74))))
            $G.DrawLine($pen, 60, 76, 90, 76)
        }
        'warning' {
            $tri = New-Object System.Drawing.Drawing2D.GraphicsPath
            $tri.AddPolygon([System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(64, 32)), (New-Object System.Drawing.PointF(98, 94)), (New-Object System.Drawing.PointF(30, 94))))
            $thin = New-Pen $a 2.5; $G.DrawPath($thin, $tri); $thin.Dispose(); $tri.Dispose()
            $p = New-RoundRect 60 54 8 22 3; $G.FillPath($fill, $p); $p.Dispose()
            $G.FillEllipse($fill, 59.5, 80, 9, 9)
        }
        'working' {
            $pen.Width = 8; $G.DrawLine($pen, 40, 88, 72, 56)
            # The hammer's head: a block across the end of the handle.
            $head = [System.Drawing.PointF[]]@((New-Object System.Drawing.PointF(65.1, 31.2)), (New-Object System.Drawing.PointF(98.8, 64.9)), (New-Object System.Drawing.PointF(88.9, 74.8)), (New-Object System.Drawing.PointF(55.2, 41.1)))
            $G.FillPolygon($fill, $head)
        }
    }
    $fill.Dispose(); $pen.Dispose()
}
function New-RobotBitmap([string]$Mood, [int]$Size) {
    $bmp = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.PixelOffsetMode = 'HighQuality'; $g.CompositingQuality = 'HighQuality'; $g.TextRenderingHint = 'AntiAliasGridFit'
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.ScaleTransform(($Size / 128.0), ($Size / 128.0))
    Draw-Robot $g $Mood
    $g.Dispose(); return $bmp
}

if ($Preview) {
    $sheet = New-Object System.Drawing.Bitmap(1320, 1150); $sg = [System.Drawing.Graphics]::FromImage($sheet); $sg.Clear((C '#35393E'))
    $i = 0; $label = New-Object System.Drawing.Font('Segoe UI', 11)
    foreach ($mood in $moods.Keys) {
        $x = ($i % 5) * 264; $y = [Math]::Floor($i / 5) * 286
        $bmp = New-RobotBitmap $mood 256; $sg.DrawImage($bmp, $x + 4, $y + 4); $bmp.Dispose()
        $sg.DrawString($mood, $label, [System.Drawing.Brushes]::White, ($x + 8), ($y + 260)); $i++
    }
    $sheet.Save($Preview); $sg.Dispose(); $sheet.Dispose()
    Write-Output "Preview written to $Preview"
    return
}

# Rewrite each .ico: its existing pictures smaller than 256, plus the new 256 x 256 PNG.
$backup = Join-Path $root ('backups\icons-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force $backup | Out-Null
foreach ($mood in $moods.Keys) {
    $path = Join-Path $iconDir "$mood.ico"
    Copy-Item -LiteralPath $path -Destination $backup
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $count = [BitConverter]::ToUInt16($bytes, 4)
    $entries = @()
    for ($k = 0; $k -lt $count; $k++) {
        $e = 6 + 16 * $k
        $w = [int]$bytes[$e]; if ($w -eq 0) { continue }   # drop an old 256 picture, if any
        $size = [BitConverter]::ToUInt32($bytes, $e + 8); $offset = [BitConverter]::ToUInt32($bytes, $e + 12)
        $data = New-Object byte[] $size; [Array]::Copy($bytes, $offset, $data, 0, $size)
        $entries += @{ Dir = $bytes[$e..($e + 7)]; Data = $data }
    }
    $bmp = New-RobotBitmap $mood 256
    $ms = New-Object System.IO.MemoryStream; $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    $entries += @{ Dir = [byte[]]@(0, 0, 0, 0, 1, 0, 32, 0); Data = $ms.ToArray() }
    $out = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($out)
    $writer.Write([uint16]0); $writer.Write([uint16]1); $writer.Write([uint16]$entries.Count)
    $offset = 6 + 16 * $entries.Count
    foreach ($entry in $entries) {
        $writer.Write([byte[]]$entry.Dir); $writer.Write([uint32]$entry.Data.Length); $writer.Write([uint32]$offset)
        $offset += $entry.Data.Length
    }
    foreach ($entry in $entries) { $writer.Write([byte[]]$entry.Data) }
    $writer.Flush(); [System.IO.File]::WriteAllBytes($path, $out.ToArray()); $writer.Dispose()
}
Write-Output "Added a 256-pixel robot to $($moods.Count) icons. The old icons are in $backup."
