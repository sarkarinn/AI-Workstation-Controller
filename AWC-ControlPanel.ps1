# AWC control panel - Windows PowerShell 5.1 (run with -STA)
# Normally loaded by the tray (AI-Workstation-Tray.ps1) into the robot's own window, as the
# tabs after Status: -HostForm and -HostTabs are that window and its tab strip. Run on its own
# (no -HostTabs), it opens its own window, which is handy for testing.
# Tabs:
#   Wiring         plug modules into each other, unplug them, repair them, and edit what
#                  the assistant is told about each one (Set-AWCWiring.ps1 does the work)
#   Live activity  what the assistant and AWC are doing right now, colour-coded
#   Health         end-to-end checks with plain fixes (Test-AWCHealth.ps1 does the work)
# Opened from the tray: "Open control panel". Nothing heavy runs unless you press a button,
# apart from reading the activity files and asking the model engine what is loaded every two seconds.
param([ValidateSet('Wiring', 'Live', 'Toolbox', 'Health')][string]$Tab = 'Wiring',
      [System.Windows.Forms.Form]$HostForm = $null, [System.Windows.Forms.TabControl]$HostTabs = $null)
$embedded = [bool]$HostTabs
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$root = $PSScriptRoot
$runtimeDir = Join-Path $root 'runtime'
$wiringScript = Join-Path $root 'Set-AWCWiring.ps1'
$healthScript = Join-Path $root 'Test-AWCHealth.ps1'
$wiringPath = Join-Path $root 'wiring.json'
$feeds = @((Join-Path $runtimeDir 'signals\activity.log'), (Join-Path $runtimeDir 'host-activity.log'))
$toolsPort = if ($env:AWC_TOOLS_PORT) { $env:AWC_TOOLS_PORT } else { '8765' }
$vmScript = Join-Path $root 'Set-AWCVM.ps1'
function Get-OutputsDir {
    $chosen = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User')
    if ($chosen) { return $chosen }
    return Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs'
}

# One instance only: a second launch brings nothing new.
if (-not $embedded) {
    $created = $false
    $mutex = New-Object System.Threading.Mutex($true, 'Local\AWCControlPanel', [ref]$created)
    if (-not $created) { exit 0 }
}

# ---------- look: the tray's charcoal theme, or the system colours in high contrast ----------
$highContrast = [System.Windows.Forms.SystemInformation]::HighContrast
if ($highContrast) {
    $cBg = [System.Drawing.SystemColors]::Window; $cPanel = [System.Drawing.SystemColors]::Control
    $cText = [System.Drawing.SystemColors]::WindowText; $cMuted = [System.Drawing.SystemColors]::GrayText
    $cGreen = $cText; $cAmber = $cText; $cRed = $cText; $cBlue = $cText
} else {
    $cBg = [System.Drawing.Color]::FromArgb(53, 57, 62); $cPanel = [System.Drawing.Color]::FromArgb(65, 70, 76)
    $cText = [System.Drawing.Color]::FromArgb(238, 240, 242); $cMuted = [System.Drawing.Color]::FromArgb(185, 192, 200)
    $cGreen = [System.Drawing.Color]::FromArgb(109, 199, 151); $cAmber = [System.Drawing.Color]::FromArgb(224, 184, 112)
    $cRed = [System.Drawing.Color]::FromArgb(236, 132, 132); $cBlue = [System.Drawing.Color]::FromArgb(130, 180, 236)
}
$font = New-Object System.Drawing.Font('Segoe UI', 10)
$fontBold = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$fontTitle = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)

function New-Label([string]$Text, $Font = $font, $Color = $cText) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text; $l.Font = $Font; $l.ForeColor = $Color; $l.AutoSize = $true
    $l.MaximumSize = New-Object System.Drawing.Size(860, 0)
    return $l
}
function New-Button([string]$Text, [string]$Description = '') {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text; $b.Font = $font; $b.AutoSize = $true; $b.Padding = New-Object System.Windows.Forms.Padding(6, 2, 6, 2)
    $b.AccessibleDescription = $Description
    if ($highContrast) { $b.FlatStyle = 'System' } else {
        # The same flat charcoal buttons as the Status tab.
        $b.FlatStyle = 'Flat'; $b.UseVisualStyleBackColor = $false
        $b.BackColor = $cPanel; $b.ForeColor = $cText
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(106, 112, 119)
        $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(78, 84, 91)
    }
    return $b
}
# Lists get dark column headers to match the rest of the window; rows draw as normal.
$cHeader = [System.Drawing.Color]::FromArgb(44, 47, 51)
function Set-ListLook([System.Windows.Forms.ListView]$List) {
    if ($highContrast) { return }
    $List.OwnerDraw = $true
    $List.add_DrawColumnHeader({
        param($s, $e)
        $brush = New-Object System.Drawing.SolidBrush($cHeader); $e.Graphics.FillRectangle($brush, $e.Bounds); $brush.Dispose()
        $pen = New-Object System.Drawing.Pen($cBg); $e.Graphics.DrawLine($pen, $e.Bounds.Right - 1, $e.Bounds.Top + 4, $e.Bounds.Right - 1, $e.Bounds.Bottom - 4); $pen.Dispose()
        $r = New-Object System.Drawing.Rectangle(($e.Bounds.X + 6), $e.Bounds.Y, ($e.Bounds.Width - 8), $e.Bounds.Height)
        [System.Windows.Forms.TextRenderer]::DrawText($e.Graphics, $e.Header.Text, $fontBold, $r, $cMuted,
            [System.Windows.Forms.TextFormatFlags]'VerticalCenter, Left, EndEllipsis')
    })
    $List.add_DrawItem({ param($s, $e) $e.DrawDefault = $true })
    $List.add_DrawSubItem({ param($s, $e) $e.DrawDefault = $true })
    # The last column fills the rest of the width, so no unpainted header is left at the right.
    $List.add_Resize({
        param($s, $e)
        $n = $s.Columns.Count; if ($n -lt 2) { return }
        $used = 0; for ($i = 0; $i -lt $n - 1; $i++) { $used += $s.Columns[$i].Width }
        $s.Columns[$n - 1].Width = [Math]::Max(120, $s.ClientSize.Width - $used)
    })
}

# ---------- background work: scripts run hidden, output goes to a temp file ----------
$script:jobs = New-Object System.Collections.ArrayList
function Start-Script([string]$Path, [string[]]$Arguments, [scriptblock]$OnDone, $Tag = $null) {
    $out = [System.IO.Path]::GetTempFileName()
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $Path + '" ' + (($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden -RedirectStandardOutput $out -PassThru
    [void]$script:jobs.Add(@{ Process = $p; Out = $out; OnDone = $OnDone; Tag = $Tag })
}
function Update-Jobs {
    foreach ($job in @($script:jobs)) {
        if (-not $job.Process.HasExited) { continue }
        $script:jobs.Remove($job)
        $text = ''
        try { $text = [System.IO.File]::ReadAllText($job.Out) } catch { }
        Remove-Item -LiteralPath $job.Out -ErrorAction SilentlyContinue
        $line = ($text -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
        $data = $null
        if ($line) { try { $data = $line | ConvertFrom-Json } catch { } }
        try { & $job.OnDone $data $job.Tag } catch { }
    }
}

# ---------- window ----------
if ($embedded) {
    $form = $HostForm; $tabs = $HostTabs
} else {
$form = New-Object System.Windows.Forms.Form
$form.Text = 'AWC control panel'
$form.Size = New-Object System.Drawing.Size(1020, 800)
$form.MinimumSize = New-Object System.Drawing.Size(760, 520)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $cBg; $form.ForeColor = $cText; $form.Font = $font
$iconPath = Join-Path $root 'icons\ready.ico'
if (Test-Path $iconPath) { $form.Icon = New-Object System.Drawing.Icon($iconPath) }
$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'; $tabs.Font = $fontBold
$form.Controls.Add($tabs)
}
function New-Page([string]$Title) {
    $page = New-Object System.Windows.Forms.TabPage($Title)
    $page.BackColor = $cBg; $page.ForeColor = $cText; $page.Font = $font
    $page.Padding = New-Object System.Windows.Forms.Padding(10)
    [void]$tabs.TabPages.Add($page)
    return $page
}

# ===================================================== Wiring =====================================================
# A board of boxes (the parts of AWC) and wires (one part using another). Drag from one box to
# another to plug a wire in; click a wire to test it, pull it out, or edit what the assistant is
# told. The list beside the details does the same from the keyboard and for screen readers.
$wiringPage = New-Page 'Wiring'
$wiringLayout = New-Object System.Windows.Forms.TableLayoutPanel
$wiringLayout.Dock = 'Fill'; $wiringLayout.ColumnCount = 1; $wiringLayout.RowCount = 4
[void]$wiringLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$wiringLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 62)))
[void]$wiringLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 38)))
[void]$wiringLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
$wiringPage.Controls.Add($wiringLayout)
$wiringIntro = New-Label ('Each box is a part of AWC and each wire means one part uses another. Click a wire to test it, pull it out or change ' +
    'what the assistant is told about it. Drag from one box to another to plug a dashed wire in. How the wiring works... explains the rest.')
$wiringIntro.ForeColor = $cMuted; $wiringIntro.MaximumSize = New-Object System.Drawing.Size(940, 0)
$wiringLayout.Controls.Add($wiringIntro, 0, 0)

