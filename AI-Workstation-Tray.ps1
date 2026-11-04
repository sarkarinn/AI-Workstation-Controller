# AI Workstation Tray v0.8.2-dev resizable mascot window - minimalist status window; Windows PowerShell 5.1
# UI is never blocked by HTTP or Docker checks.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$root = $PSScriptRoot
$runtimeDir = Join-Path $root 'runtime'
[System.IO.Directory]::CreateDirectory($runtimeDir) | Out-Null

Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;

public static class AIWorkstationTaskbar
{
    [System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, ExactSpelling = true)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
}


public static class AIWorkstationTrayLifecycleDiagnostics
{
    private static readonly object Sync = new object();
    private static string LogPath;
    private static bool Initialized;

    public static void Initialize(string path)
    {
        lock (Sync)
        {
            if (Initialized) return;

            LogPath = path;
            AppDomain.CurrentDomain.UnhandledException += OnUnhandledException;
            AppDomain.CurrentDomain.ProcessExit += OnProcessExit;
            Initialized = true;
        }

        Write("DIAGNOSTICS_INITIALIZED", "Diagnostic event handlers registered.");
    }

    public static void Write(string eventName, string details)
    {
        try
        {
            lock (Sync)
            {
                if (String.IsNullOrEmpty(LogPath)) return;

                string clean = (details ?? "").Replace("\r", " ").Replace("\n", " | ");
                string entry = String.Format(
                    "[{0}] PID={1} EVENT={2} DETAILS={3}",
                    DateTime.UtcNow.ToString("o"),
                    Process.GetCurrentProcess().Id,
                    eventName,
                    clean
                );

                File.AppendAllText(
                    LogPath,
                    entry + Environment.NewLine,
                    new UTF8Encoding(false)
                );
            }
        }
        catch
        {
            // Diagnostic failures must never interrupt the controller.
        }
    }

    private static void OnUnhandledException(object sender, UnhandledExceptionEventArgs e)
    {
        string details = "IsTerminating=" + e.IsTerminating +
            "; Exception=" + (e.ExceptionObject == null ? "<null>" : e.ExceptionObject.ToString());

        Write("APPDOMAIN_UNHANDLED_EXCEPTION", details);
    }

    private static void OnProcessExit(object sender, EventArgs e)
    {
        Write("PROCESS_EXIT", "AppDomain ProcessExit event.");
    }

}
'@ -ReferencedAssemblies @('System.dll') -ErrorAction Stop

# Give the controller its own taskbar group instead of inheriting PowerShell's.
$taskbarResult = [AIWorkstationTaskbar]::SetCurrentProcessExplicitAppUserModelID('AIWorkstationController.Tray')
if ($taskbarResult -ne 0) {
    Write-Warning ('Could not set the controller taskbar identity (HRESULT 0x{0:X8}).' -f $taskbarResult)
}


function Read-WorkstationConfig {
    $configPath = Join-Path $PSScriptRoot 'config.json'
    if (-not (Test-Path -LiteralPath $configPath)) { throw "Missing configuration: $configPath" }
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $config.ollama.executable -or -not $config.ollama.models -or
        -not $config.docker.webui_container -or -not $config.docker.searxng_container) {
        throw 'config.json is missing required Ollama or Docker settings.'
    }
    foreach ($port in @($config.ollama.port, $config.interface.webui_port, $config.interface.searxng_port)) {
        if ([int]$port -lt 1 -or [int]$port -gt 65535) { throw "Invalid port in config.json: $port" }
    }
    return $config
}
try { $settings = Read-WorkstationConfig }
catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'AI Workstation configuration error') | Out-Null
    exit 1
}
$serviceScript = Join-Path $root 'Workstation-Service.ps1'
$monitorScript = Join-Path $root 'Workstation-Monitor.ps1'
$statusFile = Join-Path $runtimeDir 'Workstation-Status.json'
$webUrl = 'http://localhost:' + [int]$settings.interface.webui_port + '/'
foreach ($path in @($serviceScript, $monitorScript)) {
    if (-not (Test-Path -LiteralPath $path)) {
        [System.Windows.Forms.MessageBox]::Show("Required script missing: $path", 'AI Workstation') | Out-Null
        exit 1
    }
}

