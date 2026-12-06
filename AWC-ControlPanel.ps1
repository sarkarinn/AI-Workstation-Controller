# AWC control panel - Windows PowerShell 5.1 (run with -STA)
# Three tabs:
#   Wiring         plug modules into each other, unplug them, repair them, and edit what
#                  the assistant is told about each one (Set-AWCWiring.ps1 does the work)
#   Live activity  what the assistant and AWC are doing right now, colour-coded
#   Health         end-to-end checks with plain fixes (Test-AWCHealth.ps1 does the work)
# Opened from the tray: "Open control panel". Nothing heavy runs unless you press a button,
# apart from reading the activity files and asking Ollama what is loaded every two seconds.
param([ValidateSet('Wiring', 'Live', 'Toolbox', 'Health')][string]$Tab = 'Wiring')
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
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\AWCControlPanel', [ref]$created)
if (-not $created) { exit 0 }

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
    $b.FlatStyle = 'System'; $b.AccessibleDescription = $Description
    return $b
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
$wiringIntro = New-Label ('Each box is a part of AWC, and each wire means one part uses another. Click a wire to test it live, pull it out, ' +
    'or change what the assistant is told about it. A dashed wire is a link that can exist but is pulled out: drag from one box to the other (or press Plug in) to plug it in. Pairs with no wire have no sensible link. ' +
    'The model (Ollama) only thinks: it cannot reach memory, search or the VMs by itself, so Open WebUI and OpenHands call them for it and hand it the results. ' +
    'That is why the wires you can plug in start at those two apps. Wires with a padlock are built in: the apps, and Mem0''s memory search, need the model to work at all.')
$wiringIntro.ForeColor = $cMuted; $wiringIntro.MaximumSize = New-Object System.Drawing.Size(940, 0)
$wiringLayout.Controls.Add($wiringIntro, 0, 0)