$board = New-Object System.Windows.Forms.Panel
$board.Dock = 'Fill'; $board.BackColor = $cBg; $board.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 6)
$board.AccessibleName = 'Wiring board. Use the list of wires below it with the keyboard.'
[System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($board, $true, $null)
$wiringLayout.Controls.Add($board, 0, 1)

# Parts and wires come from the module files in the modules folder (see modules\README.md): each
# installed module gets a box, in its column (model, app or service), and each wire a module
# declares appears when both ends are installed. A wire with "fixed" is built in (padlock); the
# others are plugs that Set-AWCWiring.ps1 can plug in and pull out. X, Y and W are fractions of
# the board; H is in pixels.
$wiringModel = (Get-Content -LiteralPath $wiringPath -Raw -Encoding UTF8 | ConvertFrom-Json).model
$modulesDir = Join-Path $root 'modules'
$moduleScript = Join-Path $root 'Set-AWCModule.ps1'
function Read-ModuleFiles {
    $columnOrder = @{ model = 0; app = 1; service = 2 }
    $list = foreach ($file in Get-ChildItem -LiteralPath $modulesDir -Filter '*.json' -ErrorAction SilentlyContinue) {
        try { $m = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json; if ($m.id -and $m.name) { $m } } catch { }
    }
    # In each column by the "order" field, then by name, so the board keeps a familiar layout.
    @($list | Sort-Object @{ Expression = { $c = $columnOrder[[string]$_.column]; if ($null -eq $c) { 3 } else { $c } } }, @{ Expression = { if ($null -ne $_.order) { [int]$_.order } else { 99 } } }, @{ Expression = { $_.name } })
}
$script:moduleFiles = @(Read-ModuleFiles)
# Installed or not comes from runtime\modules.json (written by Set-AWCModule.ps1 -Action List).
# Until the first check, every module is drawn.
$script:moduleState = @{}
function Read-ModuleState {
    $path = Join-Path $runtimeDir 'modules.json'
    if (-not (Test-Path -LiteralPath $path)) { return }
    try { foreach ($m in (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json).modules) { $script:moduleState[[string]$m.id] = $m } } catch { }
}
Read-ModuleState
function Test-ModuleInstalled([string]$Id) {
    $s = $script:moduleState[$Id]
    return (-not $s) -or [bool]$s.installed
}
$modules = [ordered]@{}
$wires = @()
function Build-Board {
    $old = @{}; foreach ($k in $modules.Keys) { $old[$k] = $modules[$k] }
    $modules.Clear()
    $columns = @{ model = @{ X = 0.0; W = 0.19 }; app = @{ X = 0.28; W = 0.20 }; service = @{ X = 0.77; W = 0.22 } }
    foreach ($col in 'model', 'app', 'service') {
        $here = @($script:moduleFiles | Where-Object { [string]$_.column -eq $col -and $_.board -ne $false -and (Test-ModuleInstalled $_.id) })
        for ($i = 0; $i -lt $here.Count; $i++) {
            $m = $here[$i]
            $y = if ($here.Count -eq 1) { 0.45 } else { 0.9 * $i / ($here.Count - 1) }
            $role = ([string]$m.role).Replace('{model}', $wiringModel)
            $box = @{ Name = [string]$m.name; Role = $role; X = $columns[$col].X; Y = $y; W = $columns[$col].W; H = $(if ($m.role2) { 80 } else { 60 }) }
            if ($m.role2) { $box.Role2 = [string]$m.role2 }
            # Keep live text (such as the VMs being on or off) across a rebuild.
            if ($old[[string]$m.id]) { $box.Role = $old[[string]$m.id].Role; if ($m.role2) { $box.Role2 = $old[[string]$m.id].Role2 } }
            $modules[[string]$m.id] = $box
        }
    }
    $list = @()
    foreach ($m in $script:moduleFiles) {
        foreach ($w in @($m.wires)) {
            if (-not $w -or -not $w.id) { continue }
            # A wire runs from this module, or from "from" when a new module plugs itself into another.
            $a = if ($w.from) { [string]$w.from } else { [string]$m.id }
            if (-not $modules.Contains($a) -or -not $modules.Contains([string]$w.to)) { continue }
            if (@($list | Where-Object { $_.Id -eq $w.id }).Count) { continue }
            $list += @{ Id = [string]$w.id; A = $a; B = [string]$w.to; Fixed = [bool]$w.fixed
                Title = $(if ($w.title) { [string]$w.title } else { "$($modules[$a].Name) and $($modules[[string]$w.to].Name)" }); Summary = [string]$w.summary }
        }
    }
    # Plugs first, then the built-in wires, as before.
    $script:wires = @($list | Where-Object { -not $_.Fixed }) + @($list | Where-Object { $_.Fixed })
}
Build-Board
$script:plugState = @{}      # plug id -> status entry from Set-AWCWiring -Action Status
$script:wireTests = @{}      # wire id -> @{ Ok; Text; At }
$script:selectedWire = $null
$script:dragFrom = $null; $script:dragPoint = $null
$script:boardHealth = $null

function Get-BoxRect([string]$Key) {
    $m = $modules[$Key]
    $w = [Math]::Max(150, [int]($board.ClientSize.Width * $m.W))
    $x = [int]($board.ClientSize.Width * $m.X)
    if ($x + $w -gt $board.ClientSize.Width - 4) { $x = $board.ClientSize.Width - 4 - $w }
    $y = [int](($board.ClientSize.Height - $m.H) * $m.Y / 0.9)
    $y = [Math]::Max(2, [Math]::Min($y, $board.ClientSize.Height - $m.H - 2))
    return New-Object System.Drawing.Rectangle($x, $y, $w, $m.H)
}
function Get-WirePoints($Wire) {
    # From the right edge of the box further left to the left edge of the other one; wires sharing
    # an edge are spread out along it.
    $ra = Get-BoxRect $Wire.A; $rb = Get-BoxRect $Wire.B
    if ($ra.X -le $rb.X) { $left = $Wire.A; $right = $Wire.B; $rl = $ra; $rr = $rb } else { $left = $Wire.B; $right = $Wire.A; $rl = $rb; $rr = $ra }
    $fromLeft = @($wires | Where-Object { ($_.A -eq $left -and (Get-BoxRect $_.B).X -gt $rl.X) -or ($_.B -eq $left -and (Get-BoxRect $_.A).X -gt $rl.X) })
    $intoRight = @($wires | Where-Object { ($_.A -eq $right -and (Get-BoxRect $_.B).X -lt $rr.X) -or ($_.B -eq $right -and (Get-BoxRect $_.A).X -lt $rr.X) })
    $i = [array]::IndexOf(@($fromLeft | ForEach-Object { $_.Id }), $Wire.Id)
    $j = [array]::IndexOf(@($intoRight | ForEach-Object { $_.Id }), $Wire.Id)
    $p0 = New-Object System.Drawing.PointF(($rl.Right), ($rl.Y + $rl.Height * ($i + 1) / ($fromLeft.Count + 1)))
    $p3 = New-Object System.Drawing.PointF(($rr.X), ($rr.Y + $rr.Height * ($j + 1) / ($intoRight.Count + 1)))
    $dx = [Math]::Max(40, ($p3.X - $p0.X) / 2)
    $p1 = New-Object System.Drawing.PointF(($p0.X + $dx), $p0.Y)
    $p2 = New-Object System.Drawing.PointF(($p3.X - $dx), $p3.Y)
    return @($p0, $p1, $p2, $p3)
}
# Colour shows health only, the same for every wire: green working, amber needs repair, red the last
# test failed, grey not known yet, dashed pulled out. Built-in wires (which cannot be pulled out) are
# marked with a padlock, not a colour. A built-in wire's health comes from the model engine answering (checked
# every 5 seconds while this tab is open); a plug's comes from the wiring check.
function Get-WireLook($Wire) {
    $t = $script:wireTests[$Wire.Id]
    if ($t -and -not $t.Ok) { return @{ Color = $cRed; Width = 4; Dashed = $false; Word = 'Last test failed' } }
    if ($Wire.Fixed) {
        if ($null -eq $script:ollamaUp) { return @{ Color = $cMuted; Width = 3; Dashed = $false; Word = 'Built in (checking...)' } }
        if (-not $script:ollamaUp) { return @{ Color = $cAmber; Width = 4; Dashed = $false; Word = 'Built in, but the model engine is not answering' } }
        return @{ Color = $cGreen; Width = 4; Dashed = $false; Word = 'Built in, working' }
    }
    $p = $script:plugState[$Wire.Id]
    if (-not $p) { return @{ Color = $cMuted; Width = 3; Dashed = $false; Word = 'Checking...' } }
    if ($p.state -eq 'Disconnected') { return @{ Color = $cMuted; Width = 2; Dashed = $true; Word = 'Pulled out' } }
    if ($p.state -eq 'Repair') { return @{ Color = $cAmber; Width = 4; Dashed = $false; Word = 'Needs repair' } }
    return @{ Color = $cGreen; Width = 4; Dashed = $false; Word = 'Plugged in, working' }
}
function Get-BezierPoint($Pts, [double]$T) {
    $u = 1 - $T
    return New-Object System.Drawing.PointF(
        [float]($u * $u * $u * $Pts[0].X + 3 * $u * $u * $T * $Pts[1].X + 3 * $u * $T * $T * $Pts[2].X + $T * $T * $T * $Pts[3].X),
        [float]($u * $u * $u * $Pts[0].Y + 3 * $u * $u * $T * $Pts[1].Y + 3 * $u * $T * $T * $Pts[2].Y + $T * $T * $T * $Pts[3].Y))
}
function Draw-Padlock($G, [float]$X, [float]$Y) {
    # A small padlock centred on (X, Y): "built in, cannot be pulled out".
    $bg = New-Object System.Drawing.SolidBrush($cBg)
    $G.FillEllipse($bg, $X - 11, $Y - 12, 22, 24); $bg.Dispose()
    $pen = New-Object System.Drawing.Pen($cText, 2)
    $G.DrawArc($pen, $X - 4, $Y - 9, 8, 10, 180, 180)
    $G.DrawLine($pen, $X - 4, $Y - 4, $X - 4, $Y - 1); $G.DrawLine($pen, $X + 4, $Y - 4, $X + 4, $Y - 1)
    $pen.Dispose()
    $body = New-Object System.Drawing.SolidBrush($cText)
    $G.FillRectangle($body, $X - 6, $Y - 1, 12, 9); $body.Dispose()
}
function Draw-Legend($G) {
    $x = 6; $y = 6
    $mutedBrush = New-Object System.Drawing.SolidBrush($cMuted)
    $small = New-Object System.Drawing.Font('Segoe UI', 9)
    foreach ($row in @(@($cGreen, $false, 'working'), @($cAmber, $false, 'needs repair'), @($cRed, $false, 'last test failed'),
                       @($cMuted, $false, 'not known yet'), @($cMuted, $true, 'pulled out (drag to plug in)'))) {
        $pen = New-Object System.Drawing.Pen($row[0], 3); if ($row[1]) { $pen.DashStyle = 'Dash' }
        $G.DrawLine($pen, $x, ($y + 9), ($x + 26), ($y + 9)); $pen.Dispose()
        $G.DrawString($row[2], $small, $mutedBrush, ($x + 32), $y)
        $y += 18
    }
    Draw-Padlock $G ($x + 13) ($y + 9)
    $G.DrawString('built in, cannot be pulled out', $small, $mutedBrush, ($x + 32), $y)
    $mutedBrush.Dispose(); $small.Dispose()
}
function Get-WireTitle($Wire) {
    if ($Wire.Fixed) { return $Wire.Title }
    $p = $script:plugState[$Wire.Id]
    if ($p) { return "$($p.from) and $($p.to)" }
    return "$($modules[$Wire.A].Name) and $($modules[$Wire.B].Name)"
}

$board.add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'ClearTypeGridFit'
    foreach ($wire in $wires) {
        $pts = Get-WirePoints $wire
        $look = Get-WireLook $wire
        if ($script:selectedWire -eq $wire.Id) {
            $glow = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(90, $look.Color), ($look.Width + 8))
            $g.DrawBezier($glow, $pts[0], $pts[1], $pts[2], $pts[3]); $glow.Dispose()
        }
        $pen = New-Object System.Drawing.Pen($look.Color, $look.Width)
        if ($look.Dashed) { $pen.DashStyle = 'Dash' }
        $g.DrawBezier($pen, $pts[0], $pts[1], $pts[2], $pts[3]); $pen.Dispose()
        $brush = New-Object System.Drawing.SolidBrush($look.Color)
        foreach ($p in $pts[0], $pts[3]) { $g.FillEllipse($brush, $p.X - 5, $p.Y - 5, 10, 10) }
        $brush.Dispose()
        if ($wire.Fixed) { $mid = Get-BezierPoint $pts 0.5; Draw-Padlock $g $mid.X $mid.Y }
    }
    Draw-Legend $g
    $boxBrush = New-Object System.Drawing.SolidBrush($cPanel)
    $textBrush = New-Object System.Drawing.SolidBrush($cText)
    $mutedBrush = New-Object System.Drawing.SolidBrush($cMuted)
    foreach ($key in $modules.Keys) {
        $r = Get-BoxRect $key
        $m = $modules[$key]
        $g.FillRectangle($boxBrush, $r)
        $target = $script:dragFrom -and ($key -eq $script:dragFrom -or (Get-PlugTargets $script:dragFrom) -contains $key)
        $border = New-Object System.Drawing.Pen($(if ($target) { $cBlue } else { $cMuted }), $(if ($target) { 3 } else { 1 }))
        $g.DrawRectangle($border, $r); $border.Dispose()
        $g.DrawString($m.Name, $fontBold, $textBrush, ($r.X + 8), ($r.Y + 6))
        $g.DrawString($m.Role, $font, $mutedBrush, ($r.X + 8), ($r.Y + 30))
        if ($m.Role2) { $g.DrawString($m.Role2, $font, $mutedBrush, ($r.X + 8), ($r.Y + 52)) }
        if ($script:dragFrom -and -not $target) {
            $dim = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(150, $cBg)); $g.FillRectangle($dim, $r); $dim.Dispose()
        }
    }
    $boxBrush.Dispose(); $textBrush.Dispose(); $mutedBrush.Dispose()
    if ($script:dragFrom -and $script:dragPoint) {
        $r = Get-BoxRect $script:dragFrom
        $pen = New-Object System.Drawing.Pen($cBlue, 3); $pen.DashStyle = 'Dot'
        $g.DrawLine($pen, ($r.X + $r.Width / 2), ($r.Y + $r.Height / 2), $script:dragPoint.X, $script:dragPoint.Y); $pen.Dispose()
    }
})
$board.add_Resize({ $board.Invalidate() })