# No script deletes or stops the actual AI services when the tray exits.
$script:operation = $null
$script:operationName = ''
$script:monitor = $null
$script:message = 'Starting monitor...'
$script:latest = $null
$script:lastChecked = [datetime]::MinValue
$script:phase = 'Idle' # Idle, Executing, Verifying, Complete
$script:startedAt = [datetime]::MinValue
$script:deadline = [datetime]::MinValue
$script:completeUntil = [datetime]::MinValue
$script:operationExitCode = $null
$script:progressCount = 0
$script:displayPercent = 0.0
$script:lastAnimationTick = [datetime]::MinValue
$script:lastMonitorRead = [datetime]::MinValue
$script:monitorProblem = ''
$script:desiredState = 'Unknown' # session-only intent: Unknown, Running, Offline
$script:everReady = $false
$script:operationFailed = $false
$script:currentIconState = ''
$script:mascotIcons = @{}
$script:activityState = ''
$script:activityUntil = [datetime]::MinValue
$script:lastActivityRead = [datetime]::MinValue
$activityFile = Join-Path $runtimeDir 'Workstation-Activity.json'
# Avoid duplicate controllers in this Windows user session. Mutex does not affect AI services.
$script:instanceMutex = New-Object System.Threading.Mutex($false, 'Local\AIWorkstationControllerTray')
$script:ownsInstance = $false
try { $script:ownsInstance = $script:instanceMutex.WaitOne(0, $false) }
catch [System.Threading.AbandonedMutexException] { $script:ownsInstance = $true }
if (-not $script:ownsInstance) {
    [System.Windows.Forms.MessageBox]::Show('An AI Workstation tray controller is already running. Exit it before launching this test build.', 'AI Workstation') | Out-Null
    $script:instanceMutex.Dispose()
    exit 0
}

[AIWorkstationTrayLifecycleDiagnostics]::Initialize((Join-Path $runtimeDir 'Workstation-Tray-Lifecycle.log'))
[AIWorkstationTrayLifecycleDiagnostics]::Write('TRAY_STARTUP', 'Tray instance acquired single-instance mutex.')

# Log unexpected tray exceptions. Logging failures must not crash the UI.
function Write-TrayError {
    param([System.Management.Automation.ErrorRecord]$ErrorRecord)
    try {
        $logPath = Join-Path $runtimeDir 'Workstation-Tray-Errors.log'
        $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
        $details = @(
            "[$timestamp] Tray exception"
            "Type: $($ErrorRecord.Exception.GetType().FullName)"
            "Message: $($ErrorRecord.Exception.Message)"
            "Position: $($ErrorRecord.InvocationInfo.PositionMessage)"
            "Script stack: $($ErrorRecord.ScriptStackTrace)"
            "Exception stack: $($ErrorRecord.Exception.StackTrace)"
            '---'
        ) -join [Environment]::NewLine
        [System.IO.File]::AppendAllText($logPath, $details + [Environment]::NewLine)
    } catch {
        # Never raise a second exception from the logger.
    }
}
function Start-HiddenScript([string]$Path, [string]$ExtraArguments) {
    $arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $Path + '" ' + $ExtraArguments
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden -PassThru
}

$context = New-Object System.Windows.Forms.ApplicationContext
$tray = New-Object System.Windows.Forms.NotifyIcon
# Load bundled icons once. Do not allocate or dispose icons on each timer tick.
$iconDir = Join-Path $root 'icons'
foreach ($name in @('Offline', 'Starting', 'Ready', 'Stopping', 'Error', 'Thinking', 'Typing', 'Working', 'Loading', 'Analysing', 'Updating', 'Syncing', 'File-Operation', 'Scanning', 'Idle', 'Warning', 'Disconnected', 'Busy', 'Maintenance', 'Do-Not-Disturb')) {
    $iconPath = Join-Path $iconDir ($name.ToLowerInvariant() + '.ico')
    if (-not (Test-Path -LiteralPath $iconPath)) {
        [System.Windows.Forms.MessageBox]::Show("Missing tray mascot icon: $iconPath", 'AI Workstation') | Out-Null
        exit 1
    }
    $script:mascotIcons[$name] = New-Object System.Drawing.Icon($iconPath)
}
$tray.Icon = $script:mascotIcons['Offline']
$tray.Text = 'AI Workstation - checking'
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$openItem = $menu.Items.Add('Open WebUI')
$startItem = $menu.Items.Add('Start AI Workstation')
$stopItem = $menu.Items.Add('Stop AI Workstation')
[void]$menu.Items.Add('-')
$statusItem = $menu.Items.Add('Show status')
[void]$menu.Items.Add('-')
$exitItem = $menu.Items.Add('Exit controller')
$tray.ContextMenuStrip = $menu

# Minimal charcoal-grey status window. All service logic remains unchanged.
$uiBg = [System.Drawing.Color]::FromArgb(53, 57, 62)
$uiPanel = [System.Drawing.Color]::FromArgb(65, 70, 76)
$uiText = [System.Drawing.Color]::FromArgb(238, 240, 242)
$uiMuted = [System.Drawing.Color]::FromArgb(185, 192, 200)
$uiGreen = [System.Drawing.Color]::FromArgb(109, 199, 151)
$uiAmber = [System.Drawing.Color]::FromArgb(224, 184, 112)
$uiRed = [System.Drawing.Color]::FromArgb(224, 126, 126)

