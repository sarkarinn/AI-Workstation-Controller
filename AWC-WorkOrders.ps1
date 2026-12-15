# AWC control panel: the Work orders tab. Dot-sourced by AWC-ControlPanel.ps1 after its other tabs, so it uses that
# window's look and helpers (New-Page, New-Label, New-Button, Set-ListLook, $form, $tabs, $root, colours and fonts).
#
# The planning AI plans a small job (a work order), the local model builds it, a check decides, and the planning AI
# reviews the small change before the owner approves it. This tab shows all of it, for any project (Godot or not):
#   - a scorecard over every order
#   - the brief each project gives the model, to scroll and search
#   - exactly what the model was given for an order, with a fill gauge worked out BEFORE the order runs
#   - the result beside the order: the proposed change, the check's output, every step, and pass / retried / sent back
#   - finished orders, archived by month (runtime\workorders\archive\<yyyy-MM>\<id>) and still counted in the scorecard
# Nothing here contacts the planning AI: "Copy for AI" copies a short report for the owner to paste into its chat.
# harness\workorder.py does the work; this tab only reads its files in runtime\workorders and starts it on request.
# The project an order works on is only read: approving records the owner's yes, and applying a change to the
# project is a separate step that the planning AI does after showing the owner the exact files.

$woDir = Join-Path $runtimeDir 'workorders'
$woScript = Join-Path $root 'harness\workorder.py'
$script:woOrders = @()
$script:woRunning = $null          # @{ Process; Out; Id }
$script:woView = 'order'
$script:woLastSearch = -1
$script:woNextRead = [datetime]::MinValue
$script:woShownDir = ''            # the folder of the order the text box last showed
$woArchiveDir = Join-Path $woDir 'archive'