function Find-BoxAt($Point) {
    foreach ($key in $modules.Keys) { if ((Get-BoxRect $key).Contains($Point)) { return $key } }
    return $null
}
function Find-WireAt($Point) {
    $best = $null; $bestDist = 9.0
    foreach ($wire in $wires) {
        $pts = Get-WirePoints $wire
        for ($k = 0; $k -le 40; $k++) {
            $t = $k / 40; $u = 1 - $t
            $x = $u * $u * $u * $pts[0].X + 3 * $u * $u * $t * $pts[1].X + 3 * $u * $t * $t * $pts[2].X + $t * $t * $t * $pts[3].X
            $y = $u * $u * $u * $pts[0].Y + 3 * $u * $u * $t * $pts[1].Y + 3 * $u * $t * $t * $pts[2].Y + $t * $t * $t * $pts[3].Y
            $d = [Math]::Sqrt(($x - $Point.X) * ($x - $Point.X) + ($y - $Point.Y) * ($y - $Point.Y))
            if ($d -lt $bestDist) { $bestDist = $d; $best = $wire.Id }
        }
    }
    return $best
}
$board.add_MouseDown({
    param($s, $e)
    $wireId = Find-WireAt $e.Location
    if ($wireId) { Select-Wire $wireId; return }
    $box = Find-BoxAt $e.Location
    if ($box -and @(Get-PlugTargets $box).Count) { $script:dragFrom = $box; $script:dragPoint = $e.Location; $board.Capture = $true; $board.Invalidate() }
})
$board.add_MouseMove({
    param($s, $e)
    if ($script:dragFrom) { $script:dragPoint = $e.Location; $board.Invalidate(); return }
    $board.Cursor = if ((Find-WireAt $e.Location) -or (Find-BoxAt $e.Location)) { [System.Windows.Forms.Cursors]::Hand } else { [System.Windows.Forms.Cursors]::Default }
})
$board.add_MouseUp({
    param($s, $e)
    if (-not $script:dragFrom) { return }
    $from = $script:dragFrom
    $to = Find-BoxAt $e.Location
    $script:dragFrom = $null; $script:dragPoint = $null; $board.Capture = $false; $board.Invalidate()
    if ($to -and $to -ne $from) { Connect-Boxes $from $to }
})

# Only the links in $wires exist. While dragging, the boxes that can take a wire from the box
# being dragged are highlighted and the rest are dimmed; dropping anywhere else does nothing.
function Get-PlugTargets([string]$From) {
    @($wires | Where-Object { -not $_.Fixed -and ($_.A -eq $From -or $_.B -eq $From) } | ForEach-Object { if ($_.A -eq $From) { $_.B } else { $_.A } })
}
function Connect-Boxes([string]$From, [string]$To) {
    $wire = $wires | Where-Object { -not $_.Fixed -and (($_.A -eq $From -and $_.B -eq $To) -or ($_.A -eq $To -and $_.B -eq $From)) } | Select-Object -First 1
    if (-not $wire) { return }
    Select-Wire $wire.Id
    $p = $script:plugState[$wire.Id]
    if ($p -and $p.connected) { return }
    Invoke-PlugToggle $wire.Id
}
# ---------- below the board: the list of wires (keyboard and screen readers) and the selected wire ----------
$lower = New-Object System.Windows.Forms.TableLayoutPanel
$lower.Dock = 'Fill'; $lower.ColumnCount = 2; $lower.RowCount = 1
[void]$lower.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 400)))
[void]$lower.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
$wiringLayout.Controls.Add($lower, 0, 2)
$wireList = New-Object System.Windows.Forms.ListBox
$wireList.Dock = 'Fill'; $wireList.BackColor = $cPanel; $wireList.ForeColor = $cText; $wireList.BorderStyle = 'None'
$wireList.IntegralHeight = $false; $wireList.AccessibleName = 'Wires'
$lower.Controls.Add($wireList, 0, 0)
$details = New-Object System.Windows.Forms.FlowLayoutPanel
$details.Dock = 'Fill'; $details.FlowDirection = 'TopDown'; $details.WrapContents = $false; $details.AutoScroll = $true
$details.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
$lower.Controls.Add($details, 1, 0)
$wireTitle = New-Label 'Click a wire, or choose one in the list.' $fontTitle $cText
$wireState = New-Label '' $fontBold $cMuted
$wireSummary = New-Label '' $font $cMuted; $wireSummary.MaximumSize = New-Object System.Drawing.Size(570, 0)
$wireProblem = New-Label '' $font $cAmber; $wireProblem.MaximumSize = New-Object System.Drawing.Size(570, 0)
$wireButtons = New-Object System.Windows.Forms.FlowLayoutPanel
$wireButtons.AutoSize = $true; $wireButtons.WrapContents = $true; $wireButtons.MaximumSize = New-Object System.Drawing.Size(580, 0)
$testButton = New-Button 'Test this wire' 'Test the selected wire live, from inside the app'
$toggleButton = New-Button 'Pull out' 'Pull the selected wire out, or plug it back in'
$editButton = New-Button 'What the assistant is told...' 'Edit what the assistant is told about this wire'
$repairButton = New-Button 'Repair' 'Push the wiring again'
foreach ($b in $testButton, $toggleButton, $editButton, $repairButton) { $b.Enabled = $false; [void]$wireButtons.Controls.Add($b) }
$wireTest = New-Label '' $font $cText; $wireTest.MaximumSize = New-Object System.Drawing.Size(570, 0)
foreach ($c in $wireTitle, $wireState, $wireSummary, $wireProblem, $wireButtons, $wireTest) { $details.Controls.Add($c) }

$wiringFooter = New-Object System.Windows.Forms.FlowLayoutPanel
$wiringFooter.AutoSize = $true; $wiringFooter.Dock = 'Fill'
$wiringStatus = New-Label 'Checking the wires...' $fontBold $cMuted
$internetBox = New-Object System.Windows.Forms.CheckBox
$internetBox.Text = 'Let tasks switch the Non-Persistent VM''s internet on for themselves'
$internetBox.AutoSize = $true; $internetBox.ForeColor = $cText
$basePromptButton = New-Button 'Base instructions...' 'Edit the instructions the assistant always gets'
$refreshWiring = New-Button 'Check again' 'Check every wire again'
$wiringHelp = New-Button 'How the wiring works...' 'Explain the boxes, wires and padlocks'
$wiringHelp.add_Click({
    [void][System.Windows.Forms.MessageBox]::Show($form, ('A dashed wire is a link that can exist but is pulled out: drag from one box to the other, or choose it and press Plug in. ' +
        'Pairs with no wire have no sensible link.' + "`r`n`r`n" +
        'The model (llama.cpp) only thinks: it cannot reach memory, search or the VMs by itself, so Open WebUI and OpenHands call them for it and hand it the results. ' +
        'That is why the wires you can plug in start at those two apps.' + "`r`n`r`n" +
        'Wires with a padlock are built in: the apps, and Mem0''s memory search, need the model to work at all.' + "`r`n`r`n" +
        'Colours show health only: green working, amber needs repair, red last test failed, grey not known yet.'), 'How the wiring works')
})
foreach ($c in $internetBox, $wiringStatus) { $c.Margin = New-Object System.Windows.Forms.Padding(12, 8, 3, 3) }
foreach ($c in $refreshWiring, $basePromptButton, $wiringHelp, $internetBox, $wiringStatus) { $wiringFooter.Controls.Add($c) }
$wiringLayout.Controls.Add($wiringFooter, 0, 3)
$script:wiringBusy = $false
$script:suppressInternetEvent = $false
$script:suppressListEvent = $false