$form = New-Object System.Windows.Forms.Form
$form.Icon = $script:mascotIcons['Offline']
$form.Text = 'AI Workstation Status'
$form.ClientSize = New-Object System.Drawing.Size(420, 324)
$form.StartPosition = 'CenterScreen'
# Resizable, with the original compact dimensions as the minimum.
$form.FormBorderStyle = 'Sizable'
$form.MaximizeBox = $true
$form.MinimumSize = New-Object System.Drawing.Size(436, 363)
$form.BackColor = $uiBg
$form.ForeColor = $uiText
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$heading = New-Object System.Windows.Forms.Label
$heading.Text = 'AI Workstation'
$heading.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
$heading.Location = New-Object System.Drawing.Point(18, 15)
$heading.Size = New-Object System.Drawing.Size(280, 28)
$form.Controls.Add($heading)

$overall = New-Object System.Windows.Forms.Label
$overall.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$overall.Location = New-Object System.Drawing.Point(300, 17)
$overall.Size = New-Object System.Drawing.Size(102, 25)
$overall.ForeColor = $uiMuted
$form.Controls.Add($overall)

$mascot = New-Object System.Windows.Forms.PictureBox
$mascot.Location = New-Object System.Drawing.Point(20, 51)
$mascot.Size = New-Object System.Drawing.Size(64, 64)
$mascot.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Zoom
$form.Controls.Add($mascot)

$mascotTitle = New-Object System.Windows.Forms.Label
$mascotTitle.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
$mascotTitle.Location = New-Object System.Drawing.Point(99, 61)
$mascotTitle.Size = New-Object System.Drawing.Size(295, 25)
$form.Controls.Add($mascotTitle)

$mascotSubtitle = New-Object System.Windows.Forms.Label
$mascotSubtitle.ForeColor = $uiMuted
$mascotSubtitle.Location = New-Object System.Drawing.Point(100, 88)
$mascotSubtitle.Size = New-Object System.Drawing.Size(295, 25)
$form.Controls.Add($mascotSubtitle)

$separator = New-Object System.Windows.Forms.Panel
$separator.BackColor = [System.Drawing.Color]::FromArgb(88, 94, 101)
$separator.Location = New-Object System.Drawing.Point(18, 124)
$separator.Size = New-Object System.Drawing.Size(384, 1)
$form.Controls.Add($separator)

$serviceHeading = New-Object System.Windows.Forms.Label
$portHeading = New-Object System.Windows.Forms.Label
$statusHeading = New-Object System.Windows.Forms.Label
$serviceHeading.Text = 'Services'
$portHeading.Text = 'Port number'
$statusHeading.Text = 'Verified status'
$statusHeading.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
foreach ($label in @($serviceHeading, $portHeading, $statusHeading)) {
    $label.ForeColor = $uiMuted
    $form.Controls.Add($label)
}
$serviceHeading.Size = New-Object System.Drawing.Size(155, 22)
$portHeading.Size = New-Object System.Drawing.Size(77, 22)
$statusHeading.Size = New-Object System.Drawing.Size(115, 22)

$serviceRows = @{}
$serviceInfo = @(
    @{ Key='Ollama'; Name='Ollama'; Port=[int]$settings.ollama.port },
    @{ Key='WebUI'; Name='Open WebUI'; Port=[int]$settings.interface.webui_port },
    @{ Key='SearXNG'; Name='SearXNG'; Port=[int]$settings.interface.searxng_port }
)
for ($i = 0; $i -lt $serviceInfo.Count; $i++) {
    $info = $serviceInfo[$i]
    $y = 139 + ($i * 30)
    $dot = New-Object System.Windows.Forms.Panel
    $dot.Location = New-Object System.Drawing.Point(22, ($y + 8))
    $dot.Size = New-Object System.Drawing.Size(9, 9)
    $dot.BackColor = $uiMuted
    $form.Controls.Add($dot)

    $nameLabel = New-Object System.Windows.Forms.Label
    $nameLabel.Text = $info.Name
    $nameLabel.Tag = 'ServiceName'
    $nameLabel.AccessibleDescription = [string]$y
    $nameLabel.Location = New-Object System.Drawing.Point(42, $y)
    $nameLabel.Size = New-Object System.Drawing.Size(155, 25)
    $form.Controls.Add($nameLabel)

    $portLabel = New-Object System.Windows.Forms.Label
    $portLabel.Text = [string]$info.Port
    $portLabel.Tag = 'ServicePort'
    $portLabel.AccessibleDescription = [string]$y
    $portLabel.ForeColor = $uiMuted
    $portLabel.Location = New-Object System.Drawing.Point(207, $y)
    $portLabel.Size = New-Object System.Drawing.Size(68, 25)
    $form.Controls.Add($portLabel)

    $valueLabel = New-Object System.Windows.Forms.Label
    $valueLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $valueLabel.Location = New-Object System.Drawing.Point(284, $y)
    $valueLabel.Size = New-Object System.Drawing.Size(115, 25)
    $form.Controls.Add($valueLabel)
    $serviceRows[$info.Key] = @{ Dot=$dot; Value=$valueLabel }
}

