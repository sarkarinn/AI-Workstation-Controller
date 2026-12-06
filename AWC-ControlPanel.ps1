# AWC control panel - Windows PowerShell 5.1 (run with -STA)
# Three tabs:
#   Wiring         plug modules into each other, unplug them, repair them, and edit what
#                  the assistant is told about each one (Set-AWCWiring.ps1 does the work)
#   Live activity  what the assistant and AWC are doing right now, colour-coded
#   Health         end-to-end checks with plain fixes (Test-AWCHealth.ps1 does the work)
# Opened from the tray: "Open control panel". Nothing heavy runs unless you press a button,
# apart from reading the activity files and asking Ollama what is loaded every two seconds.
param([ValidateSet('Wiring', 'Live', 'Health')][string]$Tab = 'Wiring')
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
$outputsDir = if ($env:AWC_OUTPUTS) { $env:AWC_OUTPUTS } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs' }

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
$form.Size = New-Object System.Drawing.Size(980, 760)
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
$wiringPage = New-Page 'Wiring'
$wiringScroll = New-Object System.Windows.Forms.FlowLayoutPanel
$wiringScroll.Dock = 'Fill'; $wiringScroll.FlowDirection = 'TopDown'; $wiringScroll.WrapContents = $false; $wiringScroll.AutoScroll = $true
$wiringPage.Controls.Add($wiringScroll)
$wiringIntro = New-Label ('Each plug connects two parts of AWC and tells the assistant how to use them. ' +
    'Connected (green) means it works. Repair (amber) means something is wrong: press Repair. ' +
    'Unplug switches a connection off cleanly; Plug in puts it back. "What the assistant is told" is added to its instructions.')
$wiringIntro.ForeColor = $cMuted
$wiringScroll.Controls.Add($wiringIntro)
$wiringStatus = New-Label 'Checking the plugs...' $fontBold $cMuted
$wiringScroll.Controls.Add($wiringStatus)
$plugCards = @{}
$plugOrder = @('webui-vm', 'webui-memory', 'webui-search', 'openhands-vm', 'openhands-memory')
foreach ($id in $plugOrder) {
    $card = New-Object System.Windows.Forms.TableLayoutPanel
    $card.ColumnCount = 2; $card.RowCount = 3; $card.AutoSize = $true; $card.BackColor = $cPanel
    $card.Padding = New-Object System.Windows.Forms.Padding(10); $card.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 0)
    $card.Width = 900
    [void]$card.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 600)))
    [void]$card.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 280)))
    $title = New-Label $id $fontTitle
    $state = New-Label '...' $fontBold $cMuted
    $summary = New-Label '' $font $cMuted
    $summary.MaximumSize = New-Object System.Drawing.Size(590, 0)
    $problem = New-Label '' $font $cAmber
    $problem.MaximumSize = New-Object System.Drawing.Size(590, 0)
    $buttons = New-Object System.Windows.Forms.FlowLayoutPanel
    $buttons.AutoSize = $true; $buttons.WrapContents = $true; $buttons.Width = 280
    $toggle = New-Button 'Unplug' 'Switch this connection on or off'
    $repair = New-Button 'Repair' 'Push this connection again'
    $edit = New-Button 'What the assistant is told...' 'Edit the instructions for this connection'
    foreach ($b in $toggle, $repair, $edit) { $b.Tag = $id; [void]$buttons.Controls.Add($b) }
    $card.Controls.Add($title, 0, 0); $card.Controls.Add($state, 1, 0)
    $card.Controls.Add($summary, 0, 1); $card.Controls.Add($buttons, 1, 1)
    $card.Controls.Add($problem, 0, 2)
    $card.AccessibleName = $id
    $wiringScroll.Controls.Add($card)
    $plugCards[$id] = @{ Card = $card; Title = $title; State = $state; Summary = $summary; Problem = $problem; Toggle = $toggle; Repair = $repair; Edit = $edit }
    $toggle.add_Click({ Invoke-PlugToggle $this.Tag })
    $repair.add_Click({ Invoke-WiringAction @('-Action', 'Repair') 'Repairing the wiring...' })
    $edit.add_Click({ Edit-PlugInstructions $this.Tag })
}
$wiringFooter = New-Object System.Windows.Forms.FlowLayoutPanel
$wiringFooter.AutoSize = $true; $wiringFooter.Margin = New-Object System.Windows.Forms.Padding(0, 12, 0, 0)
$internetBox = New-Object System.Windows.Forms.CheckBox
$internetBox.Text = 'Let tasks switch the Non-Persistent VM''s internet on for themselves (clip video, record, read a page, check a site). It goes off again when the task ends.'
$internetBox.AutoSize = $true; $internetBox.MaximumSize = New-Object System.Drawing.Size(880, 0); $internetBox.ForeColor = $cText
$wiringScroll.Controls.Add($internetBox)
$basePromptButton = New-Button 'Base instructions for the assistant...' 'Edit the instructions the assistant always gets'
$refreshWiring = New-Button 'Check again' 'Check every plug again'
$wiringFooter.Controls.Add($basePromptButton); $wiringFooter.Controls.Add($refreshWiring)
$wiringScroll.Controls.Add($wiringFooter)
$script:wiringBusy = $false
$script:suppressInternetEvent = $false