function Update-WireList {
    $script:suppressListEvent = $true
    $wireList.BeginUpdate(); $wireList.Items.Clear()
    foreach ($wire in $wires) { [void]$wireList.Items.Add("$(Get-WireTitle $wire): $((Get-WireLook $wire).Word)") }
    if ($script:selectedWire) { $wireList.SelectedIndex = [array]::IndexOf(@($wires | ForEach-Object { $_.Id }), $script:selectedWire) }
    $wireList.EndUpdate()
    $script:suppressListEvent = $false
}
$wireList.add_SelectedIndexChanged({
    if ($script:suppressListEvent -or $wireList.SelectedIndex -lt 0) { return }
    Select-Wire $wires[$wireList.SelectedIndex].Id
})
function Select-Wire([string]$Id) {
    $script:selectedWire = $Id
    Show-WireDetails
    Update-WireList
    $board.Invalidate()
}
function Show-WireDetails {
    $wire = $wires | Where-Object { $_.Id -eq $script:selectedWire } | Select-Object -First 1
    if (-not $wire) { return }
    $look = Get-WireLook $wire
    $p = $script:plugState[$wire.Id]
    $wireTitle.Text = Get-WireTitle $wire
    $wireState.Text = $look.Word; $wireState.ForeColor = $look.Color
    $wireSummary.Text = if ($wire.Fixed) { $wire.Summary } elseif ($p) { $p.summary } else { '' }
    $problemText = if ($p) { (@($p.problems) + @($p.notes)) -join ' ' } else { '' }
    $wireProblem.Text = $problemText; $wireProblem.Visible = [bool]$problemText
    $wireProblem.ForeColor = if ($p -and @($p.problems).Count) { $cAmber } else { $cMuted }
    $t = $script:wireTests[$wire.Id]
    $wireTest.Text = if ($t) { "Last test, $($t.At):`n$($t.Text)" } else { 'Not tested yet. Test this wire checks it live, from inside the app.' }
    $wireTest.ForeColor = if (-not $t) { $cMuted } elseif ($t.Ok) { $cGreen } else { $cAmber }
    $busy = $script:wiringBusy
    $testButton.Enabled = -not $busy
    $toggleButton.Visible = -not $wire.Fixed; $editButton.Visible = -not $wire.Fixed
    $toggleButton.Enabled = -not $busy -and [bool]$p; $editButton.Enabled = -not $busy
    $toggleButton.Text = if ($p -and -not $p.connected) { 'Plug in' } else { 'Pull out' }
    $repairButton.Visible = $p -and $p.state -eq 'Repair'; $repairButton.Enabled = -not $busy
}