$activity = New-Object System.Windows.Forms.Label
$activity.ForeColor = $uiMuted
$activity.Location = New-Object System.Drawing.Point(19, 232)
$activity.Size = New-Object System.Drawing.Size(382, 26)
$activity.AutoEllipsis = $true
$form.Controls.Add($activity)

$openButton = New-Object System.Windows.Forms.Button
$openButton.Text = 'Open WebUI'
$openButton.Location = New-Object System.Drawing.Point(18, 261)
$openButton.Size = New-Object System.Drawing.Size(128, 29)
$form.Controls.Add($openButton)
$startButton = New-Object System.Windows.Forms.Button
$startButton.Text = 'Start'
$startButton.Location = New-Object System.Drawing.Point(158, 261)
$startButton.Size = New-Object System.Drawing.Size(110, 29)
$form.Controls.Add($startButton)
$stopButton = New-Object System.Windows.Forms.Button
$stopButton.Text = 'Stop'
$stopButton.Location = New-Object System.Drawing.Point(280, 261)
$stopButton.Size = New-Object System.Drawing.Size(121, 29)
$form.Controls.Add($stopButton)
foreach ($button in @($openButton, $startButton, $stopButton)) {
    $button.BackColor = $uiPanel
    $button.ForeColor = $uiText
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(106, 112, 119)
    $button.UseVisualStyleBackColor = $false
}

# Progress remains visible only during an actual Start/Stop operation.
$progressPanel = New-Object System.Windows.Forms.Panel
$progressPanel.Location = New-Object System.Drawing.Point(18, 261)
$progressPanel.Size = New-Object System.Drawing.Size(384, 49)
$progressPanel.Visible = $false
$form.Controls.Add($progressPanel)

$progressLabel = New-Object System.Windows.Forms.Label
$progressLabel.Location = New-Object System.Drawing.Point(0, 0)
$progressLabel.Size = New-Object System.Drawing.Size(380, 20)
$progressLabel.ForeColor = $uiText
$progressPanel.Controls.Add($progressLabel)

$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.Location = New-Object System.Drawing.Point(0, 25)
$progressBar.Size = New-Object System.Drawing.Size(380, 16)
$progressBar.Minimum = 0
$progressBar.Maximum = 100
$progressBar.Value = 0
$progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
$progressPanel.Controls.Add($progressBar)

# Read embedded PNG entries directly. System.Drawing.Icon decoding of these
# PNG-only ICO files works in the tray but produces corrupted larger bitmaps.
function Get-MascotPngBitmap([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 22 -or [BitConverter]::ToUInt16($bytes, 0) -ne 0 -or
        [BitConverter]::ToUInt16($bytes, 2) -ne 1) {
        throw "Invalid ICO header: $Path"
    }
    $count = [int][BitConverter]::ToUInt16($bytes, 4)
    if ($bytes.Length -lt (6 + 16 * $count)) { throw "Invalid ICO directory: $Path" }
    $bestOffset = -1
    $bestSize = 0
    $bestPixels = -1
    for ($i = 0; $i -lt $count; $i++) {
        $entry = 6 + 16 * $i
        $w = [int]$bytes[$entry]
        $h = [int]$bytes[$entry + 1]
        if ($w -eq 0) { $w = 256 }
        if ($h -eq 0) { $h = 256 }
        $size = [int64][BitConverter]::ToUInt32($bytes, $entry + 8)
        $offset = [int64][BitConverter]::ToUInt32($bytes, $entry + 12)
        if ($size -lt 8 -or $offset -lt 0 -or ($offset + $size) -gt $bytes.Length) { continue }
        # PNG signature: 89 50 4E 47 0D 0A 1A 0A
        $signature = @(137, 80, 78, 71, 13, 10, 26, 10)
        $isPng = $true
        for ($j = 0; $j -lt 8; $j++) {
            if ([int]$bytes[[int]$offset + $j] -ne $signature[$j]) { $isPng = $false; break }
        }
        if ($isPng -and ($w * $h) -gt $bestPixels) {
            $bestPixels = $w * $h
            $bestOffset = [int]$offset
            $bestSize = [int]$size
        }
    }
    if ($bestOffset -lt 0) { throw "No PNG image found in ICO: $Path" }
    $png = New-Object byte[] $bestSize
    [Array]::Copy($bytes, $bestOffset, $png, 0, $bestSize)
    $stream = New-Object System.IO.MemoryStream(,$png)
    try {
        $image = [System.Drawing.Image]::FromStream($stream)
        try {
            # Copy pixels before disposing stream; PictureBox retains the clone.
            return New-Object System.Drawing.Bitmap -ArgumentList $image
        } finally { $image.Dispose() }
    } finally { $stream.Dispose() }
}