function Get-WoPython {
    foreach ($name in 'python', 'py') { $c = Get-Command $name -ErrorAction SilentlyContinue; if ($c) { return $c.Source } }
    return $null
}
function Read-WoJson([string]$Path) {
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    try { return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return $null }
}
function Read-WoText([string]$Path) {
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    try { return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) } catch { return $null }
}
function Format-WoK([double]$Tokens) { return ('{0:0.#}K' -f ($Tokens / 1000)) }
function Get-WoTime($Text) {
    # A saved UTC time as local time ($null if there is none).
    if (-not $Text) { return $null }
    try { return [datetime]::Parse([string]$Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch { return $null }
}
function Format-WoTime($Time) { if ($Time) { return $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }; return '' }
function Get-WoCreated($O) {
    $t = Get-WoTime $O.order.created
    if ($t) { return $t }
    return [System.IO.Directory]::GetCreationTime($O.dir)
}

$woPage = New-Page 'Work orders'
$woLayout = New-Object System.Windows.Forms.TableLayoutPanel
$woLayout.Dock = 'Fill'; $woLayout.ColumnCount = 1; $woLayout.RowCount = 7
foreach ($style in 'AutoSize', 'Percent40', 'AutoSize', 'AutoSize', 'AutoSize', 'Percent60', 'AutoSize') {
    if ($style -like 'Percent*') { [void]$woLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', [int]$style.Substring(7)))) }
    else { [void]$woLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize'))) }
}
$woPage.Controls.Add($woLayout)
$woPage.AutoScrollMinSize = New-Object System.Drawing.Size(0, 640)    # a small window scrolls instead of squeezing the list and the text

# Row 0: the scorecard, a summary of every order
$woScore = New-Label 'Scorecard: no work orders yet.' $fontBold $cText
$woScore.MaximumSize = New-Object System.Drawing.Size(960, 0)
$woScore.AccessibleName = 'Scorecard'
$woLayout.Controls.Add($woScore, 0, 0)

# Row 1: the orders
$woList = New-Object System.Windows.Forms.ListView
$woList.View = 'Details'; $woList.FullRowSelect = $true; $woList.Dock = 'Fill'; $woList.HideSelection = $false; $woList.MultiSelect = $false
$woList.BackColor = $cPanel; $woList.ForeColor = $cText; $woList.AccessibleName = 'Work orders'
$woList.ShowItemToolTips = $true    # the full job title, when the column is too narrow for it
Set-ListLook $woList
foreach ($col in @(@('Order', 120), @('Project', 72), @('Job', 104), @('Written', 115), @('Fill', 80), @('Result', 178), @('Tries', 56), @('Finished', 115), @('Your review', 120))) { [void]$woList.Columns.Add($col[0], $col[1]) }
$woLayout.Controls.Add($woList, 0, 1)

# Row 2: the fill gauge for the selected order
$woGaugePanel = New-Object System.Windows.Forms.FlowLayoutPanel
$woGaugePanel.AutoSize = $true; $woGaugePanel.Dock = 'Fill'; $woGaugePanel.FlowDirection = 'TopDown'; $woGaugePanel.WrapContents = $false
$woGauge = New-Object System.Windows.Forms.Panel
$woGauge.Size = New-Object System.Drawing.Size(940, 22); $woGauge.BackColor = $cPanel
$woGauge.AccessibleName = 'Fill gauge'
# Each part of the gauge: its colour and what it is, for the legend and the tooltips.
$woParts = @{
    'Rules'               = @([System.Drawing.Color]::FromArgb(0, 150, 136), 'The general working rules every model gets.')
    'Tool descriptions'   = @([System.Drawing.Color]::FromArgb(149, 117, 205), "What the model's tools do.")
    'Brief'               = @([System.Drawing.Color]::FromArgb(66, 133, 244), 'The project brief every order starts with.')
    'The job'             = @([System.Drawing.Color]::FromArgb(245, 124, 0), "This order's task, the files it may change and its limits.")
    'Files to read first' = @([System.Drawing.Color]::FromArgb(216, 67, 121), 'The project files pasted in, so the model starts with them.')
}
function Get-WoPart([string]$Name) {
    if ($woParts.ContainsKey($Name)) { return $woParts[$Name] }
    return @([System.Drawing.Color]::FromArgb(150, 188, 236), 'Part of what the model is given before it starts.')
}
function Get-WoGaugeTip([double]$X, [double]$Width) {
    # What is under the mouse on the gauge. The two lines win over the parts they cross.
    $g = $script:woGaugeData; if (-not $g -or $Width -le 0) { return '' }
    $ctx = [double]$g.context; $tips = @()
    if ([Math]::Abs($X - [double]$g.max_start / $ctx * $Width) -le 4) {
        $tips += "Start limit: an order that fills more than this before starting is blocked ($(Format-WoK $g.max_start) of $(Format-WoK $ctx)), so the model keeps room to work."
    }
    if ($script:woGaugePeak -and [Math]::Abs($X - [Math]::Min(1.0, $script:woGaugePeak / $ctx) * $Width) -le 4) {
        $tips += "The most the model actually used during the run: $(Format-WoK $script:woGaugePeak)."
    }
    if ($tips.Count) { return ($tips -join "`n") }
    $end = 0.0
    foreach ($p in $g.parts.PSObject.Properties) {
        $end += [double]$p.Value / $ctx * $Width
        if ($X -lt $end) { return "$($p.Name): $(Format-WoK $p.Value) tokens. $((Get-WoPart $p.Name)[1])" }
    }
    return "Free: $(Format-WoK $g.left_to_work) left for the model to read files, think and write."
}
$woTip = New-Object System.Windows.Forms.ToolTip
$script:woTipText = ''
$woGauge.add_MouseMove({
    param($s, $e)
    $text = Get-WoGaugeTip $e.X $s.ClientSize.Width
    if ($text -eq $script:woTipText) { return }
    $script:woTipText = $text
    if ($text) { $woTip.Show($text, $s, [int]$e.X, [int]($s.Height + 4)) } else { $woTip.Hide($s) }
})
$woGauge.add_MouseLeave({ param($s, $e) $script:woTipText = ''; $woTip.Hide($s) })
$script:woGaugeData = $null
$woGauge.add_Paint({
    param($s, $e)
    $g = $script:woGaugeData; if (-not $g) { return }
    $w = $s.ClientSize.Width; $h = $s.ClientSize.Height; $ctx = [double]$g.context
    $x = 0.0
    foreach ($p in $g.parts.PSObject.Properties) {
        $pw = [double]$p.Value / $ctx * $w
        $b = New-Object System.Drawing.SolidBrush((Get-WoPart $p.Name)[0]); $e.Graphics.FillRectangle($b, [float]$x, 0, [float]$pw, $h); $b.Dispose()
        $x += $pw
    }
    # The start limit (an order above it is blocked) and, after a run, the most the model actually used.
    $limitX = [float]([double]$g.max_start / $ctx * $w)
    $pen = New-Object System.Drawing.Pen($cAmber, 2); $e.Graphics.DrawLine($pen, $limitX, 0, $limitX, $h); $pen.Dispose()
    if ($script:woGaugePeak) {
        $peakX = [float]([Math]::Min(1.0, $script:woGaugePeak / $ctx) * $w)
        $pen = New-Object System.Drawing.Pen($cGreen, 3); $e.Graphics.DrawLine($pen, $peakX, 0, $peakX, $h); $pen.Dispose()
    }
})
$woGaugeText = New-Label 'Select an order to see how full the model''s memory is before it starts.' $font $cMuted
$woGaugeText.MaximumSize = New-Object System.Drawing.Size(940, 0)
# The legend: a coloured square, name and size for each part.
$woLegend = New-Object System.Windows.Forms.FlowLayoutPanel
$woLegend.AutoSize = $true; $woLegend.WrapContents = $true; $woLegend.MaximumSize = New-Object System.Drawing.Size(940, 0)
$woLegend.Margin = New-Object System.Windows.Forms.Padding(0); $woLegend.AccessibleName = 'What the gauge colours mean'
function Show-WoLegend {
    $woLegend.SuspendLayout()
    foreach ($c in @($woLegend.Controls)) { $woLegend.Controls.Remove($c); $c.Dispose() }
    if ($script:woGaugeData) {
        foreach ($p in $script:woGaugeData.parts.PSObject.Properties) {
            $square = New-Label ([string][char]0x25A0) $font (Get-WoPart $p.Name)[0]; $square.Margin = New-Object System.Windows.Forms.Padding(3, 2, 0, 2)
            $name = New-Label "$($p.Name) $(Format-WoK $p.Value)" $font $cText; $name.Margin = New-Object System.Windows.Forms.Padding(0, 2, 10, 2)
            $woLegend.Controls.Add($square); $woLegend.Controls.Add($name)
        }
    }
    $woLegend.ResumeLayout()
}
$woGaugePanel.Controls.Add($woGauge); $woGaugePanel.Controls.Add($woLegend); $woGaugePanel.Controls.Add($woGaugeText)
$woLayout.Controls.Add($woGaugePanel, 0, 2)

# Row 3: which text to show, and search
$woViewRow = New-Object System.Windows.Forms.FlowLayoutPanel
$woViewRow.AutoSize = $true; $woViewRow.Dock = 'Fill'; $woViewRow.WrapContents = $true
$woViews = [ordered]@{
    'order'  = @('What the model was given', 'The exact text of this order as the model receives it: rules, brief, job and files')
    'brief'  = @('Brief', 'The project brief every order for this project starts with')
    'change' = @('Proposed change', 'The lines the model changed, red removed and green added')
    'check'  = @('Check output', 'What the check printed the last time it ran')
    'steps'  = @('Steps', 'Every step the model took: what it read, wrote and said')
}
$script:woViewButtons = @{}
foreach ($k in $woViews.Keys) {
    $b = New-Button $woViews[$k][0] $woViews[$k][1]; $b.Tag = $k
    $b.add_Click({ param($s) $script:woView = [string]$s.Tag; Show-WoText })
    $woViewRow.Controls.Add($b); $script:woViewButtons[$k] = $b
}
$woSearchLabel = New-Label '   Search:' $font $cText; $woSearchLabel.Margin = New-Object System.Windows.Forms.Padding(3, 8, 3, 3)
$woSearch = New-Object System.Windows.Forms.TextBox; $woSearch.Width = 200; $woSearch.Font = $font; $woSearch.AccessibleName = 'Search the text below'
$woFind = New-Button 'Find next' 'Find the next match of the search words in the text below'
$woFound = New-Label '' $font $cMuted; $woFound.Margin = New-Object System.Windows.Forms.Padding(3, 8, 3, 3)
foreach ($c in $woSearchLabel, $woSearch, $woFind, $woFound) { $woViewRow.Controls.Add($c) }
$woLayout.Controls.Add($woViewRow, 0, 3)

# Row 4: which text is showing
$woShowing = New-Label 'Select an order above.' $fontBold $cText
$woShowing.AccessibleName = 'Which text is showing'
$woLayout.Controls.Add($woShowing, 0, 4)

# Row 5: the text
$woText = New-Object System.Windows.Forms.RichTextBox
$woText.Dock = 'Fill'; $woText.ReadOnly = $true; $woText.WordWrap = $true; $woText.DetectUrls = $false
$woText.BackColor = $cPanel; $woText.ForeColor = $cText; $woText.BorderStyle = 'None'; $woText.HideSelection = $false
$woText.Font = New-Object System.Drawing.Font('Consolas', 10)
$woText.AccessibleName = 'Work order text'
$woLayout.Controls.Add($woText, 0, 5)

# Row 6: actions
$woRow = New-Object System.Windows.Forms.FlowLayoutPanel
$woRow.AutoSize = $true; $woRow.Dock = 'Fill'; $woRow.WrapContents = $true
$woPrepare = New-Button 'Recount' 'Rebuild the text the model will be given and recount the fill gauge. Uses no graphics card.'
$woRun = New-Button 'Run with the local model' 'Give this order to the local model. It uses the graphics card for a few minutes.'
$woApprove = New-Button 'Approve change' 'Record your yes. The planning AI then shows you the exact files and applies the change to the project.'
$woReject = New-Button 'Reject' 'Record a no. Nothing changes in the project.'
$woEditBrief = New-Button 'Edit brief' 'Open this project''s brief in Notepad'
$woOpen = New-Button 'Open folder' 'Open this order''s folder'
$woCopy = New-Button 'Copy for AI' 'Copy a short report of this failed order, to paste into your planning AI''s chat. Nothing is sent by itself.'
$woArchive = New-Button 'Archive' 'Move this finished order to the archive. It still counts in the scorecard.'
$woShowArchived = New-Object System.Windows.Forms.CheckBox
$woShowArchived.Text = 'Show archived'; $woShowArchived.Font = $font; $woShowArchived.ForeColor = $cText; $woShowArchived.AutoSize = $true
$woShowArchived.Margin = New-Object System.Windows.Forms.Padding(8, 8, 3, 3); $woShowArchived.AccessibleDescription = 'Also list the archived orders, in grey'
$woHow = New-Button 'How it works' 'Explain the whole cycle of a work order'
$woStatus = New-Label '' $fontBold $cMuted; $woStatus.Margin = New-Object System.Windows.Forms.Padding(3, 8, 3, 3)
$woStatus.MaximumSize = New-Object System.Drawing.Size(940, 0)
foreach ($c in $woPrepare, $woRun, $woApprove, $woReject, $woEditBrief, $woOpen, $woCopy, $woArchive, $woShowArchived, $woHow, $woStatus) { $woRow.Controls.Add($c) }
$woLayout.Controls.Add($woRow, 0, 6)

function Get-WoSelected {
    $sel = @($woList.SelectedItems) | Select-Object -First 1
    if ($sel) { return $sel.Tag }; return $null
}
function Get-WoResultWords($O) {
    if ($script:woRunning -and $script:woRunning.Id -eq $O.id) { return @('running now...', $cBlue) }
    if ($O.state -and $O.state.state -eq 'running') { return @('running now...', $cBlue) }
    if (-not $O.result) {
        if ($O.gauge -and $O.gauge.blocked) { return @('too full to run', $cRed) }
        return @('not run yet', $cMuted)
    }
    switch ([string]$O.result.outcome) {
        'pass' { if ([int]$O.result.tries_used -gt 1) { return @('passed on a retry', $cGreen) }; return @('passed first time', $cGreen) }
        'sent-back' { return @('sent back to the planning AI', $cAmber) }
        'context-full' { return @('stopped: memory full', $cRed) }
        default { return @("stopped: $($O.result.outcome)", $cRed) }
    }
}
function Read-WoOrders {
    # Current orders first, then the archived ones (archive\<yyyy-MM>\<id>).
    $list = @(); $dirs = @()
    if ([System.IO.Directory]::Exists($woDir)) { $dirs += @([System.IO.Directory]::GetDirectories($woDir) | Sort-Object | ForEach-Object { @{ Path = $_; Archived = $false } }) }
    if ([System.IO.Directory]::Exists($woArchiveDir)) {
        foreach ($month in [System.IO.Directory]::GetDirectories($woArchiveDir) | Sort-Object) {
            $dirs += @([System.IO.Directory]::GetDirectories($month) | Sort-Object | ForEach-Object { @{ Path = $_; Archived = $true } })
        }
    }
    foreach ($entry in $dirs) {
        $d = $entry.Path
        $order = Read-WoJson (Join-Path $d 'order.json'); if (-not $order) { continue }
        $list += [pscustomobject]@{
            id = [System.IO.Path]::GetFileName($d); dir = $d; archived = $entry.Archived; order = $order
            gauge = Read-WoJson (Join-Path $d 'gauge.json'); result = Read-WoJson (Join-Path $d 'result.json')
            state = Read-WoJson (Join-Path $d 'state.json'); review = Read-WoJson (Join-Path $d 'review.json')
        }
    }
    $script:woOrders = $list
}
function Test-WoCanArchive($O) {
    # Finished: approved and applied, rejected, or not passed. Never while it is running.
    if (-not $O -or $O.archived -or ($O.state -and $O.state.state -eq 'running')) { return $false }
    if ($O.review -and $O.review.decision -eq 'rejected') { return $true }
    if ($O.review -and $O.review.decision -eq 'approved' -and $O.review.applied) { return $true }
    return [bool]($O.result -and $O.result.outcome -ne 'pass')
}
function Move-WoToArchive($O) {
    # Returns the new folder. Never overwrites: an order already archived under the same name stops it.
    $monthDir = Join-Path $woArchiveDir (Get-WoCreated $O).ToUniversalTime().ToString('yyyy-MM', [Globalization.CultureInfo]::InvariantCulture)
    $target = Join-Path $monthDir $O.id
    if ([System.IO.Directory]::Exists($target)) { throw "an order called $($O.id) is already in the archive for that month" }
    [void][System.IO.Directory]::CreateDirectory($monthDir)
    [System.IO.Directory]::Move($O.dir, $target)
    return $target
}
function Get-WoCheckOutput($O) {
    # The check's last output. Runs from before this was saved in the result have it only in their steps.
    if ($O.result -and $O.result.check_output) { return [string]$O.result.check_output }
    $t = Read-WoText (Join-Path $O.dir 'transcript.jsonl'); $last = ''
    if ($t) {
        foreach ($line in ($t -split "`n")) {
            if (-not $line.Contains('"run_tests"')) { continue }
            try { $e = $line | ConvertFrom-Json } catch { continue }
            if ($e.tool -eq 'run_tests') { $last = [string]$e.result }
        }
    }
    return $last
}
function Get-WoReport($O) {
    # A short plain report of an order that did not pass, for the owner to paste into the planning AI's chat.
    $r = $O.result
    $summary = if ($r.summary) { [string]$r.summary } else { '(none: the model never called finish)' }
    $check = Get-WoCheckOutput $O
    $check = if ($check) { (@($check.TrimEnd() -split "`r?`n") | Select-Object -Last 25) -join "`r`n" } else { '(the check never ran)' }
    return (@("Work order $($O.id): $($O.order.title)", "Outcome: $($r.outcome). $($r.why)".TrimEnd(),
        "Tries used: $($r.tries_used) of $($O.order.tries). Steps: $($r.steps). Most memory used: $(Format-WoK $r.peak_tokens) of $(Format-WoK $O.order.context_tokens) tokens.",
        '', "The model's summary:", $summary, '', 'The last lines of the check output:', $check, '', "Folder: $($O.dir)", '', 'Please look at this work order.') -join "`r`n")
}
function Show-WoScore {
    $all = @($script:woOrders); $n = $all.Count
    if ($n -eq 0) { $woScore.Text = 'Scorecard: no work orders yet. The planning AI adds them to runtime\workorders.'; return }
    $run = @($all | Where-Object { $_.result })
    $first = @($run | Where-Object { $_.result.outcome -eq 'pass' -and [int]$_.result.tries_used -le 1 }).Count
    $retry = @($run | Where-Object { $_.result.outcome -eq 'pass' -and [int]$_.result.tries_used -gt 1 }).Count
    $back = @($run | Where-Object { $_.result.outcome -ne 'pass' }).Count
    $approved = @($all | Where-Object { $_.review -and $_.review.decision -eq 'approved' }).Count
    $waiting = @($run | Where-Object { $_.result.outcome -eq 'pass' -and -not $_.review }).Count
    $text = "Scorecard: $n orders, $($run.Count) run. Passed first time $first, passed on a retry $retry, sent back or stopped $back. "
    $text += "Approved by you $approved; waiting for your review $waiting."
    if ($run.Count) { $text += " Local model pass rate $([int](100 * ($first + $retry) / $run.Count))%." }
    $woScore.Text = $text
}
function Show-WoList {
    $selected = $null; $s = Get-WoSelected; if ($s) { $selected = $s.dir }
    $woList.BeginUpdate(); $woList.Items.Clear()
    foreach ($o in $script:woOrders) {
        if ($o.archived -and -not $woShowArchived.Checked) { continue }
        $item = New-Object System.Windows.Forms.ListViewItem([string]$o.id)
        [void]$item.SubItems.Add([string]$o.order.project)
        [void]$item.SubItems.Add([string]$o.order.title)
        [void]$item.SubItems.Add((Format-WoTime (Get-WoCreated $o)))
        $fill = if ($o.gauge) { "$(Format-WoK $o.gauge.estimated_start) of $(Format-WoK $o.gauge.context)" } else { 'not counted' }
        [void]$item.SubItems.Add($fill)
        $words = Get-WoResultWords $o
        [void]$item.SubItems.Add($words[0])
        [void]$item.SubItems.Add($(if ($o.result) { "$($o.result.tries_used) of $($o.order.tries)" } else { '' }))
        [void]$item.SubItems.Add($(if ($o.result) { Format-WoTime (Get-WoTime $o.result.finished) } else { '' }))
        $review = if ($o.review) { [string]$o.review.decision } elseif ($o.result -and $o.result.outcome -eq 'pass') { 'waiting for you' } else { '' }
        if ($o.archived) { $review = "$review (archived)".Trim() }
        [void]$item.SubItems.Add($review)
        $item.UseItemStyleForSubItems = $false
        if ($o.archived) { foreach ($sub in $item.SubItems) { $sub.ForeColor = $cMuted } } else { $item.SubItems[5].ForeColor = $words[1] }
        $item.Tag = $o; $item.ToolTipText = [string]$o.order.title
        [void]$woList.Items.Add($item)
        if ($o.dir -eq $selected) { $item.Selected = $true }
    }
    $woList.EndUpdate()
    Show-WoScore
}
function Show-WoGauge {
    $o = Get-WoSelected
    $script:woGaugeData = $null; $script:woGaugePeak = $null
    if (-not $o -or -not $o.gauge) {
        $woGaugeText.Text = if ($o) { 'Not counted yet: press Recount.' } else { 'Select an order to see how full the model''s memory is before it starts.' }
        $woGauge.AccessibleDescription = $woGaugeText.Text
        Show-WoLegend; $woGauge.Invalidate(); return
    }
    $g = $o.gauge; $script:woGaugeData = $g
    $text = "Before it starts, this order fills about $(Format-WoK $g.estimated_start) of the model's $(Format-WoK $g.context) memory, leaving $(Format-WoK $g.left_to_work) to work in. "
    $text += "Coloured parts: what the order fills at the start. Amber line: start limit ($(Format-WoK $g.max_start)). Green line: most used during the run."
    if ($g.blocked) { $text = "TOO FULL TO RUN. " + $text + ' The planning AI needs to trim the order.' }
    if ($o.result -and $o.result.peak_tokens) {
        $script:woGaugePeak = [double]$o.result.peak_tokens
        $text += " After the run: really $(Format-WoK $o.result.start_tokens_real) at the start, at most $(Format-WoK $o.result.peak_tokens) while working."
    }
    $woGaugeText.Text = $text
    $woGaugeText.ForeColor = if ($g.blocked) { $cRed } else { $cMuted }
    $woGauge.AccessibleDescription = $text
    Show-WoLegend
    $woGauge.Invalidate()
}
function Show-WoText {
    foreach ($k in $script:woViewButtons.Keys) {
        # The chosen view: bold, a blue button, and said aloud by screen readers.
        $b = $script:woViewButtons[$k]; $on = $k -eq $script:woView
        $b.Font = if ($on) { $fontBold } else { $font }
        if (-not $highContrast) { $b.BackColor = if ($on) { [System.Drawing.Color]::FromArgb(47, 95, 143) } else { $cPanel } }
        $b.AccessibleName = if ($on) { $b.Text + ' (showing now)' } else { $b.Text }
    }
    $o = Get-WoSelected
    $woShowing.Text = if ($o) {
        $what = switch ($script:woView) { 'order' { 'what the model was given for' } 'brief' { 'the project brief for' } 'change' { 'the proposed change from' } 'check' { 'the check output for' } 'steps' { 'every step the model took on' } }
        "Showing: $what $($o.id)"
    } else { 'Showing: nothing yet' }
    $woText.Clear(); $script:woLastSearch = -1; $woFound.Text = ''
    if (-not $o) { $woText.Text = 'Select an order above.'; return }
    switch ($script:woView) {
        'order' {
            $t = Read-WoText (Join-Path $o.dir 'prompt.txt')
            $woText.Text = if ($t) { $t } else { 'Not built yet: press Recount.' }
        }
        'brief' {
            $t = Read-WoText (Join-Path $woDir ('briefs\' + [string]$o.order.brief))
            $woText.Text = if ($t) { $t } else { "This project has no brief yet (briefs\$($o.order.brief))." }
        }
        'change' {
            $t = Read-WoText (Join-Path $o.dir 'change.patch')
            if (-not $t) { $woText.Text = 'No proposed change yet.'; return }
            # Colour the lines: removed red, added green, the file and place headers muted.
            $woText.SuspendLayout()
            foreach ($line in ($t -split "`n")) {
                $color = if ($line.StartsWith('+++') -or $line.StartsWith('---') -or $line.StartsWith('@@')) { $cMuted } elseif ($line.StartsWith('+')) { $cGreen } elseif ($line.StartsWith('-')) { $cRed } else { $cText }
                $woText.SelectionStart = $woText.TextLength; $woText.SelectionColor = $color; $woText.AppendText($line + "`n")
            }
            $woText.SelectionStart = 0; $woText.ResumeLayout()
        }
        'check' {
            if ($o.result) {
                $head = "Result: $((Get-WoResultWords $o)[0]). $($o.result.why)`nTook $($o.result.steps) steps and $([int]$o.result.seconds) s. Files changed: $((@($o.result.changed_files)) -join ', ')`n`nThe model's summary:`n$($o.result.summary)`n`nThe check's last output:`n"
                $woText.Text = $head + (Get-WoCheckOutput $o)
            } else { $woText.Text = 'The check has not run yet.' }
        }
        'steps' {
            $t = Read-WoText (Join-Path $o.dir 'transcript.jsonl')
            if (-not $t) { $woText.Text = 'No steps yet.'; return }
            $sb = New-Object System.Text.StringBuilder
            foreach ($line in ($t -split "`n")) {
                if (-not $line.Trim()) { continue }
                try { $e = $line | ConvertFrom-Json } catch { continue }
                if ($e.step) {
                    [void]$sb.AppendLine("Step $($e.step) (memory $(Format-WoK $e.tokens))")
                    if ($e.content) { [void]$sb.AppendLine("  Model says: $($e.content)") }
                    foreach ($c in @($e.tool_calls)) { if ($c) { [void]$sb.AppendLine("  Calls $($c.function.name) $($c.function.arguments.Substring(0, [Math]::Min(300, $c.function.arguments.Length)))") } }
                } elseif ($e.tool) { [void]$sb.AppendLine("  Result of $($e.tool): $($e.result)") }
            }
            $woText.Text = $sb.ToString()
        }
    }
}
function Update-WoButtons {
    $o = Get-WoSelected
    $busy = [bool]$script:woRunning
    $live = $o -and -not $o.archived
    $woPrepare.Enabled = $live -and -not $busy
    $woRun.Enabled = $live -and -not $busy -and -not ($o.gauge -and $o.gauge.blocked)
    $canReview = $live -and $o.result -and $o.result.outcome -eq 'pass' -and @($o.result.changed_files).Count -gt 0
    $woApprove.Enabled = $canReview; $woReject.Enabled = [bool]($live -and $o.result)
    $woCopy.Enabled = [bool]($o -and $o.result -and $o.result.outcome -ne 'pass')
    $woArchive.Enabled = -not ($busy -and $script:woRunning.Id -eq $o.id) -and (Test-WoCanArchive $o)
    $woEditBrief.Enabled = [bool]$o; $woOpen.Enabled = [bool]$o
}
function Update-WoAll { Read-WoOrders; Show-WoList; Show-WoGauge; Update-WoButtons }

function Start-WoJob([string]$Action, $O) {
    $py = Get-WoPython
    if (-not $py) { $woStatus.Text = 'Python 3 is not installed, so work orders cannot run.'; $woStatus.ForeColor = $cRed; return }
    $out = [System.IO.Path]::GetTempFileName()
    $argLine = '-I "' + $woScript + '" ' + $Action + ' ' + $O.id
    $p = Start-Process -FilePath $py -ArgumentList $argLine -WindowStyle Hidden -RedirectStandardOutput $out -PassThru
    $script:woRunning = @{ Process = $p; Out = $out; Id = $O.id; Action = $Action; Started = Get-Date }
    $woStatus.ForeColor = $cBlue
    $woStatus.Text = if ($Action -eq 'run') { "The local model is working on $($O.id). Follow it in Live activity." } else { "Recounting $($O.id)..." }
    Update-WoButtons; Show-WoList
}
function Update-WoJob {
    $j = $script:woRunning; if (-not $j) { return }
    if (-not $j.Process.HasExited) {
        if ($j.Action -eq 'run') { $woStatus.Text = "The local model is working on $($j.Id), $([int]((Get-Date) - $j.Started).TotalMinutes) min so far. Follow it in Live activity." }
        return
    }
    $script:woRunning = $null
    $text = ''; try { $text = [System.IO.File]::ReadAllText($j.Out) } catch { }
    Remove-Item -LiteralPath $j.Out -ErrorAction SilentlyContinue
    $line = ($text -split "`n" | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
    $data = $null; if ($line) { try { $data = $line | ConvertFrom-Json } catch { } }
    if (-not $data) { $woStatus.Text = "$($j.Id): it stopped without a result (exit code $($j.Process.ExitCode)). Is Docker Desktop running?"; $woStatus.ForeColor = $cRed }
    elseif ($data.error) { $woStatus.Text = "$($j.Id): $($data.error)"; $woStatus.ForeColor = $cRed }
    elseif ($j.Action -eq 'run') { $woStatus.Text = "$($j.Id) finished: $($data.outcome). $($data.why)"; $woStatus.ForeColor = if ($data.outcome -eq 'pass') { $cGreen } else { $cAmber } }
    else { $woStatus.Text = "$($j.Id) recounted."; $woStatus.ForeColor = $cMuted }
    Update-WoAll; Show-WoText
}
function Save-WoReview([string]$Decision) {
    $o = Get-WoSelected; if (-not $o) { return }
    $review = [ordered]@{ decision = $Decision; at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); applied = $false }
    [System.IO.File]::WriteAllText((Join-Path $o.dir 'review.json'), ($review | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    $woStatus.ForeColor = $cMuted
    $woStatus.Text = if ($Decision -eq 'approved') { "Approved. Nothing in the project has changed yet: the planning AI will show you the exact files, then apply it." } else { 'Rejected. Nothing in the project changes.' }
    Update-WoAll
}

$woList.add_SelectedIndexChanged({
    # A newly chosen order starts on "What the model was given"; a refresh of the same order keeps the view.
    $o = Get-WoSelected
    if ($o -and $o.dir -ne $script:woShownDir) { $script:woShownDir = $o.dir; $script:woView = 'order' }
    Show-WoGauge; Show-WoText; Update-WoButtons
})
$woShowArchived.add_CheckedChanged({ Show-WoList; Show-WoGauge; Show-WoText; Update-WoButtons })
$woCopy.add_Click({
    $o = Get-WoSelected; if (-not $o -or -not $o.result) { return }
    try { [System.Windows.Forms.Clipboard]::SetText((Get-WoReport $o)); $woStatus.ForeColor = $cGreen; $woStatus.Text = "Copied. Paste it into your planning AI's chat." }
    catch { $woStatus.ForeColor = $cRed; $woStatus.Text = 'The clipboard is busy. Try again.' }
})
$woArchive.add_Click({
    $o = Get-WoSelected; if (-not (Test-WoCanArchive $o)) { return }
    try {
        $target = Move-WoToArchive $o
        $woStatus.ForeColor = $cMuted; $woStatus.Text = "$($o.id) is archived in $($target.Substring($root.Length).TrimStart('\')). Tick Show archived to see it."
    } catch { $woStatus.ForeColor = $cRed; $woStatus.Text = "$($o.id) was not archived: $($_.Exception.GetBaseException().Message)" }
    Update-WoAll; Show-WoText
})
$woHowText = @(
    '1. The planning AI writes a work order: one small job, the files the model may change, and a check that decides pass or fail. Each order is a folder in runtime\workorders, named by number and job, with the time it was written.'
    '2. Recount builds the exact text the model will be given and the gauge shows how full its memory is before it starts.'
    "3. Run gives the order to the local model. It reads the project's last saved version and never changes the project."
    '4. When the model says it is done, the check runs. A fail gives it one more try; a second fail sends the order back to the planning AI.'
    '5. The planning AI reviews the proposed change, then you press Approve or Reject.'
    '6. Approved changes are applied to the project by the planning AI only after showing you the exact files.'
    '7. Finished orders (applied, rejected or sent back) can be archived; they move to runtime\workorders\archive by month and still count in the scorecard.'
) -join "`n`n"
$woHow.add_Click({ [void][System.Windows.Forms.MessageBox]::Show($form, $woHowText, 'How work orders work', 'OK', 'Information') })
$woPrepare.add_Click({ $o = Get-WoSelected; if ($o) { Start-WoJob 'prepare' $o } })
$woRun.add_Click({
    $o = Get-WoSelected; if (-not $o) { return }
    $answer = [System.Windows.Forms.MessageBox]::Show($form, ("Give '$($o.order.title)' to the local model now? It uses the graphics card for up to $($o.order.max_minutes) minutes, " +
        'so pause anything else that uses it (MLAT, games, picture making) first. Your project is only read; the result is a proposed change for you to review.'), 'Run a work order', 'YesNo', 'Question')
    if ($answer -eq 'Yes') { Start-WoJob 'run' $o }
})
$woApprove.add_Click({ Save-WoReview 'approved' })
$woReject.add_Click({ Save-WoReview 'rejected' })
$woEditBrief.add_Click({ $o = Get-WoSelected; if ($o) { $p = Join-Path $woDir ('briefs\' + [string]$o.order.brief); if (Test-Path $p) { Start-Process notepad.exe -ArgumentList ('"' + $p + '"') } } })
$woOpen.add_Click({ $o = Get-WoSelected; if ($o) { Start-Process explorer.exe -ArgumentList ('"' + $o.dir + '"') } })
$woFind.add_Click({
    $q = $woSearch.Text; if (-not $q) { return }
    $start = [Math]::Max(0, $script:woLastSearch + 1)
    $at = $woText.Find($q, $start, [System.Windows.Forms.RichTextBoxFinds]::None)
    if ($at -lt 0 -and $start -gt 0) { $at = $woText.Find($q, 0, [System.Windows.Forms.RichTextBoxFinds]::None) }
    $count = ([regex]::Matches($woText.Text, [regex]::Escape($q), 'IgnoreCase')).Count
    if ($at -ge 0) { $script:woLastSearch = $at; $woText.ScrollToCaret(); $woFound.Text = "$count found" } else { $woFound.Text = 'not found' }
})
$woSearch.add_KeyDown({ param($s, $e) if ($e.KeyCode -eq 'Enter') { $e.SuppressKeyPress = $true; $woFind.PerformClick() } })
$woSearch.add_TextChanged({ $script:woLastSearch = -1; $woFound.Text = '' })

# Fresh when the tab is opened, and every few seconds while it is open (cheap: a few small files).
$tabs.add_SelectedIndexChanged({ if ($tabs.SelectedTab -eq $woPage) { Update-WoAll; Show-WoText } })
$woTimer = New-Object System.Windows.Forms.Timer
$woTimer.Interval = 1000
$woTimer.add_Tick({
    try {
        Update-WoJob
        if ($form.Visible -and $tabs.SelectedTab -eq $woPage -and (Get-Date) -ge $script:woNextRead) {
            $script:woNextRead = (Get-Date).AddSeconds(4)
            $before = ($script:woOrders | ForEach-Object { "$($_.dir):$($_.result.finished):$($_.result.outcome):$($_.state.state):$($_.gauge.at):$($_.review.decision)" }) -join '|'
            Read-WoOrders
            $after = ($script:woOrders | ForEach-Object { "$($_.dir):$($_.result.finished):$($_.result.outcome):$($_.state.state):$($_.gauge.at):$($_.review.decision)" }) -join '|'
            if ($before -ne $after) { Show-WoList; Show-WoGauge; Update-WoButtons }
        }
    } catch { }
})
$woTimer.Start()