$board = New-Object System.Windows.Forms.Panel
$board.Dock = 'Fill'; $board.BackColor = $cBg; $board.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 6)
$board.AccessibleName = 'Wiring board. Use the list of wires below it with the keyboard.'
[System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($board, $true, $null)
$wiringLayout.Controls.Add($board, 0, 1)

# Parts and wires. X, Y and W are fractions of the board; H is in pixels.
$wiringModel = (Get-Content -LiteralPath $wiringPath -Raw -Encoding UTF8 | ConvertFrom-Json).model
$modules = [ordered]@{
    ollama    = @{ Name = 'Ollama'; Role = "model: $wiringModel"; X = 0.0; Y = 0.45; W = 0.19; H = 60 }
    webui     = @{ Name = 'Open WebUI'; Role = 'chat (app)'; X = 0.28; Y = 0.03; W = 0.20; H = 60 }
    openhands = @{ Name = 'OpenHands'; Role = 'coding agent (app)'; X = 0.28; Y = 0.87; W = 0.20; H = 60 }
    searxng   = @{ Name = 'SearXNG'; Role = 'web search'; X = 0.77; Y = 0.0; W = 0.22; H = 56 }
    mem0      = @{ Name = 'Mem0'; Role = 'long-term memory'; X = 0.77; Y = 0.45; W = 0.22; H = 56 }
    vms       = @{ Name = 'VMs'; Role = 'Persistent VM: ...'; Role2 = 'Non-Persistent VM: ...'; X = 0.77; Y = 0.90; W = 0.22; H = 80 }
}
$wires = @(
    @{ Id = 'webui-memory'; A = 'webui'; B = 'mem0'; Fixed = $false }
    @{ Id = 'webui-search'; A = 'webui'; B = 'searxng'; Fixed = $false }
    @{ Id = 'webui-vm'; A = 'webui'; B = 'vms'; Fixed = $false }
    @{ Id = 'openhands-memory'; A = 'openhands'; B = 'mem0'; Fixed = $false }
    @{ Id = 'openhands-vm'; A = 'openhands'; B = 'vms'; Fixed = $false }
    @{ Id = 'webui-ollama'; A = 'webui'; B = 'ollama'; Fixed = $true; Title = 'Open WebUI and Ollama'
        Summary = 'Open WebUI sends your chats to the model, and the model''s answers come back to the chat.' }
    @{ Id = 'openhands-ollama'; A = 'openhands'; B = 'ollama'; Fixed = $true; Title = 'OpenHands and Ollama'
        Summary = 'OpenHands uses the model to plan and write code.' }
    @{ Id = 'mem0-ollama'; A = 'mem0'; B = 'ollama'; Fixed = $true; Title = 'Mem0 and Ollama'
        Summary = 'Mem0 uses Ollama''s small all-minilm model to find memories by meaning, not just by matching words.' }
)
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
# marked with a padlock, not a colour. A built-in wire's health comes from Ollama answering (checked
# every 5 seconds while this tab is open); a plug's comes from the wiring check.
function Get-WireLook($Wire) {
    $t = $script:wireTests[$Wire.Id]
    if ($t -and -not $t.Ok) { return @{ Color = $cRed; Width = 4; Dashed = $false; Word = 'Last test failed' } }
    if ($Wire.Fixed) {
        if ($null -eq $script:ollamaUp) { return @{ Color = $cMuted; Width = 3; Dashed = $false; Word = 'Built in (checking...)' } }
        if (-not $script:ollamaUp) { return @{ Color = $cAmber; Width = 4; Dashed = $false; Word = 'Built in, but Ollama is not answering' } }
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
[void]$lower.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 330)))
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
foreach ($c in $wiringStatus, $internetBox, $basePromptButton, $refreshWiring) { $wiringFooter.Controls.Add($c) }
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
        $text = 'Model: Ollama is not answering. Start AWC from the tray.'
        $color = $cRed
        if ($script:psTask.Status -eq 'RanToCompletion') {
            try {
                $ps = $script:psTask.Result | ConvertFrom-Json
                $m = @($ps.models) | Select-Object -First 1
                $activity = ''
                try {
                    $a = Get-Content -LiteralPath (Join-Path $runtimeDir 'Workstation-Activity.json') -Raw | ConvertFrom-Json
                    if ($a.state -and ($Now - [datetime]::Parse([string]$a.checkedAt)).TotalSeconds -lt 10) { $activity = " Now: $($a.state.ToLower())." }
                } catch { }
                if ($m) {
                    $pct = if ($m.size -gt 0) { [int](100 * $m.size_vram / $m.size) } else { 0 }
                    $until = try { ' Unloads at ' + ([datetime]::Parse([string]$m.expires_at)).ToString('HH:mm') + '.' } catch { '' }
                    $text = "Model: $($m.name) loaded, $pct% on the graphics card, context $([int]($m.context_length / 1024))K.$activity$until"
                    $color = if ($activity) { $cBlue } else { $cGreen }
                } else { $text = 'Model: not loaded (it loads on the next question, about 10 seconds).'; $color = $cMuted }
            } catch { }
        }
        $modelLine.Text = $text; $modelLine.ForeColor = $color
        $script:psTask = $null
    }
    if (-not $script:psTask -and $Now -ge $script:nextModelCheck) {
        $script:nextModelCheck = $Now.AddSeconds(2)
        $script:psTask = $script:http.GetStringAsync('http://127.0.0.1:11434/api/ps')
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
            $modules.vms.Role = 'Persistent VM: ' + $(if ($h.persistent) { 'on' } else { 'off' })
            $modules.vms.Role2 = 'Non-Persistent VM: ' + $(if ($h.'non-persistent') { 'on' } else { 'off' })
            $modules.mem0.Role = 'long-term memory: ' + $(if ($h.memory) { 'answering' } else { 'not answering' })
        } else {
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
        if (-not $script:ollamaTask) { $script:ollamaTask = $script:http.GetStringAsync('http://127.0.0.1:11434/api/version') }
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
$healthTop.Controls.Add($quickButton); $healthTop.Controls.Add($fullButton); $healthTop.Controls.Add($healthSummary)
$healthLayout.Controls.Add($healthTop, 0, 0)
$healthList = New-Object System.Windows.Forms.ListView
$healthList.View = 'Details'; $healthList.FullRowSelect = $true; $healthList.Dock = 'Fill'; $healthList.HideSelection = $false; $healthList.MultiSelect = $false
$healthList.BackColor = $cPanel; $healthList.ForeColor = $cText; $healthList.AccessibleName = 'Health checks'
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

# ---------- timer: jobs, live feed, header ----------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.add_Tick({
    try {
        $now = Get-Date
        Update-Jobs
        Read-Feeds
        if ($tabs.SelectedTab -eq $livePage -and $form.WindowState -ne 'Minimized') { Update-LiveHeader $now }
        if ($tabs.SelectedTab -eq $wiringPage -and $form.WindowState -ne 'Minimized') { Update-BoardHealth $now }
        Update-RebuildProgress $now
    } catch { }
})
$script:healthShown = $false
$tabs.add_SelectedIndexChanged({
    if ($tabs.SelectedTab -eq $healthPage -and -not $script:healthShown) { $script:healthShown = $true; Start-Health $false }
    if ($tabs.SelectedTab -eq $toolboxPage) { Show-Toolbox }
})
$form.add_Shown({
    Read-Feeds $true
    Update-WiringStatus
    switch ($Tab) { 'Live' { $tabs.SelectedTab = $livePage } 'Toolbox' { $tabs.SelectedTab = $toolboxPage } 'Health' { $tabs.SelectedTab = $healthPage } }
    $timer.Start()
})
$form.add_FormClosed({
    $timer.Stop()
    foreach ($job in $script:jobs) { Remove-Item -LiteralPath $job.Out -ErrorAction SilentlyContinue }
})
try {
    [System.Windows.Forms.Application]::Run($form)
} finally {
    $timer.Dispose(); $script:http.Dispose(); $form.Dispose()
    $mutex.ReleaseMutex(); $mutex.Dispose()
}