$script:mascotBitmaps = @{}
foreach ($name in $script:mascotIcons.Keys) {
    $iconPath = Join-Path $iconDir ($name.ToLowerInvariant() + '.ico')
    $script:mascotBitmaps[$name] = Get-MascotPngBitmap $iconPath
}
$mascot.Image = $script:mascotBitmaps['Offline']

# Only the mascot display expands; the three service rows and action controls
# retain their familiar dimensions and move down together.
$script:operationLayoutVisible = $false
$script:layoutInProgress = $false
function Update-StatusLayout {
    if ($script:layoutInProgress) { return }
    $script:layoutInProgress = $true
    try {
        $w = $form.ClientSize.Width
        $h = $form.ClientSize.Height
        $extra = if ($script:operationLayoutVisible) { 58 } else { 0 }
        $baseHeight = 324 + $extra
        $growth = [math]::Max(0, $h - $baseHeight)
        $right = $w - 18
        $contentWidth = $w - 36

        $heading.Width = [math]::Max(100, $w - 150)
        $overall.Left = $w - 120
        $separator.Width = $contentWidth

        # At compact size, mascot is 64x64; grow up to native 128x128
        # while leaving the service rows, messages and buttons readable.
        $mascotSize = [int][math]::Min(128, 64 + [math]::Floor($growth / 2))
        $mascot.Size = New-Object System.Drawing.Size($mascotSize, $mascotSize)
        $mascot.Left = [int](($w - $mascotSize) / 2)
        $mascot.Top = 51
        if ($growth -lt 135) {
            $mascot.Left = 20
            # Keep the captions to the right of the image as it grows.
            $captionLeft = $mascot.Right + 15
            $mascotTitle.Left = $captionLeft
            $mascotTitle.Top = 61
            $mascotSubtitle.Left = $captionLeft
            $mascotSubtitle.Top = 88
            $mascotTitle.Width = $right - $captionLeft
            $mascotSubtitle.Width = $right - $captionLeft
        } else {
            # When enlarged, give the robot its own centered area.
            $mascotTitle.Left = 18
            $mascotTitle.Top = 51 + $mascotSize + 4
            $mascotSubtitle.Left = 18
            $mascotSubtitle.Top = $mascotTitle.Top + 26
            $mascotTitle.Width = $contentWidth
            $mascotSubtitle.Width = $contentWidth
            $mascotTitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
            $mascotSubtitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
        }
        if ($growth -lt 135) {
            $mascotTitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
            $mascotSubtitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
        }
        # Reserve enough space for both centered captions when expanding.
        $separator.Top = 124 + $growth
        $headingTop = $separator.Bottom + 5
        $serviceHeading.Location = New-Object System.Drawing.Point(42, $headingTop)
        $portHeading.Location = New-Object System.Drawing.Point(($w - 213), $headingTop)
        $statusHeading.Location = New-Object System.Drawing.Point(($w - 136), $headingTop)
        $serviceShift = $growth + 24
        foreach ($i in 0..2) {
            $key = @('Ollama','WebUI','SearXNG')[$i]
            $row = $serviceRows[$key]
            $row.Dot.Top = 147 + ($i * 30) + $serviceShift
            $row.Value.Top = 139 + ($i * 30) + $serviceShift
            $row.Value.Left = $w - 136
        }
        # Move the other service labels as a group (they were not stored in the map).
        foreach ($control in $form.Controls) {
            if ($control -is [System.Windows.Forms.Label] -and $control.Tag -eq 'ServiceName') {
                $control.Top = [int]$control.AccessibleDescription + $serviceShift
            }
            if ($control -is [System.Windows.Forms.Label] -and $control.Tag -eq 'ServicePort') {
                $control.Top = [int]$control.AccessibleDescription + $serviceShift
                $control.Left = $w - 213
            }
        }
        $activity.Top = 232 + $serviceShift
        $activity.Width = $contentWidth
        $progressPanel.Top = 261 + $serviceShift
        $progressPanel.Width = $contentWidth
        $progressLabel.Width = $contentWidth
        $progressBar.Width = $contentWidth - 4
        $buttonTop = 261 + $serviceShift + $extra
        $openButton.Top = $buttonTop
        $startButton.Top = $buttonTop
        $stopButton.Top = $buttonTop
        $stopButton.Left = $w - 140
        $startButton.Left = $stopButton.Left - 122
    } finally {
        $script:layoutInProgress = $false
    }
}
function Set-OperationLayout([bool]$Show) {
    if ($script:operationLayoutVisible -ne $Show) {
        $script:operationLayoutVisible = $Show
        $delta = if ($Show) { 58 } else { -58 }
        $form.ClientSize = New-Object System.Drawing.Size($form.ClientSize.Width, ($form.ClientSize.Height + $delta))
    }
    $progressPanel.Visible = $Show
    Update-StatusLayout
}
$form.add_Resize({ Update-StatusLayout })
Update-StatusLayout