# Long text goes to the wiring script in a file, never on the command line.
function Save-TempText([string]$Text) {
    $f = [System.IO.Path]::GetTempFileName()
    [System.IO.File]::WriteAllText($f, $Text, (New-Object System.Text.UTF8Encoding($false)))
    return $f
}
function Read-WiringFile { Get-Content -LiteralPath $wiringPath -Raw -Encoding UTF8 | ConvertFrom-Json }
function Set-WiringBusy([bool]$Busy, [string]$Text = '') {
    $script:wiringBusy = $Busy
    $basePromptButton.Enabled = -not $Busy; $refreshWiring.Enabled = -not $Busy; $internetBox.Enabled = -not $Busy
    if ($Text) { $wiringStatus.Text = $Text; $wiringStatus.ForeColor = $cMuted }
    Show-WireDetails
}
function Show-WiringStatus($Data) {
    if (-not $Data -or -not $Data.plugs) {
        $wiringStatus.Text = 'Could not read the wiring. Is Docker Desktop running? See the Health tab.'
        $wiringStatus.ForeColor = $cRed
        return
    }
    $bad = 0
    foreach ($p in $Data.plugs) { $script:plugState[$p.id] = $p; if ($p.state -eq 'Repair') { $bad++ } }
    $script:suppressInternetEvent = $true
    $internetBox.Checked = [bool]$Data.allow_internet_for_tasks
    $script:suppressInternetEvent = $false
    $wiringStatus.Text = if ($bad) { "$bad wire(s) need repair. Checked $(Get-Date -Format 'HH:mm:ss')." } else { "All wires are as you set them. Checked $(Get-Date -Format 'HH:mm:ss')." }
    $wiringStatus.ForeColor = if ($bad) { $cAmber } else { $cGreen }
    Update-WireList; Show-WireDetails; $board.Invalidate()
}
function Update-WiringStatus {
    if ($script:wiringBusy) { return }
    Set-WiringBusy $true 'Checking the wires...'
    Start-Script $wiringScript @('-Action', 'Status', '-Json') { param($data) Set-WiringBusy $false; Show-WiringStatus $data }
}
function Invoke-WiringAction([string[]]$Arguments, [string]$Message) {
    if ($script:wiringBusy) { return }
    Set-WiringBusy $true ($Message + ' Open WebUI may restart, which takes about 30 seconds.')
    Start-Script $wiringScript ($Arguments + @('-Json')) {
        param($data)
        $script:wiringBusy = $false
        if ($data -and $data.ok -eq $false) {
            [System.Windows.Forms.MessageBox]::Show("That did not work: $($data.error)", 'AWC wiring') | Out-Null
        }
        Update-WiringStatus
    }
}
function Invoke-PlugToggle([string]$Id) {
    $w = Read-WiringFile
    $p = $w.plugs.$Id
    if ($p.connected) {
        $answer = [System.Windows.Forms.MessageBox]::Show("Pull out the wire between $($p.from) and $($p.to)? $($p.from) will no longer use it, and its instructions and starter prompts are removed. You can plug it in again at any time.", 'Pull out', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
        $script:wireTests.Remove($Id)
        Invoke-WiringAction @('-Action', 'Disconnect', '-Plug', $Id) "Pulling out $($p.title)..."
    } else {
        $answer = [System.Windows.Forms.MessageBox]::Show("Plug $($p.from) into $($p.to)? $($p.summary)", 'Plug in', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
        $script:wireTests.Remove($Id)
        Invoke-WiringAction @('-Action', 'Connect', '-Plug', $Id) "Plugging in $($p.title)..."
    }
}
function Invoke-WireTest([string]$Id) {
    if ($script:wiringBusy) { return }
    Set-WiringBusy $true 'Testing the wire...'
    $wireTest.Text = 'Testing from inside the app...'; $wireTest.ForeColor = $cMuted
    Start-Script $wiringScript @('-Action', 'Test', '-Plug', $Id, '-Json') {
        param($data, $tag)
        $script:wiringBusy = $false
        if ($data -and $data.steps) {
            $lines = foreach ($s in $data.steps) { "$(if ($s.ok) { 'OK' } else { 'Failed' }): $($s.name). $($s.detail)" }
            if ($data.note) { $lines = @($lines) + @($data.note) }
            $script:wireTests[$tag] = @{ Ok = [bool]$data.ok; Text = (@($lines) -join "`n"); At = (Get-Date -Format 'HH:mm:ss') }
        } else {
            $err = if ($data -and $data.error) { $data.error } else { 'The test could not run. Is Docker Desktop running?' }
            $script:wireTests[$tag] = @{ Ok = $false; Text = $err; At = (Get-Date -Format 'HH:mm:ss') }
        }
        Set-WiringBusy $false
        $wiringStatus.Text = "Tested $(Get-Date -Format 'HH:mm:ss')."; $wiringStatus.ForeColor = $cMuted
        Update-WireList; Show-WireDetails; $board.Invalidate()
    } $Id
}
$testButton.add_Click({ if ($script:selectedWire) { Invoke-WireTest $script:selectedWire } })
$toggleButton.add_Click({ if ($script:selectedWire) { Invoke-PlugToggle $script:selectedWire } })
$editButton.add_Click({ if ($script:selectedWire) { Edit-PlugInstructions $script:selectedWire } })
$repairButton.add_Click({ Invoke-WiringAction @('-Action', 'Repair') 'Repairing the wiring...' })

function Show-TextEditor([string]$Title, [string]$Help, [string]$Text, [string]$SaveText = 'Save and push to the assistant', [bool]$Monospace = $false) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title; $dlg.Size = New-Object System.Drawing.Size(760, 520); $dlg.StartPosition = 'CenterParent'
    $dlg.BackColor = $cBg; $dlg.ForeColor = $cText; $dlg.Font = $font
    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'; $layout.RowCount = 3; $layout.Padding = New-Object System.Windows.Forms.Padding(10)
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    # Not "$help": PowerShell names ignore case, so that would overwrite the [string] $Help parameter.
    $helpLabel = New-Label $Help $font $cMuted
    $helpLabel.MaximumSize = New-Object System.Drawing.Size(720, 0)
    $box = New-Object System.Windows.Forms.TextBox
    $box.Multiline = $true; $box.ScrollBars = 'Vertical'; $box.Dock = 'Fill'; $box.Text = $Text; $box.AcceptsReturn = $true
    $box.Font = if ($Monospace) { New-Object System.Drawing.Font('Consolas', 10) } else { New-Object System.Drawing.Font('Segoe UI', 11) }; $box.AccessibleName = $Title; $box.WordWrap = -not $Monospace; if ($Monospace) { $box.ScrollBars = 'Both' }
    $row = New-Object System.Windows.Forms.FlowLayoutPanel
    $row.AutoSize = $true; $row.FlowDirection = 'RightToLeft'; $row.Dock = 'Fill'
    $save = New-Button $SaveText; $save.DialogResult = 'OK'
    $cancel = New-Button 'Cancel'; $cancel.DialogResult = 'Cancel'
    $row.Controls.Add($save); $row.Controls.Add($cancel)
    $layout.Controls.Add($helpLabel, 0, 0); $layout.Controls.Add($box, 0, 1); $layout.Controls.Add($row, 0, 2)
    $dlg.Controls.Add($layout); $dlg.CancelButton = $cancel
    $result = $dlg.ShowDialog($form)
    $newText = $box.Text
    $dlg.Dispose()
    if ($result -eq 'OK') { return $newText } else { return $null }
}
function Edit-PlugInstructions([string]$Id) {
    $w = Read-WiringFile
    $p = $w.plugs.$Id
    $text = Show-TextEditor "What the assistant is told: $($p.from) and $($p.to)" ('This text is added to the assistant''s instructions while this plug is connected. ' +
        'Say when to use it and how, in plain words. Tool names (such as run_in_vm) must match exactly.') $p.instructions
    if ($null -ne $text -and $text -ne $p.instructions) {
        Invoke-WiringAction @('-Action', 'SetInstructions', '-Plug', $Id, '-TextFile', (Save-TempText $text)) 'Saving the new instructions...'
    }
}
$basePromptButton.add_Click({
    $w = Read-WiringFile
    $text = Show-TextEditor 'Base instructions for the assistant' 'The assistant always gets these, before the instructions of each connected plug.' $w.base_prompt
    if ($null -ne $text -and $text -ne $w.base_prompt) { Invoke-WiringAction @('-Action', 'SetBasePrompt', '-TextFile', (Save-TempText $text)) 'Saving the base instructions...' }
})
$refreshWiring.add_Click({ Update-WiringStatus })
$internetBox.add_CheckedChanged({
    if ($script:suppressInternetEvent) { return }
    Invoke-WiringAction @('-Action', 'SetInternetForTasks', '-Enabled', $(if ($internetBox.Checked) { 'true' } else { 'false' })) 'Saving...'
})

# ===================================================== Live activity =====================================================
$livePage = New-Page 'Live activity'
$liveLayout = New-Object System.Windows.Forms.TableLayoutPanel
$liveLayout.Dock = 'Fill'; $liveLayout.RowCount = 4; $liveLayout.ColumnCount = 1
[void]$liveLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$liveLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$liveLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
[void]$liveLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
$livePage.Controls.Add($liveLayout)
$modelLine = New-Label 'Model: checking...' $fontBold $cText
$vmLine = New-Label 'VMs: checking...' $font $cMuted
$liveLayout.Controls.Add($modelLine, 0, 0); $liveLayout.Controls.Add($vmLine, 0, 1)
$feedList = New-Object System.Windows.Forms.ListView
$feedList.View = 'Details'; $feedList.FullRowSelect = $true; $feedList.Dock = 'Fill'; $feedList.HideSelection = $false
$feedList.BackColor = $cPanel; $feedList.ForeColor = $cText; $feedList.Font = $font; $feedList.AccessibleName = 'Live activity'
Set-ListLook $feedList
foreach ($col in @(@('Time', 80), @('From', 100), @('Part', 140), @('What happened', 200), @('Details', 420))) { [void]$feedList.Columns.Add($col[0], $col[1]) }
$liveLayout.Controls.Add($feedList, 0, 2)
$liveButtons = New-Object System.Windows.Forms.FlowLayoutPanel
$liveButtons.AutoSize = $true
$clearFeed = New-Button 'Clear this view'
$legend = New-Label '   Blue: working   Green: done   Amber: needs attention   Red: failed' $font $cMuted
$liveButtons.Controls.Add($clearFeed); $liveButtons.Controls.Add($legend)
# Where finished files go: shown here with Open and Change..., and nowhere else to set.
$outputsRow = New-Object System.Windows.Forms.FlowLayoutPanel
$outputsRow.AutoSize = $true; $outputsRow.WrapContents = $true; $outputsRow.MaximumSize = New-Object System.Drawing.Size(960, 0)
$outputsLabel = New-Label ("Finished files go to: " + (Get-OutputsDir)) $font $cText
$outputsLabel.Margin = New-Object System.Windows.Forms.Padding(3, 8, 3, 3)
$openOutputs = New-Button 'Open' 'Open the AWC Outputs folder'
$changeOutputs = New-Button 'Change...' 'Choose a different folder for finished files'
$outputsRow.Controls.Add($outputsLabel); $outputsRow.Controls.Add($openOutputs); $outputsRow.Controls.Add($changeOutputs)
$liveButtons.FlowDirection = 'TopDown'; $liveButtons.Controls.Add($outputsRow)
$liveLayout.Controls.Add($liveButtons, 0, 3)
$openOutputs.add_Click({ $dir = Get-OutputsDir; [System.IO.Directory]::CreateDirectory($dir) | Out-Null; Start-Process explorer.exe -ArgumentList ('"' + $dir + '"') })
$changeOutputs.add_Click({
    $picker = New-Object System.Windows.Forms.FolderBrowserDialog
    $picker.Description = 'Choose the folder where AWC puts finished files (videos, audio, reports, documents). It is the only Windows folder the VMs can see, so pick one that holds nothing private.'
    $picker.SelectedPath = Get-OutputsDir
    $picker.ShowNewFolderButton = $true
    if ($picker.ShowDialog($form) -ne 'OK') { $picker.Dispose(); return }
    $new = $picker.SelectedPath; $picker.Dispose()
    if ($new -eq (Get-OutputsDir)) { return }
    $answer = [System.Windows.Forms.MessageBox]::Show("Finished files will go to:`n$new`n`nFiles already in the old folder stay where they are. Both VMs restart to use the new folder, so a task running in a VM right now would stop. The Persistent VM keeps its own files.", 'Change the AWC Outputs folder', 'OKCancel', 'Question')
    if ($answer -ne 'OK') { return }
    $changeOutputs.Enabled = $false
    $outputsLabel.Text = "Moving finished files to: $new ..."
    Start-Script $vmScript @('-Action', 'SetOutputs', '-Destination', $new) {
        param($data)
        $changeOutputs.Enabled = $true
        if ($data -and $data.ok) { $outputsLabel.Text = "Finished files go to: $($data.outputs)" }
        else {
            $outputsLabel.Text = "Finished files go to: " + (Get-OutputsDir)
            $why = if ($data -and $data.error) { $data.error } else { 'Is Docker Desktop running?' }
            [System.Windows.Forms.MessageBox]::Show("The folder was not changed: $why", 'AWC Outputs') | Out-Null
        }
    }
})
$clearFeed.add_Click({ $feedList.Items.Clear() })
$partNames = @{ 'vm-persistent' = 'Persistent VM'; 'vm-non-persistent' = 'Non-Persistent VM'; 'memory' = 'Memory'; 'internet' = 'Internet'; 'model' = 'Model'; 'wiring' = 'Wiring'; 'outputs' = 'AWC Outputs' }
$script:feedPositions = @{}
function Add-FeedItem($Entry) {
    $when = try { ([datetime]::Parse([string]$Entry.at)).ToString('HH:mm:ss') } catch { '' }
    $part = if ($partNames.ContainsKey([string]$Entry.module)) { $partNames[[string]$Entry.module] } else { [string]$Entry.module }
    $item = New-Object System.Windows.Forms.ListViewItem($when)
    foreach ($v in @([string]$Entry.source, $part, [string]$Entry.action, (([string]$Entry.detail) -replace '\s+', ' '))) { [void]$item.SubItems.Add($v) }
    $item.ForeColor = switch ([string]$Entry.level) { 'working' { $cBlue } 'done' { $cGreen } 'warning' { $cAmber } 'error' { $cRed } default { $cText } }
    $item.ToolTipText = [string]$Entry.detail
    [void]$feedList.Items.Insert(0, $item)
    while ($feedList.Items.Count -gt 500) { $feedList.Items.RemoveAt($feedList.Items.Count - 1) }
}
function Read-Feeds([bool]$Initial = $false) {
    $new = New-Object System.Collections.ArrayList
    foreach ($path in $feeds) {
        if (-not [System.IO.File]::Exists($path)) { continue }
        $stream = $null
        try {
            $stream = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
            $pos = if ($script:feedPositions.ContainsKey($path)) { $script:feedPositions[$path] } else { [Math]::Max(0L, $stream.Length - 65536) }
            if ($stream.Length -lt $pos) { $pos = 0L }
            if ($stream.Length -eq $pos) { continue }
            [void]$stream.Seek($pos, 'Begin')
            $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
            $text = $reader.ReadToEnd()
            $end = $text.LastIndexOf("`n")
            if ($end -lt 0) { continue }
            $script:feedPositions[$path] = $pos + [System.Text.Encoding]::UTF8.GetByteCount($text.Substring(0, $end + 1))
            foreach ($line in $text.Substring(0, $end).Split("`n")) {
                if ($line.TrimStart().StartsWith('{')) { try { [void]$new.Add(($line | ConvertFrom-Json)) } catch { } }
            }
        } catch { } finally { if ($stream) { $stream.Dispose() } }
    }
    $sorted = @($new | Sort-Object { [string]$_.at })
    if ($Initial -and $sorted.Count -gt 200) { $sorted = $sorted[-200..-1] }
    foreach ($e in $sorted) { Add-FeedItem $e }
}
$script:http = $null
Add-Type -AssemblyName System.Net.Http
$script:http = New-Object System.Net.Http.HttpClient
$script:http.Timeout = [TimeSpan]::FromSeconds(3)
$script:psTask = $null; $script:healthTask = $null
$script:nextModelCheck = [datetime]::MinValue; $script:nextVmCheck = [datetime]::MinValue
function Update-LiveHeader([datetime]$Now) {
    if ($script:psTask -and $script:psTask.IsCompleted) {
        $text = 'Model: the model engine (llama.cpp) is not answering. Start AWC from the tray.'
        $color = $cRed
        if ($script:psTask.Status -eq 'RanToCompletion') {
            try {
                $ps = $script:psTask.Result | ConvertFrom-Json
                $m = @($ps.running) | Where-Object { $_.model -ne 'all-minilm:22m' } | Select-Object -First 1
                $activity = ''
                try {
                    $a = Get-Content -LiteralPath (Join-Path $runtimeDir 'Workstation-Activity.json') -Raw | ConvertFrom-Json
                    if ($a.state -and ($Now - [datetime]::Parse([string]$a.checkedAt)).TotalSeconds -lt 10) { $activity = " Now: $($a.state.ToLower())." }
                } catch { }
                if ($m -and $m.state -ne 'ready') {
                    $text = "Model: $($m.model) is $($m.state).$activity"; $color = $cMuted
                } elseif ($m) {
                    $until = if ($m.ttl) { " Frees the graphics card after $([int]($m.ttl / 60)) idle minutes." } else { '' }
                    $text = "Model: $($m.model) loaded on the graphics card, context 32K.$activity$until"
                    $color = if ($activity) { $cBlue } else { $cGreen }
                } else { $text = 'Model: not loaded (it loads on the next question, about 10 seconds).'; $color = $cMuted }
            } catch { }
        }
        $modelLine.Text = $text; $modelLine.ForeColor = $color
        $script:psTask = $null
    }
    if (-not $script:psTask -and $Now -ge $script:nextModelCheck) {
        $script:nextModelCheck = $Now.AddSeconds(2)
        $script:psTask = $script:http.GetStringAsync('http://127.0.0.1:11435/running')
    }
    if ($script:healthTask -and $script:healthTask.IsCompleted) {
        $text = 'VMs: the AWC tool server is not answering.'
        if ($script:healthTask.Status -eq 'RanToCompletion') {
            try {
                $h = $script:healthTask.Result | ConvertFrom-Json
                $text = 'Persistent VM: ' + $(if ($h.persistent) { 'on' } else { 'off' }) + '.   Non-Persistent VM: ' + $(if ($h.'non-persistent') { 'on' } else { 'off' }) + '.   Memory: ' + $(if ($h.memory) { 'answering' } else { 'not answering' }) + '.'
            } catch { }
        }
        $vmLine.Text = $text
        $script:healthTask = $null
    }
    if (-not $script:healthTask -and $Now -ge $script:nextVmCheck) {
        $script:nextVmCheck = $Now.AddSeconds(5)
        $script:healthTask = $script:http.GetStringAsync("http://127.0.0.1:$toolsPort/health")
    }
}

# The VMs and Mem0 boxes on the wiring board show whether they are on, every five seconds.
$script:boardTask = $null; $script:nextBoardCheck = [datetime]::MinValue
$script:ollamaTask = $null; $script:ollamaUp = $null
function Update-BoardHealth([datetime]$Now) {
    if ($script:boardTask -and $script:boardTask.IsCompleted) {
        $h = $null
        if ($script:boardTask.Status -eq 'RanToCompletion') { try { $h = $script:boardTask.Result | ConvertFrom-Json } catch { } }
        if ($h) {
            if ($modules.Contains('vms')) {
                $modules.vms.Role = 'Persistent VM: ' + $(if ($h.persistent) { 'on' } else { 'off' })
                $modules.vms.Role2 = 'Non-Persistent VM: ' + $(if ($h.'non-persistent') { 'on' } else { 'off' })
            }
            if ($modules.Contains('mem0')) { $modules.mem0.Role = 'long-term memory: ' + $(if ($h.memory) { 'answering' } else { 'not answering' }) }
        } elseif ($modules.Contains('vms')) {
            $modules.vms.Role = 'AWC tool server is not answering'; $modules.vms.Role2 = ''
        }
        $script:boardTask = $null
        $board.Invalidate()
    }
    if ($script:ollamaTask -and $script:ollamaTask.IsCompleted) {
        $up = $script:ollamaTask.Status -eq 'RanToCompletion'
        if ($up -ne $script:ollamaUp) { $script:ollamaUp = $up; Update-WireList; Show-WireDetails; $board.Invalidate() }
        $script:ollamaTask = $null
    }
    if (-not $script:boardTask -and $Now -ge $script:nextBoardCheck) {
        if (-not $script:ollamaTask) { $script:ollamaTask = $script:http.GetStringAsync('http://127.0.0.1:11435/health') }
        $script:nextBoardCheck = $Now.AddSeconds(5)
        $script:boardTask = $script:http.GetStringAsync("http://127.0.0.1:$toolsPort/health")
    }
}

# ===================================================== Toolbox =====================================================
# The programs in both VMs, from the user's list (stack\vm\toolbox.txt). Edit the list here, then
# Rebuild builds the VM image again from it (Set-AWCVM.ps1 -Action Rebuild) and recreates the VMs.
$toolboxPath = Join-Path $root 'stack\vm\toolbox.txt'
$buildLogPath = Join-Path $runtimeDir 'vm-build.log'
$toolboxPage = New-Page 'Toolbox'
$toolboxLayout = New-Object System.Windows.Forms.TableLayoutPanel
$toolboxLayout.Dock = 'Fill'; $toolboxLayout.RowCount = 4; $toolboxLayout.ColumnCount = 1
[void]$toolboxLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$toolboxLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
[void]$toolboxLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$toolboxLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
$toolboxPage.Controls.Add($toolboxLayout)
$toolboxIntro = New-Label ('The programs in both VMs. This list is yours: add the programs that make the VMs more useful (open source and easy ' +
    'for the assistant to drive works best), remove the ones you do not want, then press Rebuild the VMs.') $font $cMuted
$toolboxIntro.MaximumSize = New-Object System.Drawing.Size(940, 0)
$toolboxLayout.Controls.Add($toolboxIntro, 0, 0)
$toolboxList = New-Object System.Windows.Forms.ListView
$toolboxList.View = 'Details'; $toolboxList.FullRowSelect = $true; $toolboxList.Dock = 'Fill'; $toolboxList.HideSelection = $false
$toolboxList.BackColor = $cPanel; $toolboxList.ForeColor = $cText; $toolboxList.AccessibleName = 'Programs in the VMs'
Set-ListLook $toolboxList
# Group names are rows of their own (bold): ListView group headers ignore the theme colours.
$fontGroup = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
foreach ($col in @(@('Program', 210), @('Kind', 130), @('What it is for', 600))) { [void]$toolboxList.Columns.Add($col[0], $col[1]) }
$toolboxLayout.Controls.Add($toolboxList, 0, 1)
$toolboxState = New-Label '' $font $cMuted
$toolboxState.MaximumSize = New-Object System.Drawing.Size(940, 0)
$toolboxLayout.Controls.Add($toolboxState, 0, 2)
$toolboxRow = New-Object System.Windows.Forms.FlowLayoutPanel
$toolboxRow.AutoSize = $true; $toolboxRow.Dock = 'Fill'
$editToolbox = New-Button 'Edit the list...' 'Add or remove programs in the VM toolbox'
$rebuildButton = New-Button 'Rebuild the VMs' 'Builds the VMs again from the list; takes several minutes'
$addHelp = New-Button 'How to add a program' 'Explains the line format of the toolbox list'
$toolboxRow.Controls.Add($editToolbox); $toolboxRow.Controls.Add($rebuildButton); $toolboxRow.Controls.Add($addHelp)
$toolboxLayout.Controls.Add($toolboxRow, 0, 3)

$kindNames = @{ apt = 'Linux program'; pip = 'Python library'; core = 'Part of the VM' }
function Show-Toolbox {
    $toolboxList.BeginUpdate()
    $toolboxList.Items.Clear()
    $count = 0
    try { $lines = [System.IO.File]::ReadAllLines($toolboxPath) } catch { $lines = @() }
    foreach ($line in $lines) {
        if ($line.StartsWith('## ')) {
            $head = New-Object System.Windows.Forms.ListViewItem($line.Substring(3).Trim())
            $head.Font = $fontGroup; $head.ForeColor = $cBlue
            [void]$toolboxList.Items.Add($head); continue
        }
        if ($line.TrimStart().StartsWith('#') -or -not $line.Trim()) { continue }
        $parts = $line.Trim() -split '\s+', 3
        if ($parts.Count -lt 2 -or -not $kindNames.ContainsKey($parts[0])) { continue }
        $item = New-Object System.Windows.Forms.ListViewItem($parts[1])
        [void]$item.SubItems.Add($kindNames[$parts[0]])
        [void]$item.SubItems.Add($(if ($parts.Count -gt 2) { $parts[2] } else { '' }))
        if ($parts[0] -eq 'core') { $item.ForeColor = $cMuted }
        [void]$toolboxList.Items.Add($item); $count++
    }
    $toolboxList.EndUpdate()
    if (-not $script:rebuilding) { Update-ToolboxState $count }
}
function Update-ToolboxState([int]$Count = 0) {
    # Is the list newer than the VM image? Then the VMs do not have the changes yet.
    $built = $null
    $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $created = & docker image inspect -f '{{.Created}}' awc-vm:1.0 2>$null; if ($LASTEXITCODE -eq 0 -and $created) { $built = [datetime]::Parse(($created | Select-Object -First 1)) } } catch { } finally { $ErrorActionPreference = $previous }
    $changed = (Get-Item -LiteralPath $toolboxPath).LastWriteTime
    if (-not $built) { $toolboxState.Text = "$Count programs. The VM image could not be checked (is Docker Desktop running?)."; $toolboxState.ForeColor = $cMuted }
    elseif ($changed -gt $built.AddMinutes(1)) { $toolboxState.Text = "$Count programs. The list has changed since the VMs were built: press Rebuild the VMs to add the changes."; $toolboxState.ForeColor = $cAmber }
    else { $toolboxState.Text = "$Count programs. The VMs were built from this list on $($built.ToString('d MMMM, HH:mm'))."; $toolboxState.ForeColor = $cGreen }
}
$editToolbox.add_Click({
    $text = [System.IO.File]::ReadAllText($toolboxPath)
    $new = Show-TextEditor 'VM toolbox list' ('One program per line: apt (a Linux program, its Debian package name) or pip (a Python library), the name, then what it is for. ' +
        'Lines starting with # are notes, "## " starts a group. Saving does not change the VMs until you press Rebuild the VMs.') $text 'Save the list' $true
    if ($null -ne $new -and $new -ne $text) {
        [System.IO.File]::WriteAllText($toolboxPath, ($new -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
        Show-Toolbox
    }
})
$addHelp.add_Click({
    [System.Windows.Forms.MessageBox]::Show(('To add a program, press Edit the list... and add a line under the right group, for example:' + "`n`n" +
        'apt   inkscape   Inkscape: vector drawings and SVG' + "`n" + 'pip   pymupdf    fast PDF reading in Python' + "`n`n" +
        'apt is for Linux programs: find the package name at packages.debian.org (the "bookworm" release). pip is for Python libraries from pypi.org. ' +
        'Programs with windows run on a virtual screen, so the assistant drives them by command. Then press Rebuild the VMs.'), 'Adding a program') | Out-Null
})
$script:rebuilding = $false
$script:rebuildStarted = $null
$rebuildButton.add_Click({
    $answer = [System.Windows.Forms.MessageBox]::Show(('Build the VMs again from the list? This downloads the programs and takes several minutes (longer for big additions). ' +
        'You can keep using everything else. Both VMs restart at the end; the Persistent VM keeps its files, the Non-Persistent VM starts empty.'), 'Rebuild the VMs', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    $script:rebuilding = $true; $script:rebuildStarted = Get-Date
    $rebuildButton.Enabled = $false; $editToolbox.Enabled = $false
    $toolboxState.Text = 'Rebuilding the VMs...'; $toolboxState.ForeColor = $cBlue
    Start-Script $vmScript @('-Action', 'Rebuild') {
        param($data)
        $script:rebuilding = $false
        $rebuildButton.Enabled = $true; $editToolbox.Enabled = $true
        if ($data -and $data.ok) {
            Show-Toolbox
            $toolboxState.Text = "Rebuilt in $($data.minutes) min. The VM image is now $($data.size_gb) GB. " + $toolboxState.Text
        } else {
            $why = if ($data -and $data.error) { $data.error } else { 'Is Docker Desktop running?' }
            $toolboxState.Text = "The rebuild did not finish. The VMs still have the old programs. $why"; $toolboxState.ForeColor = $cRed
        }
    }
})
function Update-RebuildProgress([datetime]$Now) {
    if (-not $script:rebuilding) { return }
    $step = ''
    try {
        $tail = Get-Content -LiteralPath $buildLogPath -Tail 40 -ErrorAction Stop
        $last = $tail | Where-Object { $_ -match '^#\d+ \[' } | Select-Object -Last 1
        if ($last) { $step = ' Now: ' + (($last -replace '^#\d+ ', '') -replace '\s+', ' ').Substring(0, [Math]::Min(110, (($last -replace '^#\d+ ', '') -replace '\s+', ' ').Length)) }
    } catch { }
    $toolboxState.Text = "Rebuilding the VMs, $([int]($Now - $script:rebuildStarted).TotalMinutes) min so far.$step"
}


$healthPage = New-Page 'Health'
$healthLayout = New-Object System.Windows.Forms.TableLayoutPanel
$healthLayout.Dock = 'Fill'; $healthLayout.RowCount = 4; $healthLayout.ColumnCount = 1
[void]$healthLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$healthLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
[void]$healthLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$healthLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
$healthPage.Controls.Add($healthLayout)
$healthTop = New-Object System.Windows.Forms.FlowLayoutPanel
$healthTop.AutoSize = $true
$quickButton = New-Button 'Run the checks' 'Checks every part of AWC in a few seconds'
$fullButton = New-Button 'Full test: the model uses a tool (about 30 s)' 'Asks the model to use the memory tool end to end'
$healthSummary = New-Label 'Press Run the checks.' $fontBold $cMuted
$healthSummary.Margin = New-Object System.Windows.Forms.Padding(12, 9, 3, 3)
$healthTop.Controls.Add($quickButton); $healthTop.Controls.Add($fullButton); $healthTop.Controls.Add($healthSummary)
$healthLayout.Controls.Add($healthTop, 0, 0)
$healthList = New-Object System.Windows.Forms.ListView
$healthList.View = 'Details'; $healthList.FullRowSelect = $true; $healthList.Dock = 'Fill'; $healthList.HideSelection = $false; $healthList.MultiSelect = $false
$healthList.BackColor = $cPanel; $healthList.ForeColor = $cText; $healthList.AccessibleName = 'Health checks'
Set-ListLook $healthList
foreach ($col in @(@('Result', 80), @('Area', 100), @('Check', 230), @('What was found', 520))) { [void]$healthList.Columns.Add($col[0], $col[1]) }
$healthLayout.Controls.Add($healthList, 0, 1)
$fixText = New-Label 'Select a row to see how to fix it.' $font $cMuted
$fixText.MaximumSize = New-Object System.Drawing.Size(900, 0)
$healthLayout.Controls.Add($fixText, 0, 2)
$fixButton = New-Button 'Fix it' 'Run the automatic fix for the selected check'
$fixButton.Enabled = $false
$healthLayout.Controls.Add($fixButton, 0, 3)
$script:healthBusy = $false
function Show-Health($Data) {
    $script:healthBusy = $false
    $quickButton.Enabled = $true; $fullButton.Enabled = $true
    $healthList.Items.Clear()
    if (-not $Data) { $healthSummary.Text = 'The checks could not run.'; $healthSummary.ForeColor = $cRed; return }
    $words = @{ ok = 'OK'; info = 'Note'; warn = 'Look'; fail = 'Problem'; skip = 'Skipped' }
    foreach ($c in $Data.checks) {
        $item = New-Object System.Windows.Forms.ListViewItem($words[[string]$c.status])
        foreach ($v in @([string]$c.area, [string]$c.name, [string]$c.detail)) { [void]$item.SubItems.Add($v) }
        $item.ForeColor = switch ([string]$c.status) { 'ok' { $cGreen } 'warn' { $cAmber } 'fail' { $cRed } default { $cMuted } }
        $item.Tag = $c
        [void]$healthList.Items.Add($item)
    }
    $healthSummary.Text = "$($Data.summary)  ($(Get-Date -Format 'HH:mm:ss'))"
    $healthSummary.ForeColor = if ($Data.failures) { $cRed } elseif ($Data.warnings) { $cAmber } else { $cGreen }
    $first = @($healthList.Items) | Where-Object { $_.Tag.status -eq 'fail' } | Select-Object -First 1
    if ($first) { $first.Selected = $true; $first.EnsureVisible() }
}
function Start-Health([bool]$Full) {
    if ($script:healthBusy) { return }
    $script:healthBusy = $true
    $quickButton.Enabled = $false; $fullButton.Enabled = $false; $fixButton.Enabled = $false
    $healthSummary.Text = if ($Full) { 'Running the full test (the model is answering a question)...' } else { 'Checking...' }
    $healthSummary.ForeColor = $cMuted
    $arguments = @('-Json'); if ($Full) { $arguments += '-Full' }
    Start-Script $healthScript $arguments { param($data) Show-Health $data }
}
$quickButton.add_Click({ Start-Health $false })
$fullButton.add_Click({ Start-Health $true })
$healthList.add_SelectedIndexChanged({
    $sel = @($healthList.SelectedItems) | Select-Object -First 1
    if (-not $sel) { $fixText.Text = 'Select a row to see how to fix it.'; $fixButton.Enabled = $false; return }
    $c = $sel.Tag
    $fixText.Text = "$($c.name): $($c.detail)" + $(if ($c.fix) { "  How to fix: $($c.fix)" } else { "" })
    $fixButton.Enabled = [bool]$c.fixId -and -not $script:healthBusy
    $fixButton.Tag = $c.fixId
})
$fixButton.add_Click({
    $id = [string]$fixButton.Tag
    if (-not $id) { return }
    $fixButton.Enabled = $false
    $healthSummary.Text = 'Fixing...'; $healthSummary.ForeColor = $cMuted
    Start-Script $healthScript @('-Fix', $id, '-Json') {
        param($data)
        if ($data.output) { $fixText.Text = $data.output }
        Start-Health $false
    }
})

# ---------- Toolbox: add a program without editing the list ----------
# Type a program name or what it should do, pick a result, press Add. The search covers every
# Debian package the VMs can install, and pypi.org for a Python library of exactly that name.
$addProgram = New-Button 'Add a program...' 'Search for a program by name and add it to the list'
$toolboxRow.Controls.Add($addProgram); $toolboxRow.Controls.SetChildIndex($addProgram, 0)
$addProgram.add_Click({
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Add a program to the VMs'; $dlg.StartPosition = 'CenterParent'
    $dlg.Size = New-Object System.Drawing.Size(860, 560); $dlg.MinimumSize = New-Object System.Drawing.Size(600, 400)
    $dlg.BackColor = $cBg; $dlg.ForeColor = $cText; $dlg.Font = $font; $dlg.ShowInTaskbar = $false
    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'; $layout.ColumnCount = 1; $layout.RowCount = 5; $layout.Padding = New-Object System.Windows.Forms.Padding(10)
    foreach ($style in 'AutoSize', 'AutoSize', 'Percent', 'AutoSize', 'AutoSize') {
        if ($style -eq 'Percent') { [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100))) } else { [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize'))) }
    }
    $dlg.Controls.Add($layout)
    $layout.Controls.Add((New-Label 'Type the name of a program, or a few words about what it does (for example: inkscape, or video editor), then press Search.' $font $cMuted), 0, 0)
    $searchRow = New-Object System.Windows.Forms.FlowLayoutPanel; $searchRow.AutoSize = $true; $searchRow.Dock = 'Fill'
    $box = New-Object System.Windows.Forms.TextBox
    $box.Width = 420; $box.BackColor = $cPanel; $box.ForeColor = $cText; $box.BorderStyle = 'FixedSingle'; $box.AccessibleName = 'Program to search for'
    $box.Margin = New-Object System.Windows.Forms.Padding(3, 6, 3, 3)
    $go = New-Button 'Search' 'Search the programs the VMs can install'
    $searchRow.Controls.Add($box); $searchRow.Controls.Add($go)
    $layout.Controls.Add($searchRow, 0, 1)
    $results = New-Object System.Windows.Forms.ListView
    $results.View = 'Details'; $results.FullRowSelect = $true; $results.Dock = 'Fill'; $results.HideSelection = $false; $results.MultiSelect = $false
    $results.BackColor = $cPanel; $results.ForeColor = $cText; $results.AccessibleName = 'Programs found'
    Set-ListLook $results
    foreach ($col in @(@('Program', 220), @('Kind', 120), @('What it is', 460))) { [void]$results.Columns.Add($col[0], $col[1]) }
    $layout.Controls.Add($results, 0, 2)
    $state = New-Label '' $font $cMuted
    $layout.Controls.Add($state, 0, 3)
    $buttons = New-Object System.Windows.Forms.FlowLayoutPanel; $buttons.AutoSize = $true; $buttons.Dock = 'Fill'
    $add = New-Button 'Add to the list' 'Add the selected program to the VM toolbox list'
    $add.Enabled = $false
    $close = New-Button 'Close' ''
    $buttons.Controls.Add($add); $buttons.Controls.Add($close)
    $layout.Controls.Add($buttons, 0, 4)
    $dlg.AcceptButton = $go; $dlg.CancelButton = $close
    $script:programDialogAdded = 0
    $go.add_Click({
        if (-not $box.Text.Trim()) { return }
        $go.Enabled = $false; $add.Enabled = $false; $results.Items.Clear()
        $state.Text = 'Searching... The first search fetches the list of programs, which takes about half a minute.'; $state.ForeColor = $cBlue
        Start-Script $vmScript @('-Action', 'FindProgram', '-Query', $box.Text.Trim()) {
            param($data)
            $go.Enabled = $true
            if (-not $data -or -not $data.ok) {
                $state.Text = "The search did not work. $(if ($data.error) { $data.error } else { 'Is Docker Desktop running?' })"; $state.ForeColor = $cRed; return
            }
            $results.BeginUpdate()
            foreach ($r in @($data.results)) {
                $item = New-Object System.Windows.Forms.ListViewItem([string]$r.name)
                [void]$item.SubItems.Add($(if ($r.kind -eq 'pip') { 'Python library' } else { 'Linux program' }))
                [void]$item.SubItems.Add($(if ($r.listed) { '(already on the list) ' } else { '' }) + [string]$r.about)
                if ($r.listed) { $item.ForeColor = $cMuted }
                $item.Tag = $r
                [void]$results.Items.Add($item)
            }
            $results.EndUpdate()
            $n = @($data.results).Count
            $state.Text = if ($n) { "$n found, best matches first. Pick one and press Add to the list." } else { 'Nothing found. Try another name, or fewer words.' }
            $state.ForeColor = $cMuted
            if ($n) { $results.Items[0].Selected = $true; $results.Focus() }
        }
    })
    $results.add_SelectedIndexChanged({
        $sel = @($results.SelectedItems) | Select-Object -First 1
        $add.Enabled = [bool]$sel -and -not $sel.Tag.listed
    })
    $add.add_Click({
        $sel = @($results.SelectedItems) | Select-Object -First 1
        if (-not $sel) { return }
        $r = $sel.Tag
        $add.Enabled = $false
        # The row travels as the job's tag: this click handler has returned by the time the job ends.
        Start-Script $vmScript @('-Action', 'AddProgram', '-Kind', [string]$r.kind, '-Name', [string]$r.name, '-About', [string]$r.about) {
            param($data, $sel)
            if ($data -and $data.ok) {
                $script:programDialogAdded++
                $sel.ForeColor = $cMuted; $sel.Tag.listed = $true
                $sel.SubItems[2].Text = '(added) ' + $sel.SubItems[2].Text
                $state.Text = "Added $($sel.Text). Add more, or close this window and press Rebuild the VMs to install them."; $state.ForeColor = $cGreen
            } else {
                $state.Text = "Not added. $(if ($data.error) { $data.error })"; $state.ForeColor = $cRed
            }
        } $sel
    })
    $close.add_Click({ $dlg.Close() })
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
    if ($script:programDialogAdded) { Show-Toolbox }
})

# ===================================================== Modules =====================================================
# Every part of AWC, from the module files in the modules folder: what it does, whether it is
# installed and running, and an Install button. A new module file appears here, and on the
# Wiring board once installed, without any change to this window.
$modulesPage = New-Page 'Modules'
$modulesLayout = New-Object System.Windows.Forms.TableLayoutPanel
$modulesLayout.Dock = 'Fill'; $modulesLayout.ColumnCount = 1; $modulesLayout.RowCount = 5
foreach ($style in 'AutoSize', 'Percent', 'AutoSize', 'AutoSize', 'AutoSize') {
    if ($style -eq 'Percent') { [void]$modulesLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100))) } else { [void]$modulesLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize'))) }
}
$modulesPage.Controls.Add($modulesLayout)
$modulesIntro = New-Label ('The parts of AWC. Each one describes itself in a file in the modules folder, so a new part appears here by itself. ' +
    'Install adds a part to this PC; the Wiring board then shows it with its wires.') $font $cMuted
$modulesIntro.MaximumSize = New-Object System.Drawing.Size(940, 0)
$modulesLayout.Controls.Add($modulesIntro, 0, 0)
$moduleList = New-Object System.Windows.Forms.ListView
$moduleList.View = 'Details'; $moduleList.FullRowSelect = $true; $moduleList.Dock = 'Fill'; $moduleList.HideSelection = $false; $moduleList.MultiSelect = $false
$moduleList.BackColor = $cPanel; $moduleList.ForeColor = $cText; $moduleList.AccessibleName = 'AWC modules'
Set-ListLook $moduleList
foreach ($col in @(@('Module', 150), @('What it does', 430), @('State', 130), @('Size', 230))) { [void]$moduleList.Columns.Add($col[0], $col[1]) }
$modulesLayout.Controls.Add($moduleList, 0, 1)
$moduleAbout = New-Label 'Select a module to see more.' $font $cText
$moduleAbout.MaximumSize = New-Object System.Drawing.Size(940, 0)
$moduleAbout.Margin = New-Object System.Windows.Forms.Padding(3, 8, 3, 4)
$modulesLayout.Controls.Add($moduleAbout, 0, 2)
$moduleStatus = New-Label 'Checking what is installed...' $fontBold $cMuted
$moduleStatus.MaximumSize = New-Object System.Drawing.Size(940, 0)
$modulesLayout.Controls.Add($moduleStatus, 0, 3)
$moduleRow = New-Object System.Windows.Forms.FlowLayoutPanel
$moduleRow.AutoSize = $true; $moduleRow.Dock = 'Fill'
$installModule = New-Button 'Install' 'Install the selected module on this PC'
$openModule = New-Button 'Open' 'Open the selected module''s page'
$checkModules = New-Button 'Check again' 'Check which modules are installed and running'
$moduleHelp = New-Button 'How to add a module' 'Explains the module file'
foreach ($b in $installModule, $openModule) { $b.Enabled = $false }
foreach ($b in $installModule, $openModule, $checkModules, $moduleHelp) { $moduleRow.Controls.Add($b) }
$modulesLayout.Controls.Add($moduleRow, 0, 4)
$installLogPath = Join-Path $runtimeDir 'module-install.log'
$script:moduleChecking = $false
$script:installing = $null

function Get-ModuleStateWord($File) {
    $s = $script:moduleState[[string]$File.id]
    if (-not $s) { return @('checking...', $cMuted) }
    if (-not $s.installed) { return @('not installed', $cMuted) }
    if ($s.running -eq $true) { return @('running', $cGreen) }
    if ($s.running -eq $false) { return @('installed, off', $cAmber) }
    return @('installed', $cGreen)
}
function Show-Modules {
    $selected = if ($moduleList.SelectedItems.Count) { $moduleList.SelectedItems[0].Tag.id } else { $null }
    $moduleList.BeginUpdate(); $moduleList.Items.Clear()
    foreach ($m in $script:moduleFiles) {
        $item = New-Object System.Windows.Forms.ListViewItem([string]$m.name)
        $word = Get-ModuleStateWord $m
        [void]$item.SubItems.Add(([string]$m.role).Replace('{model}', $wiringModel))
        [void]$item.SubItems.Add($word[0])
        [void]$item.SubItems.Add([string]$m.size)
        $item.UseItemStyleForSubItems = $false
        $item.SubItems[2].ForeColor = $word[1]
        $item.Tag = $m
        [void]$moduleList.Items.Add($item)
        if ($m.id -eq $selected) { $item.Selected = $true }
    }
    $moduleList.EndUpdate()
    Update-ModuleButtons
}
function Update-ModuleButtons {
    $sel = @($moduleList.SelectedItems) | Select-Object -First 1
    if (-not $sel) { $installModule.Enabled = $false; $openModule.Enabled = $false; return }
    $m = $sel.Tag; $s = $script:moduleState[[string]$m.id]
    $installModule.Enabled = (-not $script:installing) -and $s -and -not $s.installed -and $m.install.how
    $installModule.Text = if ($m.install.how -eq 'link') { 'Download...' } else { 'Install' }
    $openModule.Enabled = [bool]$m.open -and $s -and $s.running
    $text = [string]$m.about
    if ($s -and $s.detail) { $text += "  ($($s.detail))" }
    if ($m.core) { $text += '  This is a core part: AWC needs it.' }
    if ($s -and -not $s.installed -and $m.after_install) { $text += "  After installing: $($m.after_install)" }
    $moduleAbout.Text = $text
}
function Start-ModuleCheck {
    if ($script:moduleChecking) { return }
    $script:moduleChecking = $true
    $checkModules.Enabled = $false
    if (-not $script:installing) { $moduleStatus.Text = 'Checking what is installed...'; $moduleStatus.ForeColor = $cMuted }
    Start-Script $moduleScript @('-Action', 'List', '-Json') {
        param($data)
        $script:moduleChecking = $false
        $checkModules.Enabled = $true
        if (-not $data) { if (-not $script:installing) { $moduleStatus.Text = 'The check did not run.'; $moduleStatus.ForeColor = $cRed }; return }
        $script:moduleFiles = @(Read-ModuleFiles)
        $script:moduleState = @{}
        foreach ($m in $data.modules) { $script:moduleState[[string]$m.id] = $m }
        $count = @($data.modules | Where-Object { $_.installed }).Count
        if (-not $script:installing) {
            $moduleStatus.Text = "$count of $(@($data.modules).Count) modules installed. Checked $(Get-Date -Format 'HH:mm:ss')."
            $moduleStatus.ForeColor = if ($data.docker) { $cMuted } else { $cAmber }
            if (-not $data.docker) { $moduleStatus.Text += ' Docker Desktop is not running, so the Docker modules could not be checked.' }
        }
        Show-Modules
        $before = ($wires | ForEach-Object { $_.Id }) -join ','
        Build-Board
        if ((($wires | ForEach-Object { $_.Id }) -join ',') -ne $before) { Update-WireList }
        $board.Invalidate()
    }
}
$moduleList.add_SelectedIndexChanged({ Update-ModuleButtons })
$checkModules.add_Click({ Start-ModuleCheck })
$openModule.add_Click({
    $sel = @($moduleList.SelectedItems) | Select-Object -First 1
    if ($sel -and $sel.Tag.open) { Start-Process ([string]$sel.Tag.open) }
})
$installModule.add_Click({
    $sel = @($moduleList.SelectedItems) | Select-Object -First 1
    if (-not $sel) { return }
    $m = $sel.Tag
    if ($m.install.how -ne 'link') {
        $answer = [System.Windows.Forms.MessageBox]::Show($form, ("Install $($m.name)? It downloads $($m.size) and can take several minutes. " +
            'You can keep using everything else meanwhile.'), "Install $($m.name)", 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
    }
    $script:installing = @{ Id = [string]$m.id; Name = [string]$m.name; Started = Get-Date }
    Update-ModuleButtons
    $moduleStatus.Text = "Installing $($m.name)..."; $moduleStatus.ForeColor = $cBlue
    Start-Script $moduleScript @('-Action', 'Install', '-Id', [string]$m.id, '-Json') {
        param($data)
        $name = $script:installing.Name
        $script:installing = $null
        if ($data -and $data.ok) { $moduleStatus.Text = [string]$data.text; $moduleStatus.ForeColor = $cGreen }
        else { $moduleStatus.Text = "$name was not installed. $(if ($data.error) { $data.error } else { 'See runtime\module-install.log.' })"; $moduleStatus.ForeColor = $cRed }
        Start-ModuleCheck
    }
})
function Update-InstallProgress([datetime]$Now) {
    if (-not $script:installing) { return }
    $last = ''
    try { $last = (Get-Content -LiteralPath $installLogPath -Tail 1 -ErrorAction Stop) -replace '^\[[\d:]+\]\s*', '' } catch { }
    if ($last.Length -gt 120) { $last = $last.Substring(0, 120) + '...' }
    $moduleStatus.Text = "Installing $($script:installing.Name), $([int]($Now - $script:installing.Started).TotalMinutes) min so far. $last"
}
$moduleHelp.add_Click({
    [void][System.Windows.Forms.MessageBox]::Show($form, ('A module is one file in the modules folder (for example modules\searxng.json). It says what the part is, ' +
        'how to install it (a Docker Compose service, a script, or a download page), how to tell it is installed and running, and which wires it has to other parts. ' +
        "`n`nCopy a module file that is close to what you want, change it, and press Check again: the new part appears in this list, and on the Wiring board once it is installed. " +
        'modules\README.md explains every field.'), 'How to add a module')
})

# ===================================================== Work orders =====================================================
# Claude's small jobs for the local model: brief, exact prompt, fill gauge, result and scorecard (its own file).
. (Join-Path $root 'AWC-WorkOrders.ps1')

# ---------- timer: jobs, live feed, header ----------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.add_Tick({
    try {
        $now = Get-Date
        Update-Jobs
        if (-not $form.Visible) { return }
        Read-Feeds
        if ($tabs.SelectedTab -eq $livePage -and $form.WindowState -ne 'Minimized') { Update-LiveHeader $now }
        if ($tabs.SelectedTab -eq $wiringPage -and $form.WindowState -ne 'Minimized') { Update-BoardHealth $now }
        Update-RebuildProgress $now
        Update-InstallProgress $now
    } catch { }
})
$script:healthShown = $false
$tabs.add_SelectedIndexChanged({
    if ($tabs.SelectedTab -eq $healthPage -and -not $script:healthShown) { $script:healthShown = $true; Start-Health $false }
    if ($tabs.SelectedTab -eq $toolboxPage) { Show-Toolbox }
    if ($tabs.SelectedTab -eq $modulesPage) { Show-Modules }
})
function Select-AWCPanelTab([string]$Name) {
    switch ($Name) { 'Wiring' { $tabs.SelectedTab = $wiringPage } 'Live' { $tabs.SelectedTab = $livePage } 'Toolbox' { $tabs.SelectedTab = $toolboxPage } 'Health' { $tabs.SelectedTab = $healthPage } 'Modules' { $tabs.SelectedTab = $modulesPage } 'WorkOrders' { $tabs.SelectedTab = $woPage } }
}
$script:panelStarted = $false
function Start-AWCPanel {
    # First time the window is shown: read the feeds and the wiring, then keep them fresh.
    if ($script:panelStarted) { return }
    $script:panelStarted = $true
    Read-Feeds $true
    Update-WiringStatus
    Start-ModuleCheck
    $timer.Start()
}
function Stop-AWCPanel {
    $timer.Stop()
    foreach ($job in $script:jobs) { Remove-Item -LiteralPath $job.Out -ErrorAction SilentlyContinue }
    $timer.Dispose(); $script:http.Dispose()
    if ($woTimer) { $woTimer.Stop(); $woTimer.Dispose() }
}
if ($embedded) { return }
$form.add_Shown({ Start-AWCPanel; Select-AWCPanelTab $Tab })
$form.add_FormClosed({ Stop-AWCPanel })
try {
    [System.Windows.Forms.Application]::Run($form)
} finally {
    $form.Dispose()
    $mutex.ReleaseMutex(); $mutex.Dispose()
}