# Long text goes to the wiring script in a file, never on the command line.
function Save-TempText([string]$Text) {
    $f = [System.IO.Path]::GetTempFileName()
    [System.IO.File]::WriteAllText($f, $Text, (New-Object System.Text.UTF8Encoding($false)))
    return $f
}
function Read-WiringFile { Get-Content -LiteralPath $wiringPath -Raw -Encoding UTF8 | ConvertFrom-Json }
function Set-WiringBusy([bool]$Busy, [string]$Text = '') {
    $script:wiringBusy = $Busy
    foreach ($c in $plugCards.Values) { $c.Toggle.Enabled = -not $Busy; $c.Repair.Enabled = -not $Busy; $c.Edit.Enabled = -not $Busy }
    $basePromptButton.Enabled = -not $Busy; $refreshWiring.Enabled = -not $Busy; $internetBox.Enabled = -not $Busy
    if ($Text) { $wiringStatus.Text = $Text; $wiringStatus.ForeColor = $cMuted }
}
function Show-WiringStatus($Data) {
    if (-not $Data -or -not $Data.plugs) {
        $wiringStatus.Text = 'Could not read the wiring. Is Docker Desktop running? See the Health tab.'
        $wiringStatus.ForeColor = $cRed
        return
    }
    $bad = 0
    foreach ($p in $Data.plugs) {
        $c = $plugCards[$p.id]
        if (-not $c) { continue }
        $c.Title.Text = "$($p.from)  $([char]0x2194)  $($p.to)"
        $c.Summary.Text = $p.summary
        switch ($p.state) {
            'Connected' { $c.State.Text = 'Connected'; $c.State.ForeColor = $cGreen }
            'Disconnected' { $c.State.Text = 'Unplugged'; $c.State.ForeColor = $cMuted }
            default { $c.State.Text = 'Repair'; $c.State.ForeColor = $cAmber; $bad++ }
        }
        $c.Toggle.Text = if ($p.connected) { 'Unplug' } else { 'Plug in' }
        $c.Repair.Visible = $p.state -eq 'Repair'
        $text = (@($p.problems) + @($p.notes)) -join ' '
        $c.Problem.Text = $text
        $c.Problem.ForeColor = if (@($p.problems).Count) { $cAmber } else { $cMuted }
        $c.Problem.Visible = [bool]$text
        $c.Card.AccessibleName = "$($p.from) to $($p.to): $($c.State.Text). $text"
    }
    $script:suppressInternetEvent = $true
    $internetBox.Checked = [bool]$Data.allow_internet_for_tasks
    $script:suppressInternetEvent = $false
    $wiringStatus.Text = if ($bad) { "$bad plug(s) need repair. Checked $(Get-Date -Format 'HH:mm:ss')." } else { "All plugs are as you set them. Checked $(Get-Date -Format 'HH:mm:ss')." }
    $wiringStatus.ForeColor = if ($bad) { $cAmber } else { $cGreen }
}
function Update-WiringStatus {
    if ($script:wiringBusy) { return }
    Set-WiringBusy $true 'Checking the plugs...'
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
        $answer = [System.Windows.Forms.MessageBox]::Show("Unplug $($p.from) from $($p.to)? The assistant will no longer be able to use it there, and its instructions and starter prompts are removed. You can plug it in again at any time.", 'Unplug', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
        Invoke-WiringAction @('-Action', 'Disconnect', '-Plug', $Id) "Unplugging $($p.title)..."
    } else {
        Invoke-WiringAction @('-Action', 'Connect', '-Plug', $Id) "Plugging in $($p.title)..."
    }
}
function Show-TextEditor([string]$Title, [string]$Help, [string]$Text) {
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
    $box.Font = New-Object System.Drawing.Font('Segoe UI', 11); $box.AccessibleName = $Title
    $row = New-Object System.Windows.Forms.FlowLayoutPanel
    $row.AutoSize = $true; $row.FlowDirection = 'RightToLeft'; $row.Dock = 'Fill'
    $save = New-Button 'Save and push to the assistant'; $save.DialogResult = 'OK'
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
$openOutputs = New-Button 'Open AWC Outputs folder'
$clearFeed = New-Button 'Clear this view'
$legend = New-Label '   Blue: working   Green: done   Amber: needs attention   Red: failed' $font $cMuted
$liveButtons.Controls.Add($openOutputs); $liveButtons.Controls.Add($clearFeed); $liveButtons.Controls.Add($legend)
$liveLayout.Controls.Add($liveButtons, 0, 3)
$openOutputs.add_Click({ [System.IO.Directory]::CreateDirectory($outputsDir) | Out-Null; Start-Process explorer.exe -ArgumentList ('"' + $outputsDir + '"') })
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

# ===================================================== Health =====================================================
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
    } catch { }
})
$script:healthShown = $false
$tabs.add_SelectedIndexChanged({
    if ($tabs.SelectedTab -eq $healthPage -and -not $script:healthShown) { $script:healthShown = $true; Start-Health $false }
})
$form.add_Shown({
    Read-Feeds $true
    Update-WiringStatus
    switch ($Tab) { 'Live' { $tabs.SelectedTab = $livePage } 'Health' { $tabs.SelectedTab = $healthPage } }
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