function Set-ActionButtons([bool]$Enabled) {
    $startItem.Enabled = $Enabled; $stopItem.Enabled = $Enabled
    $startButton.Enabled = $Enabled; $stopButton.Enabled = $Enabled
}

function Get-ConfirmedCount {
    if (-not $script:latest -or $script:lastChecked -lt $script:startedAt) { return 0 }
    $target = if ($script:operationName -eq 'Start') { 'Running' } else { 'Unavailable' }
    $count = 0
    foreach ($name in @('Ollama', 'WebUI', 'SearXNG')) {
        if ([string]$script:latest.$name -eq $target) { $count++ }
    }
    return $count
}

function Set-MascotState([string]$State) {
    if ($script:currentIconState -eq $State) { return }
    $tray.Icon = $script:mascotIcons[$State]
    $form.Icon = $script:mascotIcons[$State]
    $mascot.Image = $script:mascotBitmaps[$State]
    $script:currentIconState = $State
}

# Optional activity contract. No fake inference from HTTP health:
# a producer may atomically write {"state":"Thinking","checkedAt":"ISO-8601 timestamp"}.
# Fresh activity expires after 10 seconds; Ready/Offline then take precedence again.
function Read-ActivitySignal {
    $now = Get-Date
    if (($now - $script:lastActivityRead).TotalMilliseconds -lt 1000) { return }
    $script:lastActivityRead = $now
    $script:activityState = ''
    if (-not (Test-Path -LiteralPath $activityFile)) { return }
    try {
        $data = Get-Content -LiteralPath $activityFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $stamp = [datetime]::Parse([string]$data.checkedAt)
        $age = ($now - $stamp).TotalSeconds
        $allowed = @('Thinking','Typing','Working','Loading','Analysing','Updating','Syncing','File-Operation','Scanning','Idle','Warning','Disconnected','Busy','Maintenance','Do-Not-Disturb')
        if ($age -ge -5 -and $age -le 10 -and $allowed -contains [string]$data.state) {
            $script:activityState = [string]$data.state
        }
    } catch {
        # Invalid/partially written activity data is ignored.
    }
}

function Get-MascotState {
    if ($script:phase -eq 'Executing' -or $script:phase -eq 'Verifying') {
        if ($script:operationName -eq 'Start') { return 'Starting' }
        return 'Stopping'
    }
    if ($script:operationFailed) { return 'Error' }
    if ($script:latest -and $script:latest.Ollama -eq 'Running' -and
        $script:latest.WebUI -eq 'Running' -and $script:latest.SearXNG -eq 'Running') {
        $script:everReady = $true
        if ($script:activityState) { return $script:activityState }
        return 'Ready'
    }
    # An intentional Stop is offline, not a crash. If services previously
    # reached Ready in this tray session, an unexpected loss is an error.
    if ($script:desiredState -eq 'Offline') { return 'Offline' }
    if ($script:everReady -or $script:desiredState -eq 'Running') { return 'Error' }
    return 'Offline' # Initial unknown/offline state is not automatically a fault.
}

function Finish-Operation([string]$Result, [bool]$Success) {
    $script:phase = 'Complete'
    $script:message = $Result
    $script:operationFailed = -not $Success
    if ($Success) { $script:desiredState = $(if ($script:operationName -eq 'Start') { 'Running' } else { 'Offline' }) }
    # A failed command must never display a falsely complete progress bar.
    if ($Success) {
        $script:progressCount = 3
        $script:displayPercent = 100.0
    }
    $progressBar.Value = [int][math]::Floor($script:displayPercent)
    $progressLabel.Text = if ($Success) { '100% - Complete (3 of 3 confirmed)' } else { "Incomplete - $([int][math]::Floor($script:displayPercent))% estimated" }
    $script:completeUntil = (Get-Date).AddSeconds(4)
    Set-ActionButtons $true
}

function Update-View {
    $mascotState = Get-MascotState
    $overall.Text = if ($mascotState -eq 'Ready' -or $script:activityState -and $script:latest) { 'Online' } elseif ($mascotState -eq 'Offline') { 'Offline' } elseif ($mascotState -eq 'Error') { 'Attention' } else { $mascotState }
    $overall.ForeColor = if ($overall.Text -eq 'Online') { $uiGreen } elseif ($overall.Text -eq 'Attention') { $uiRed } else { $uiMuted }
    $mascotTitle.Text = $mascotState
    $mascotSubtitle.Text = if ($mascotState -eq 'Ready') { 'Waiting for activity' } elseif ($mascotState -eq 'Thinking') { 'Processing your request' } elseif ($mascotState -eq 'Typing') { 'Generating a response' } elseif ($mascotState -eq 'Offline') { 'Workstation is offline' } elseif ($mascotState -eq 'Error') { 'Check the service statuses below' } else { 'Workstation activity' }

    foreach ($key in @('Ollama','WebUI','SearXNG')) {
        $value = if ($script:latest) { [string]$script:latest.$key } else { 'Checking...' }
        $serviceRows[$key].Value.Text = $value
        $color = if ($value -eq 'Running') { $uiGreen } elseif ($value -eq 'Unavailable') { $uiRed } else { $uiAmber }
        $serviceRows[$key].Dot.BackColor = $color
        $serviceRows[$key].Value.ForeColor = $color
    }
    if ($script:phase -eq 'Executing' -or $script:phase -eq 'Verifying') {
        $tray.Text = if ($script:operationName -eq 'Start') { 'AI Workstation - starting' } else { 'AI Workstation - stopping' }
        $progressBar.Value = [int][math]::Floor($script:displayPercent)
        $progressLabel.Text = "$($script:operationName) - $([int][math]::Floor($script:displayPercent))% estimated ($($script:progressCount)/3 confirmed)"
    } elseif (-not $script:latest) {
        $tray.Text = 'AI Workstation - monitor unavailable'
    } elseif ($script:latest.Ollama -eq 'Running' -and $script:latest.WebUI -eq 'Running' -and $script:latest.SearXNG -eq 'Running') {
        $tray.Text = 'AI Workstation - running'
    } else {
        $tray.Text = 'AI Workstation - services unavailable'
    }
    $activity.Text = $script:message
    if ($script:phase -eq 'Idle' -and -not $script:monitorProblem -and $script:latest) {
        $activity.Text = 'Last checked ' + $script:lastChecked.ToString('HH:mm:ss')
    }
    Set-MascotState $mascotState
}

function Begin-Operation([string]$Action) {
    if ($script:phase -eq 'Executing' -or $script:phase -eq 'Verifying') { return }
    try {
        $script:operation = Start-HiddenScript $serviceScript ('-Action ' + $Action)
        $script:operationName = $Action
        $script:operationFailed = $false
        $script:desiredState = $(if ($Action -eq 'Start') { 'Running' } else { 'Offline' })
        $script:startedAt = Get-Date
        $script:deadline = $script:startedAt.AddSeconds($(if ($Action -eq 'Start') { 150 } else { 90 }))
        $script:phase = 'Executing'
        $script:progressCount = 0
        $script:displayPercent = 0.0
        $script:lastAnimationTick = Get-Date
        $progressBar.Value = 0
        $script:message = "$Action command running; waiting for confirmed service changes."
        Set-ActionButtons $false
        Set-OperationLayout $true
        Update-View
    } catch {
        $script:phase = 'Idle'
        $script:operationFailed = $true
        $script:message = 'Unable to launch operation: ' + $_.Exception.Message
        Set-ActionButtons $true
        Set-OperationLayout $false
        Update-View
    }
}

$openAction = { Start-Process $webUrl }
$showAction = { Update-View; $form.Show(); $form.WindowState = 'Normal'; $form.Activate() }
$openItem.add_Click($openAction)
$openButton.add_Click($openAction)
$startItem.add_Click({ Begin-Operation 'Start' })
$startButton.add_Click({ Begin-Operation 'Start' })
$stopItem.add_Click({ Begin-Operation 'Stop' })
$stopButton.add_Click({ Begin-Operation 'Stop' })
$statusItem.add_Click($showAction)
$tray.add_DoubleClick($showAction)
$form.add_FormClosing({
    if ($_.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
        $_.Cancel = $true
        $form.Hide()
    }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200
$timer.add_Tick({
    try {
    $now = Get-Date
    # Read status at most once per second; animate smoothly five times a second.
    if (($now - $script:lastMonitorRead).TotalMilliseconds -ge 1000) {
        $script:lastMonitorRead = $now
        $script:monitorProblem = ''
        if (Test-Path -LiteralPath $statusFile) {
        try {
            $snapshot = Get-Content -LiteralPath $statusFile -Raw | ConvertFrom-Json
            $stamp = [datetime]::Parse([string]$snapshot.CheckedAt)
            if (($now - $stamp).TotalSeconds -ge -5 -and ($now - $stamp).TotalSeconds -le 20) {
                $script:lastChecked = $stamp
                $script:latest = $snapshot
            } else {
                $script:latest = $null
                $script:monitorProblem = 'Monitor data is stale.'
            }
        } catch {
            $script:latest = $null
            $script:monitorProblem = 'Waiting for valid monitor data.'
        }
    } else {
        $script:latest = $null
        $script:monitorProblem = 'Waiting for first monitor check.'
    }
        if ($script:monitor -and $script:monitor.HasExited) {
            $script:latest = $null
            $script:monitorProblem = 'Monitor stopped unexpectedly. Restart controller.'
        }
    }

    if ($script:phase -eq 'Executing' -or $script:phase -eq 'Verifying') {
        if ($script:operation -and $script:operation.HasExited) {
            $code = $script:operation.ExitCode
            $script:operation.Dispose()
            $script:operation = $null
            if ($code -ne 0) {
                Finish-Operation "$($script:operationName) failed (exit $code). See runtime\Workstation.log." $false
            } else {
                $script:phase = 'Verifying'
            }
        }
        if ($script:phase -eq 'Executing' -or $script:phase -eq 'Verifying') {
            $count = Get-ConfirmedCount
            $script:progressCount = $count
            # Estimated progress, never an assertion about internal service loading.
            # Confirmed checkpoints raise the lower bound. Between checkpoints,
            # an easing curve approaches a ceiling, leaving room for verification.
            $elapsed = [math]::Max(0.0, ($now - $script:startedAt).TotalSeconds)
            $floors = @(0.0, 33.0, 66.0, 97.0)
            $ceilings = @(31.0, 64.0, 96.0, 99.0)
            $floor = $floors[$count]
            $ceiling = $ceilings[$count]
            $estimate = $floor + ($ceiling - $floor) * (1.0 - [math]::Exp(-$elapsed / 14.0))
            $desired = [math]::Max($script:displayPercent, $estimate)
            # Limit visual acceleration; confirmed checkpoints may move faster,
            # but never backwards. Progress may pause near its ceiling.
            $dt = [math]::Min(1.0, [math]::Max(0.0, ($now - $script:lastAnimationTick).TotalSeconds))
            $script:lastAnimationTick = $now
            $script:displayPercent = [math]::Min(99.0, [math]::Max($script:displayPercent, [math]::Min($desired, $script:displayPercent + 22.0 * $dt)))
            if ($script:phase -eq 'Verifying' -and $count -eq 3) {
                $verb = if ($script:operationName -eq 'Start') { 'running' } else { 'unavailable' }
                Finish-Operation "Success: all three services confirmed $verb." $true
            } elseif ($now -ge $script:deadline) {
                Finish-Operation "$($script:operationName) timed out. Check runtime\Workstation.log and service statuses." $false
            } else {
                $phaseText = if ($script:phase -eq 'Executing') { 'Command running' } else { 'Verifying services' }
                $script:message = "$phaseText - $count of 3 confirmed."
                if ($script:monitorProblem) { $script:message = $script:monitorProblem }
            }
        }
    } elseif ($script:phase -eq 'Complete' -and $now -ge $script:completeUntil) {
        $script:phase = 'Idle'
        $script:operationName = ''
        Set-OperationLayout $false
    } elseif ($script:phase -eq 'Idle' -and $script:monitorProblem) {
        $script:message = $script:monitorProblem
    }
    Read-ActivitySignal
    Update-View
    } catch {
        Write-TrayError -ErrorRecord $_
    }
})

$exitItem.add_Click({ [AIWorkstationTrayLifecycleDiagnostics]::Write("EXIT_REQUESTED", "Exit menu selected."); $context.ExitThread() })
try {
    # Bind the monitor to this exact tray process (PID plus creation time).
    $trayStartUtcTicks = (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().Ticks
    $monitorArguments = '-ParentProcessId ' + $PID + ' -ParentStartUtcTicks ' + $trayStartUtcTicks
    $script:monitor = Start-HiddenScript $monitorScript $monitorArguments
    Update-View
    $tray.Visible = $true
    $timer.Start()
    [AIWorkstationTrayLifecycleDiagnostics]::Write('MESSAGE_LOOP_ENTER', 'Entering Windows Forms message loop.')
    try {
        [System.Windows.Forms.Application]::Run($context)
        [AIWorkstationTrayLifecycleDiagnostics]::Write('MESSAGE_LOOP_RETURN', 'Windows Forms message loop returned normally.')
    } catch {
        [AIWorkstationTrayLifecycleDiagnostics]::Write('MESSAGE_LOOP_EXCEPTION', $_.ToString())
        throw
    }
} finally {
    [AIWorkstationTrayLifecycleDiagnostics]::Write('CLEANUP_BEGIN', 'Tray cleanup started.')
    $timer.Stop()
    if ($script:monitor -and -not $script:monitor.HasExited) {
        Stop-Process -Id $script:monitor.Id -Force -ErrorAction SilentlyContinue
    }
    # Deliberately do not stop an in-progress Start/Stop operation.
    $tray.Visible = $false
    $timer.Dispose(); $tray.Dispose(); $menu.Dispose(); $form.Dispose()
    foreach ($bitmap in $script:mascotBitmaps.Values) { $bitmap.Dispose() }
    foreach ($icon in $script:mascotIcons.Values) { $icon.Dispose() }
    if ($script:ownsInstance) { $script:instanceMutex.ReleaseMutex() }
    $script:instanceMutex.Dispose()
    [AIWorkstationTrayLifecycleDiagnostics]::Write('CLEANUP_COMPLETE', 'Tray cleanup finished.')
}
