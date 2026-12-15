# AI Workstation Tray - the robot in the notification area and its one window (Status, Wiring,
# Live activity, Toolbox, Health). Windows PowerShell 5.1.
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
    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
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
    if (-not $config.docker.webui_container -or -not $config.docker.searxng_container) {
        throw 'config.json is missing required Docker settings.'
    }
    foreach ($port in @($config.interface.webui_port, $config.interface.searxng_port)) {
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
    # Already running: ask the running robot to show its window (it checks every 200 ms), then leave.
    $showRequest = Join-Path $runtimeDir 'signals\show-window.json'
    try {
        [System.IO.Directory]::CreateDirectory((Split-Path $showRequest)) | Out-Null
        [System.IO.File]::WriteAllText($showRequest, '{"tab":"Status"}')
    } catch { }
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
function Add-MemoryDashboardMenuItem($trayMenu, $memoryConfig) {
    $dashboardUri = $null
    if (-not [uri]::TryCreate([string]$memoryConfig.dashboard_url, [UriKind]::Absolute, [ref]$dashboardUri)) { return }
    if ($dashboardUri.Scheme -notin @('http', 'https') -or !$dashboardUri.IsLoopback -or $dashboardUri.UserInfo) { return }

    $item = $trayMenu.Items.Add('Open Memory Dashboard')
    $item.Tag = $dashboardUri.AbsoluteUri
    $item.add_Click({
        param($sender, $eventArgs)
        try {
            Start-Process -FilePath ([string]$sender.Tag) -ErrorAction Stop
        } catch {
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'AI Workstation Memory Dashboard') | Out-Null
        }
    })
}

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$openItem = $menu.Items.Add('Open WebUI')
$startItem = $menu.Items.Add('Start AI Workstation')
$stopItem = $menu.Items.Add('Stop AI Workstation')
[void]$menu.Items.Add('-')
$statusItem = $menu.Items.Add('Open AWC window (or double-click the robot)')
# The control panel's tabs (Wiring, Live activity, Toolbox, Health) live in the robot's window,
# after Status. AWC-ControlPanel.ps1 is loaded into its own module once the window exists, so
# its names cannot clash with the tray's. Open-ControlPanel shows the window on a given tab.
$panelScript = Join-Path $root 'AWC-ControlPanel.ps1'
$script:panelModule = $null
function Open-ControlPanel([string]$Tab = 'Status') {
    Update-View
    $form.Show(); if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
    # The launcher starts this process hidden, and Windows applies that to the first ShowWindow
    # call, so show it explicitly as well (SW_SHOW), then bring it to the front.
    [void][AIWorkstationTaskbar]::ShowWindow($form.Handle, 5)
    [void][AIWorkstationTaskbar]::SetForegroundWindow($form.Handle)
    $form.Activate()
    if ($Tab -eq 'Status') { $mainTabs.SelectedTab = $statusPage }
    if ($script:panelModule) {
        try {
            & $script:panelModule { param($t) Start-AWCPanel; if ($t -ne 'Status') { Select-AWCPanelTab $t } } $Tab
        } catch { Write-TrayError -ErrorRecord $_ }
    }
}
Add-MemoryDashboardMenuItem $menu $settings.mem0
# Updates run in a visible window that explains each step and asks before installing.
$updateScript = Join-Path $root 'Update-AWC.ps1'
if (Test-Path -LiteralPath $updateScript) {
    $updateItem = $menu.Items.Add('Check for updates')
    $updateItem.add_Click({
        try {
            Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -NoExit -File "' + $updateScript + '"') -ErrorAction Stop
        } catch {
            Write-TrayError -ErrorRecord $_
        }
    })
}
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
$form.Text = 'AI Workstation'
$optionalServices = @()
foreach ($item in @(
    @{ Key='OpenHands'; Name='OpenHands'; Config=$settings.openhands },
    @{ Key='Mem0'; Name='Memory (Mem0)'; Config=$settings.mem0 }
)) {
    $uri = $null
    if ([uri]::TryCreate([string]$item.Config.health_url, [UriKind]::Absolute, [ref]$uri) -and
        $uri.IsLoopback -and !$uri.UserInfo -and $uri.Scheme -in @('http', 'https')) {
        $optionalServices += @{ Key=$item.Key; Name=$item.Name; Port=$uri.Port; Uri=$uri; State='Checking' }
    }
}
# Optional safety tier: two Linux VM containers (stack\compose.yaml).
# The QEMU AI-Lab VM was archived on 6 December 2026; these replace it.
$vmScript = Join-Path $root 'Set-AWCVM.ps1'
if (Test-Path -LiteralPath $vmScript) {
    $optionalServices += @{ Key='VM'; Name='Persistent VM'; Port='None'; Container='awc-vm-persistent'; VM='Persistent'; State='Checking'; Internet=$false }
    $optionalServices += @{ Key='VMNonPersistent'; Name='Non-Persistent VM'; Port='None'; Container='awc-vm-nonpersistent'; VM='Non-Persistent'; State='Checking'; Internet=$false }
}

# VM menus: plain-language controls for the optional safety tier.
# Each VM gets its own submenu; ticks and the status rows show whether internet is on.
$script:vmOperation = $null
$script:vmOperationItem = $null
$script:vmOperationAction = ''
$script:vmRefreshUntil = [datetime]::MinValue
$vmMenus = @{}
function Start-VMAction($Item, [string]$Action) {
    if ($script:vmOperation -and !$script:vmOperation.HasExited) {
        $tray.ShowBalloonTip(3000, 'AI Workstation VM', 'Still finishing the last VM change. Try again in a moment.', [System.Windows.Forms.ToolTipIcon]::Info)
        return
    }
    try {
        if ($script:vmOperation) { $script:vmOperation.Dispose() }
        $script:vmOperation = Start-HiddenScript $vmScript ('-Action ' + $Action + ' -VM ' + $Item.VM)
        $script:vmOperationItem = $Item
        $script:vmOperationAction = $Action
        $Item.Pending = switch ($Action) {
            'InternetOn' { 'Switching' }
            'InternetOff' { 'Switching' }
            'Reset' { 'Erasing' }
            'On' { 'Starting' }
            'Off' { 'Stopping' }
            default { '' }
        }
        Update-VMMenus
    } catch {
        Write-TrayError -ErrorRecord $_
    }
}
function Update-VMOperation {
    $op = $script:vmOperation
    if (!$op -or !$op.HasExited) { return }
    $item = $script:vmOperationItem
    $ok = $op.ExitCode -eq 0
    $op.Dispose()
    $script:vmOperation = $null
    $item.Pending = ''
    $name = $item.Name
    $text = if (!$ok) {
        "That didn't work for the $name. Details are in runtime\Workstation.log."
    } else {
        switch ($script:vmOperationAction) {
            'InternetOn' { $item.Internet = $true; "Internet is now ON for the $name." }
            'InternetOff' { $item.Internet = $false; "Internet is now OFF for the $name." }
            'Reset' { $item.Internet = $false; "The $name has been erased and restarted. Internet is off." }
            'CopyFiles' { "Copied the $name files to Documents\AWC VM Files." }
            'On' { $item.Internet = $false; "The $name is on. Internet is off." }
            'Off' { "The $name is off." }
        }
    }
    $icon = if ($ok) { [System.Windows.Forms.ToolTipIcon]::Info } else { [System.Windows.Forms.ToolTipIcon]::Warning }
    $tray.ShowBalloonTip(5000, 'AI Workstation VM', $text, $icon)
    # Confirm the new state with Docker for the next few seconds, even with the window closed.
    $script:vmRefreshUntil = (Get-Date).AddSeconds(12)
    $script:optionalNextCheck = [datetime]::MinValue
    Update-VMMenus
}
function Get-VMStatusText($Item) {
    if ($Item.Pending) { return $Item.Pending + '...' }
    if ($Item.State -in @('Stopped','Not installed')) { return 'Off' }
    if ($Item.State -ne 'Ready') { return $Item.State }
    if ($Item.Internet) { return 'Internet on' }
    return 'No internet'
}
function Update-VMMenus {
    foreach ($item in $optionalServices | Where-Object VM) {
        $m = $vmMenus[$item.Key]
        if (!$m) { continue }
        $known = $item.State -eq 'Ready'
        $m.Root.Text = $item.Name + ' - ' + (Get-VMStatusText $item)
        $m.On.Checked = $known -and $item.Internet
        $m.Off.Checked = $known -and !$item.Internet
        $idle = !$item.Pending -and $known
        foreach ($entry in @($m.On, $m.Off, $m.Copy, $m.Reset)) { $entry.Enabled = $idle }
        # One switch: Turn on when it is off, Turn off when it is running. Everything else is greyed out while off.
        $m.Power.Text = if ($known) { 'Turn off' } else { 'Turn on' }
        $m.Power.Enabled = !$item.Pending -and $item.State -ne 'Checking'
    }
}
$vmItems = @($optionalServices | Where-Object VM)
function Get-VMItemByTag($Sender) { $optionalServices | Where-Object { $_.Key -eq $Sender.Tag } | Select-Object -First 1 }
foreach ($vmItem in $vmItems) {
    $sbRoot = New-Object System.Windows.Forms.ToolStripMenuItem($vmItem.Name)
    $sbPower = New-Object System.Windows.Forms.ToolStripMenuItem('Turn on')
    $sbOn = New-Object System.Windows.Forms.ToolStripMenuItem('Internet on')
    $sbOff = New-Object System.Windows.Forms.ToolStripMenuItem('Internet off')
    $sbCopy = New-Object System.Windows.Forms.ToolStripMenuItem('Copy its files to Documents')
    $sbResetText = if ($vmItem.VM -eq 'Non-Persistent') { 'Wipe it now' } else { 'Reset (erase everything in it)' }
    $sbReset = New-Object System.Windows.Forms.ToolStripMenuItem($sbResetText)
    foreach ($entry in @($sbPower, $sbOn, $sbOff, $sbCopy, $sbReset)) { $entry.Tag = $vmItem.Key }
    [void]$sbRoot.DropDownItems.Add($sbPower)
    [void]$sbRoot.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $sbPower.add_Click({
        $target = Get-VMItemByTag $this
        Start-VMAction $target $(if ($target.State -eq 'Ready') { 'Off' } else { 'On' })
    })
    [void]$sbRoot.DropDownItems.Add($sbOn)
    [void]$sbRoot.DropDownItems.Add($sbOff)
    [void]$sbRoot.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void]$sbRoot.DropDownItems.Add($sbCopy)
    [void]$sbRoot.DropDownItems.Add($sbReset)
    $sbOn.add_Click({ Start-VMAction (Get-VMItemByTag $this) 'InternetOn' })
    $sbOff.add_Click({ Start-VMAction (Get-VMItemByTag $this) 'InternetOff' })
    $sbCopy.add_Click({ Start-VMAction (Get-VMItemByTag $this) 'CopyFiles' })
    $sbReset.add_Click({
        $target = Get-VMItemByTag $this
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "Erase everything in the $($target.Name) and start it fresh? Copy any files you want to keep first.",
            'Reset VM', 'YesNo', 'Warning')
        if ($answer -eq 'Yes') { Start-VMAction $target 'Reset' }
    })
    $vmMenus[$vmItem.Key] = @{ Root=$sbRoot; Power=$sbPower; On=$sbOn; Off=$sbOff; Copy=$sbCopy; Reset=$sbReset }
    $menu.Items.Insert($menu.Items.IndexOf($exitItem), $sbRoot)
}
if ($vmItems.Count) {
    # Where finished files land, and a plain record of everything run in a VM.
    $outputsItem = New-Object System.Windows.Forms.ToolStripMenuItem('Open AWC Outputs folder')
    $outputsItem.add_Click({
        $chosen = [Environment]::GetEnvironmentVariable('AWC_OUTPUTS', 'User')
        $folder = if ($chosen) { $chosen } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AWC Outputs' }
        [System.IO.Directory]::CreateDirectory($folder) | Out-Null
        Start-Process explorer.exe -ArgumentList ('"' + $folder + '"')
    })
    $menu.Items.Insert($menu.Items.IndexOf($exitItem), $outputsItem)
    $menu.Items.Insert($menu.Items.IndexOf($exitItem), (New-Object System.Windows.Forms.ToolStripSeparator))
    Update-VMMenus
}
$optionalHeight = 30 * $optionalServices.Count
$script:optionalNextCheck = [datetime]::MinValue
$optionalHttp = $null
if ($optionalServices | Where-Object Uri) {
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $false
    $optionalHttp = New-Object System.Net.Http.HttpClient($handler)
    $optionalHttp.Timeout = [TimeSpan]::FromSeconds(3)
}

function Start-ContainerProbe($Item, [datetime]$Now) {
    # One docker call reports both the state and the networks; 'bridge' means internet is on.
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = 'docker.exe'
    $info.Arguments = 'inspect -f "{{.State.Status}} {{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}" ' + $Item.Container
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    try {
        $Item.Process = [System.Diagnostics.Process]::Start($info)
        $Item.Deadline = $Now.AddSeconds(6)
    } catch [System.ComponentModel.Win32Exception] {
        $Item.State = 'Unavailable'
    }
}

function Update-OptionalServices([datetime]$Now) {
    foreach ($item in $optionalServices) {
        if ($item.Task -and $item.Task.IsCompleted) {
            $item.State = 'Unreachable'
            if ($item.Task.Status -eq 'RanToCompletion') {
                $response = $item.Task.Result
                if ($response.IsSuccessStatusCode) { $item.State = 'Ready' }
                $response.Dispose()
            } elseif ($item.Task.IsFaulted) {
                [void]$item.Task.Exception
            }
            $item.Task = $null
        }
        if ($item.Process -and ($item.Process.HasExited -or $Now -ge $item.Deadline)) {
            $item.State = 'Unavailable'
            if ($item.Process.HasExited) {
                if ($item.Process.ExitCode -eq 0) {
                    $words = $item.Process.StandardOutput.ReadToEnd().Trim() -split '\s+'
                    $item.Internet = $words -contains 'bridge'
                    $item.State = switch ($words[0]) {
                        'running' { 'Ready' }
                        'restarting' { 'Restarting' }
                        default { 'Stopped' }
                    }
                } else {
                    $item.State = 'Not installed'
                }
            } else {
                try { $item.Process.Kill() } catch [InvalidOperationException] {}
            }
            $item.Process.Dispose()
            $item.Process = $null
        }
    }
    $refreshing = $Now -lt $script:vmRefreshUntil -or $script:vmOperation
    if ($Now -lt $script:optionalNextCheck -or (!$form.Visible -and !$menu.Visible -and !$refreshing)) { return }
    $script:optionalNextCheck = $Now.AddSeconds($(if ($refreshing) { 2 } else { 5 }))
    foreach ($item in $optionalServices) {
        if ($item.Uri -and !$item.Task) {
            $item.Task = $optionalHttp.GetAsync($item.Uri, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        } elseif ($item.Container -and !$item.Process -and !$item.Pending) {
            Start-ContainerProbe $item $Now
        }
    }
}
# One window for everything: the Status tab (below), then the control panel's tabs (Wiring,
# Live activity, Toolbox, Health), which AWC-ControlPanel.ps1 adds when the tray starts.
$form.ClientSize = New-Object System.Drawing.Size(1000, 760)
$form.StartPosition = 'CenterScreen'
# Resizable, with the original compact dimensions as the minimum.
$form.FormBorderStyle = 'Sizable'
$form.MaximizeBox = $true
$form.MinimumSize = New-Object System.Drawing.Size(780, (420 + $optionalHeight))
$form.BackColor = $uiBg
$form.ForeColor = $uiText
$form.Font = New-Object System.Drawing.Font('Segoe UI', 10)
# The window's tabs. Outside high contrast mode a small TabControl subclass paints the whole tab
# strip in the charcoal theme (the stock control leaves a white strip and frame); the chosen tab is
# lit and underlined in blue.
if (-not ('AWCDarkTabs' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System.Drawing;
using System.Windows.Forms;
public class AWCDarkTabs : TabControl {
    public Color Strip = Color.FromArgb(40, 43, 47), Page = Color.FromArgb(53, 57, 62), Accent = Color.FromArgb(130, 180, 236);
    public Color Ink = Color.FromArgb(238, 240, 242), Muted = Color.FromArgb(185, 192, 200);
    public AWCDarkTabs() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        SizeMode = TabSizeMode.Fixed; ItemSize = new Size(118, 32);
    }
    protected override void OnPaint(PaintEventArgs e) {
        using (var b = new SolidBrush(Page)) e.Graphics.FillRectangle(b, ClientRectangle);
        using (var b = new SolidBrush(Strip)) e.Graphics.FillRectangle(b, 0, 0, Width, ItemSize.Height + 2);
        for (int i = 0; i < TabCount; i++) {
            Rectangle r = GetTabRect(i); bool on = i == SelectedIndex;
            using (var b = new SolidBrush(on ? Page : Strip)) e.Graphics.FillRectangle(b, r);
            if (on) using (var b = new SolidBrush(Accent)) e.Graphics.FillRectangle(b, r.X, r.Bottom - 3, r.Width, 3);
            TextRenderer.DrawText(e.Graphics, TabPages[i].Text, Font, r, on ? Ink : Muted,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
        }
        if (Focused && SelectedIndex >= 0) {
            Rectangle f = GetTabRect(SelectedIndex); f.Inflate(-4, -5);
            ControlPaint.DrawFocusRectangle(e.Graphics, f, Ink, Page);
        }
    }
}
'@
}
$mainTabs = if ([System.Windows.Forms.SystemInformation]::HighContrast) { New-Object System.Windows.Forms.TabControl } else { New-Object AWCDarkTabs }
$mainTabs.Dock = 'Fill'
$mainTabs.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($mainTabs)
$statusPage = New-Object System.Windows.Forms.TabPage('Status')
$statusPage.BackColor = $uiBg; $statusPage.ForeColor = $uiText
$statusPage.Font = New-Object System.Drawing.Font('Segoe UI', 10)
[void]$mainTabs.TabPages.Add($statusPage)
# The status content keeps a readable width, centred on the page.
$statusBox = New-Object System.Windows.Forms.Panel
$statusBox.BackColor = $uiBg
$statusPage.Controls.Add($statusBox)

$heading = New-Object System.Windows.Forms.Label
$heading.Text = 'AI Workstation'
$heading.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
$heading.Location = New-Object System.Drawing.Point(18, 15)
$heading.Size = New-Object System.Drawing.Size(280, 28)
$statusBox.Controls.Add($heading)

$overall = New-Object System.Windows.Forms.Label
$overall.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$overall.Location = New-Object System.Drawing.Point(300, 17)
$overall.Size = New-Object System.Drawing.Size(102, 25)
$overall.ForeColor = $uiMuted
$statusBox.Controls.Add($overall)

$mascot = New-Object System.Windows.Forms.PictureBox
$mascot.Location = New-Object System.Drawing.Point(20, 51)
$mascot.Size = New-Object System.Drawing.Size(64, 64)
$mascot.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Zoom
$statusBox.Controls.Add($mascot)

$mascotTitle = New-Object System.Windows.Forms.Label
$mascotTitle.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
$mascotTitle.Location = New-Object System.Drawing.Point(99, 61)
$mascotTitle.Size = New-Object System.Drawing.Size(295, 25)
$statusBox.Controls.Add($mascotTitle)

$mascotSubtitle = New-Object System.Windows.Forms.Label
$mascotSubtitle.ForeColor = $uiMuted
$mascotSubtitle.Location = New-Object System.Drawing.Point(100, 88)
$mascotSubtitle.Size = New-Object System.Drawing.Size(295, 34)
$statusBox.Controls.Add($mascotSubtitle)

$separator = New-Object System.Windows.Forms.Panel
$separator.BackColor = [System.Drawing.Color]::FromArgb(88, 94, 101)
$separator.Location = New-Object System.Drawing.Point(18, 124)
$separator.Size = New-Object System.Drawing.Size(384, 1)
$statusBox.Controls.Add($separator)

$serviceHeading = New-Object System.Windows.Forms.Label
$portHeading = New-Object System.Windows.Forms.Label
$statusHeading = New-Object System.Windows.Forms.Label
$serviceHeading.Text = 'Services'
$portHeading.Text = 'Port'
$statusHeading.Text = 'Verified status'
$statusHeading.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
foreach ($label in @($serviceHeading, $portHeading, $statusHeading)) {
    $label.ForeColor = $uiMuted
    $statusBox.Controls.Add($label)
}
$serviceHeading.Size = New-Object System.Drawing.Size(155, 22)
$portHeading.Size = New-Object System.Drawing.Size(77, 22)
$statusHeading.Size = New-Object System.Drawing.Size(115, 22)

$serviceRows = @{}
$serviceInfo = @(
    @{ Key='Ollama'; Name=$(if ($settings.engine -eq 'ollama') { 'Ollama' } else { 'Model (llama.cpp)' }); Port=$(if ($settings.engine -eq 'ollama') { [int]$settings.ollama.port } else { 11435 }) },
    @{ Key='WebUI'; Name='Open WebUI'; Port=[int]$settings.interface.webui_port },
    @{ Key='SearXNG'; Name='SearXNG'; Port=[int]$settings.interface.searxng_port }
)
$serviceInfo += $optionalServices
for ($i = 0; $i -lt $serviceInfo.Count; $i++) {
    $info = $serviceInfo[$i]
    $y = 139 + ($i * 30)
    $dot = New-Object System.Windows.Forms.Panel
    $dot.Location = New-Object System.Drawing.Point(22, ($y + 8))
    $dot.Size = New-Object System.Drawing.Size(9, 9)
    $dot.BackColor = $uiMuted
    $statusBox.Controls.Add($dot)

    $nameLabel = New-Object System.Windows.Forms.Label
    $nameLabel.Text = $info.Name
    $nameLabel.Tag = 'ServiceName'
    $nameLabel.AccessibleDescription = [string]$y
    $nameLabel.Location = New-Object System.Drawing.Point(42, $y)
    $nameLabel.Size = New-Object System.Drawing.Size(155, 25)
    $statusBox.Controls.Add($nameLabel)

    $portLabel = New-Object System.Windows.Forms.Label
    $portLabel.Text = [string]$info.Port
    $portLabel.Tag = 'ServicePort'
    $portLabel.AccessibleDescription = [string]$y
    $portLabel.ForeColor = $uiMuted
    $portLabel.Location = New-Object System.Drawing.Point(207, $y)
    $portLabel.Size = New-Object System.Drawing.Size(68, 25)
    $statusBox.Controls.Add($portLabel)

    $valueLabel = New-Object System.Windows.Forms.Label
    $valueLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $valueLabel.Location = New-Object System.Drawing.Point(284, $y)
    $valueLabel.Size = New-Object System.Drawing.Size(115, 25)
    $statusBox.Controls.Add($valueLabel)

    # Each row has its own Start / Stop button, which switches only that part on or off.
    $rowButton = New-Object System.Windows.Forms.Button
    $rowButton.Text = 'Start'
    $rowButton.Tag = $info.Key
    $rowButton.Location = New-Object System.Drawing.Point(410, ($y - 1))
    $rowButton.Size = New-Object System.Drawing.Size(62, 26)
    $rowButton.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $rowButton.AccessibleName = "Start or stop $($info.Name)"
    $rowButton.BackColor = $uiPanel; $rowButton.ForeColor = $uiText
    $rowButton.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $rowButton.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(106, 112, 119)
    $rowButton.UseVisualStyleBackColor = $false
    $rowButton.add_Click({ Invoke-RowAction ([string]$this.Tag) })
    $statusBox.Controls.Add($rowButton)
    $serviceRows[$info.Key] = @{ Dot=$dot; Value=$valueLabel; Button=$rowButton; Name=$info.Name }
}

$activity = New-Object System.Windows.Forms.Label
$activity.ForeColor = $uiMuted
$activity.Location = New-Object System.Drawing.Point(19, 232)
$activity.Size = New-Object System.Drawing.Size(382, 26)
$activity.AutoEllipsis = $true
$statusBox.Controls.Add($activity)

$openButton = New-Object System.Windows.Forms.Button
$openButton.Text = 'Open WebUI'
$openButton.Location = New-Object System.Drawing.Point(18, 261)
$openButton.Size = New-Object System.Drawing.Size(128, 29)
$statusBox.Controls.Add($openButton)
$startButton = New-Object System.Windows.Forms.Button
$startButton.Text = 'Start'
$startButton.Location = New-Object System.Drawing.Point(158, 261)
$startButton.Size = New-Object System.Drawing.Size(110, 29)
$statusBox.Controls.Add($startButton)
$stopButton = New-Object System.Windows.Forms.Button
$stopButton.Text = 'Stop'
$stopButton.Location = New-Object System.Drawing.Point(280, 261)
$stopButton.Size = New-Object System.Drawing.Size(121, 29)
$statusBox.Controls.Add($stopButton)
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
$statusBox.Controls.Add($progressPanel)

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
        $boxWidth = [math]::Min(600, [math]::Max(540, $statusPage.ClientSize.Width - 24))
        $statusBox.SetBounds([int](($statusPage.ClientSize.Width - $boxWidth) / 2), 0, $boxWidth, $statusPage.ClientSize.Height)
        $w = $statusBox.ClientSize.Width
        $h = $statusBox.ClientSize.Height
        $extra = if ($script:operationLayoutVisible) { 58 } else { 0 }
        $baseHeight = 289 + $extra + $optionalHeight
        # Extra height goes to the robot (up to 256 pixels) and its captions; the rest stays below.
        $growth = [math]::Min(444, [math]::Max(0, $h - $baseHeight))
        $right = $w - 18
        $contentWidth = $w - 36

        # The window title already says "AI Workstation" and the caption under the robot gives the
        # overall state, so the old heading row stays hidden and the content starts 35 pixels higher.
        $heading.Visible = $false; $overall.Visible = $false
        $separator.Width = $contentWidth

        # At compact size the robot is 64x64 with its captions beside it; with more room it grows up
        # to 256x256 with the captions centred below, and any height left over is split above and
        # below so the whole status sits in the middle of the page.
        $mascotSize = [int][math]::Min(256, 64 + [math]::Floor($growth / 2))
        $mascot.Size = New-Object System.Drawing.Size($mascotSize, $mascotSize)
        if ($growth -lt 135) {
            $used = $growth; $delta = -35
            $mascot.Left = 20; $mascot.Top = 51 + $delta
            $captionLeft = $mascot.Right + 15
            $mascotTitle.SetBounds($captionLeft, 61 + $delta, $right - $captionLeft, 25)
            $mascotSubtitle.SetBounds($captionLeft, 88 + $delta, $right - $captionLeft, 34)
            $mascotTitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
            $mascotSubtitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
        } else {
            $used = $mascotSize + 1
            $delta = -35 + [int][math]::Floor(($growth - $used) / 2)
            $mascot.Left = [int](($w - $mascotSize) / 2); $mascot.Top = 51 + $delta
            $mascotTitle.SetBounds(18, $mascot.Bottom + 4, $contentWidth, 25)
            $mascotSubtitle.SetBounds(18, $mascotTitle.Top + 26, $contentWidth, 34)
            $mascotTitle.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
            $mascotSubtitle.TextAlign = [System.Drawing.ContentAlignment]::TopCenter
        }
        $separator.Top = 124 + $used + $delta
        $headingTop = $separator.Bottom + 5
        $serviceHeading.Location = New-Object System.Drawing.Point(42, $headingTop)
        $portHeading.Location = New-Object System.Drawing.Point(($w - 283), $headingTop)
        $statusHeading.Location = New-Object System.Drawing.Point(($w - 206), $headingTop)
        $serviceShift = $used + $delta + 24
        for ($i = 0; $i -lt $serviceInfo.Count; $i++) {
            $key = $serviceInfo[$i].Key
            $row = $serviceRows[$key]
            $row.Dot.Top = 147 + ($i * 30) + $serviceShift
            $row.Value.Top = 139 + ($i * 30) + $serviceShift
            $row.Value.Left = $w - 206
            $row.Button.Top = 138 + ($i * 30) + $serviceShift; $row.Button.Left = $w - 80
        }
        # Move the other service labels as a group (they were not stored in the map).
        foreach ($control in $statusBox.Controls) {
            if ($control -is [System.Windows.Forms.Label] -and $control.Tag -eq 'ServiceName') {
                $control.Top = [int]$control.AccessibleDescription + $serviceShift
            }
            if ($control -is [System.Windows.Forms.Label] -and $control.Tag -eq 'ServicePort') {
                $control.Top = [int]$control.AccessibleDescription + $serviceShift
                $control.Left = $w - 283
            }
        }
        $activity.Top = 232 + $serviceShift + $optionalHeight
        $activity.Width = $contentWidth
        $progressPanel.Top = 261 + $serviceShift + $optionalHeight
        $progressPanel.Width = $contentWidth
        $progressLabel.Width = $contentWidth
        $progressBar.Width = $contentWidth - 4
        $buttonTop = 261 + $serviceShift + $extra + $optionalHeight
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
    }
    $progressPanel.Visible = $Show
    Update-StatusLayout
}
$statusPage.add_Resize({ Update-StatusLayout })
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

# Context warning written by the monitor when a prompt did not fit the model's window.
$warningFile = Join-Path $runtimeDir 'Workstation-Warning.json'
$script:warningText = ''
$script:warningUntil = [datetime]::MinValue
$script:lastWarningStamp = ''
$script:lastWarningRead = [datetime]::MinValue
$contextLength = if ($settings.ollama.context_length) { [int]$settings.ollama.context_length } else { 32768 }
# The tool server writes this when the assistant tried to use a VM that is switched off.
$vmSignalFile = Join-Path $runtimeDir 'signals\vm-needed.json'
$script:lastVMSignal = ''
$script:warningTitle = ''
$script:warningVM = ''
$script:trayStartedUtc = [datetime]::UtcNow
$vmActivityFile = Join-Path $runtimeDir 'signals\activity.json'
$vmActivityLog = Join-Path $runtimeDir 'signals\activity.log'
$script:lastVMActivity = ''
$script:vmActivityText = ''
$script:vmActivityUntil = [datetime]::MinValue
$script:vmActivityTitle = 'Using a VM'
function Read-VMActivity([datetime]$Now) {
    if (-not (Test-Path -LiteralPath $vmActivityFile)) { return }
    try {
        $data = Get-Content -LiteralPath $vmActivityFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$data.at -eq $script:lastVMActivity) { return }
        $script:lastVMActivity = [string]$data.at
        $stamp = [datetime]::Parse([string]$data.at)
        if (($Now - $stamp).TotalSeconds -gt 60) { return }
        $detail = ([string]$data.detail -replace '\s+', ' ').Trim()
        if ($detail.Length -gt 70) { $detail = $detail.Substring(0, 67) + '...' }
        $who = if ($data.source -and $data.source -ne 'Open WebUI') { "$($data.source): " } else { '' }
        $script:vmActivityText = "$who$($data.label) $($data.action)" + $(if ($detail) { ": $detail" } else { '' })
        # The robot's headline follows the module the assistant is using.
        $script:vmActivityTitle = switch -Wildcard ([string]$data.module) { 'vm-*' { 'Using a VM' } 'memory' { 'Using memory' } 'internet' { 'Internet for a task' } default { 'Working' } }
        # A task still running stays on screen longer than a quick step.
        $script:vmActivityUntil = $Now.AddSeconds($(if ([string]$data.level -eq 'working') { 90 } else { 20 }))
    } catch {
        # Invalid or partially written activity data is ignored.
    }
}
function Read-VMSignal([datetime]$Now) {
    Read-VMActivity $Now
    if (-not (Test-Path -LiteralPath $vmSignalFile)) { return }
    try {
        $data = Get-Content -LiteralPath $vmSignalFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$data.at -eq $script:lastVMSignal) { return }
        $script:lastVMSignal = [string]$data.at
        # Only warn about a need that arose while this tray was running: an old signal left over
        # from before a restart is not a reason to ask for a VM (the chat already said so).
        $stamp = [datetime]::Parse([string]$data.at).ToUniversalTime()
        if ($stamp -lt $script:trayStartedUtc -or ([datetime]::UtcNow - $stamp).TotalMinutes -gt 10) { return }
        $label = [string]$data.label
        $script:warningTitle = 'VM needed'
        $script:warningVM = [string]$data.vm
        $script:warningText = "The assistant needs the $label, but it is off. Turn it on from this menu."
        $script:warningUntil = $Now.AddMinutes(5)
        $tray.ShowBalloonTip(6000, 'AI Workstation: VM needed', "The assistant tried to use the $label, but it is off. Right-click the robot and choose Turn on.", [System.Windows.Forms.ToolTipIcon]::Warning)
    } catch {
        # Invalid or partially written signal data is ignored.
    }
}
function Read-WarningSignal {
    $now = Get-Date
    if (($now - $script:lastWarningRead).TotalMilliseconds -lt 1000) { return }
    $script:lastWarningRead = $now
    Read-VMSignal $now
    if (-not (Test-Path -LiteralPath $warningFile)) { return }
    try {
        $data = Get-Content -LiteralPath $warningFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$data.at -eq $script:lastWarningStamp) { return }
        $script:lastWarningStamp = [string]$data.at
        $stamp = [datetime]::Parse([string]$data.at)
        if (($now - $stamp).TotalMinutes -gt 10) { return }
        $detail = if ([int]$data.prompt -gt 0) { " ($([int]$data.prompt) tokens into $([int]$data.limit))" } else { '' }
        $script:warningTitle = 'Prompt cut short'
        $script:warningVM = ''
        $script:warningText = "The last request was too long$detail, so answers may miss information."
        $script:warningUntil = $stamp.AddMinutes(10)
        $tray.ShowBalloonTip(6000, 'AI Workstation: prompt cut short', $script:warningText + ' Use a shorter request or a larger context.', [System.Windows.Forms.ToolTipIcon]::Warning)
    } catch {
        # Invalid or partially written warning data is ignored.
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
    foreach ($item in $optionalServices) {
        $row = $serviceRows[$item.Key]
        $color = if ($item.State -ne 'Ready') { $uiMuted } elseif ($item.Internet) { $uiAmber } else { $uiGreen }
        $row.Value.Text = if ($item.VM) { Get-VMStatusText $item } else { $item.State }
        $row.Value.ForeColor = $color
        $row.Dot.BackColor = $color
    }
    $mascotState = Get-MascotState
    # A 'VM needed' warning ends as soon as that VM is running.
    if ($script:warningVM) {
        $needed = $optionalServices | Where-Object { $_.VM -eq $script:warningVM } | Select-Object -First 1
        if ($needed -and $needed.State -eq 'Ready') { $script:warningText = ''; $script:warningVM = '' }
    }
    $warningActive = $script:warningText -and (Get-Date) -lt $script:warningUntil
    # A warning is shown by the robot, where the eye goes first, while nothing else is happening.
    if ($warningActive -and $mascotState -eq 'Ready') { $mascotState = 'Warning' }
    # While the assistant works in a VM, the robot says so and shows what it ran.
    $vmBusy = $script:vmActivityText -and (Get-Date) -lt $script:vmActivityUntil
    if ($vmBusy -and $mascotState -in @('Ready','Thinking','Typing')) { $mascotState = 'Working' }
    $overall.Text = if ($mascotState -in @('Ready','Warning') -or $script:activityState -and $script:latest) { 'Online' } elseif ($mascotState -eq 'Offline') { 'Offline' } elseif ($mascotState -eq 'Error') { 'Attention' } else { $mascotState }
    $overall.ForeColor = if ($overall.Text -eq 'Online') { $uiGreen } elseif ($overall.Text -eq 'Attention') { $uiRed } else { $uiMuted }
    $mascotTitle.Text = if ($mascotState -eq 'Warning') { $script:warningTitle } elseif ($mascotState -eq 'Working') { $script:vmActivityTitle } else { $mascotState }
    $mascotTitle.ForeColor = if ($mascotState -eq 'Warning') { $uiAmber } else { $uiText }
    $mascotSubtitle.ForeColor = if ($mascotState -eq 'Warning') { $uiAmber } else { $uiMuted }
    $mascotSubtitle.Text = if ($mascotState -eq 'Ready') { "Waiting for activity - context $([int]($contextLength / 1024))K tokens" } elseif ($mascotState -eq 'Thinking') { 'Processing your request' } elseif ($mascotState -eq 'Typing') { 'Generating a response' } elseif ($mascotState -eq 'Offline') { 'Workstation is offline' } elseif ($mascotState -eq 'Error') { 'Check the service statuses below' } elseif ($mascotState -eq 'Warning') { $script:warningText } elseif ($mascotState -eq 'Working' -and $vmBusy) { $script:vmActivityText } else { 'Workstation activity' }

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
    $activity.ForeColor = $uiMuted
    if ($script:phase -eq 'Idle' -and -not $script:monitorProblem -and $script:latest) {
        $activity.Text = 'Last checked ' + $script:lastChecked.ToString('HH:mm:ss')

    }
    Update-RowButtons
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

# Per-row Start / Stop. Each switches only its own part on or off; the big Start and Stop still do everything.
$script:rowPending = @{}
function Get-RowRunning([string]$Key) {
    if ($Key -in @('Ollama','WebUI','SearXNG')) { return [bool]($script:latest -and [string]$script:latest.$Key -eq 'Running') }
    $item = $optionalServices | Where-Object { $_.Key -eq $Key } | Select-Object -First 1
    return [bool]($item -and $item.State -eq 'Ready')
}
function Start-Docker([string[]]$Arguments) {
    Start-Process -FilePath 'docker.exe' -ArgumentList $Arguments -WindowStyle Hidden -PassThru
}
function Invoke-RowAction([string]$Key) {
    if ($script:rowPending[$Key]) { return }
    $start = -not (Get-RowRunning $Key)
    $verb = if ($start) { 'start' } else { 'stop' }
    $name = $serviceRows[$Key].Name
    try {
        switch ($Key) {
            'Ollama' {
                if ($settings.engine -eq 'ollama') { throw 'Ollama is started and stopped with the whole workstation.' }
                [void](Start-HiddenScript (Join-Path $root 'Set-AWCModule.ps1') $(if ($start) { '-Action StartPrograms -Id llamacpp' } else { '-Action StopPrograms -Id llamacpp' }))
            }
            'WebUI' {
                # Open WebUI gets its tools from the tool server, so starting it starts that too.
                if ($start) { [void](Start-Docker @('start', 'awc-tool-server', [string]$settings.docker.webui_container)) }
                else { [void](Start-Docker @('stop', [string]$settings.docker.webui_container)) }
            }
            'SearXNG' { [void](Start-Docker @($verb, [string]$settings.docker.searxng_container)) }
            'OpenHands' { [void](Start-Docker @($verb, 'awc-coding-openhands')) }
            'Mem0' {
                if ($start) { [void](Start-Docker @('start', 'awc-memory-database', 'awc-memory-mem0', 'awc-memory-dashboard')) }
                else { [void](Start-Docker @('stop', 'awc-memory-dashboard', 'awc-memory-mem0', 'awc-memory-database')) }
            }
            default {
                $item = $optionalServices | Where-Object { $_.Key -eq $Key } | Select-Object -First 1
                if ($item -and $item.VM) { Start-VMAction $item $(if ($start) { 'On' } else { 'Off' }) } else { throw "there is no start or stop for it." }
            }
        }
        $script:rowPending[$Key] = @{ Start = $start; Until = (Get-Date).AddSeconds(45) }
        $script:optionalNextCheck = [datetime]::MinValue
        $script:vmRefreshUntil = (Get-Date).AddSeconds(45)
        $script:message = if ($start) { "Starting $name..." } else { "Stopping $name..." }
    } catch { $script:message = "Could not $verb $name`: " + $_.Exception.Message }
    Update-View
}
function Update-RowButtons {
    $busy = $script:phase -eq 'Executing' -or $script:phase -eq 'Verifying'
    foreach ($key in @($serviceRows.Keys)) {
        $row = $serviceRows[$key]
        $running = Get-RowRunning $key
        $pending = $script:rowPending[$key]
        if ($pending -and ($running -eq $pending.Start -or (Get-Date) -gt $pending.Until)) { $script:rowPending.Remove($key); $pending = $null }
        $row.Button.Enabled = -not $busy -and -not $pending -and -not ($key -eq 'Ollama' -and $settings.engine -eq 'ollama')
        $row.Button.Text = if ($pending) { '...' } elseif ($running) { 'Stop' } else { 'Start' }
    }
}
$openAction = { Start-Process $webUrl }
$showAction = { Open-ControlPanel 'Status' }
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
        Update-OptionalServices $now
        Update-VMOperation
        Update-VMMenus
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
                if ($now -ge $script:deadline) {
                    $script:deadline = $now.AddSeconds(20)
                }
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
            } elseif ($now -ge $script:deadline -and $script:phase -eq 'Executing') {
                $script:message = "$($script:operationName) is taking longer than expected. Waiting for the command to exit."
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
    Read-WarningSignal
    if ($script:windowsActions) { try { & $script:windowsActions { Read-AWCWindowsRequests } } catch { Write-TrayError -ErrorRecord $_ } }
    # Another launch of AWC asked for the window (see the single-instance check at the top).
    $showRequest = Join-Path $runtimeDir 'signals\show-window.json'
    if ([System.IO.File]::Exists($showRequest)) {
        $wantedTab = 'Status'
        try { $wantedTab = [string](([System.IO.File]::ReadAllText($showRequest) | ConvertFrom-Json).tab) } catch { }
        Remove-Item -LiteralPath $showRequest -ErrorAction SilentlyContinue
        if ($wantedTab -notin @('Status', 'Wiring', 'Live', 'Toolbox', 'Health', 'Modules')) { $wantedTab = 'Status' }
        Open-ControlPanel $wantedTab
    }
    Update-View
    } catch {
        Write-TrayError -ErrorRecord $_
    }
})

# Windows actions the assistant may ask for (screenshot, open a program, files in allowed folders,
# clipboard): each one waits for Allow in a window the tray shows. See AWC-WindowsActions.ps1.
$script:windowsActions = $null
$windowsActionsScript = Join-Path $root 'AWC-WindowsActions.ps1'
if (Test-Path -LiteralPath $windowsActionsScript) {
    try {
        $script:windowsActions = New-Module -Name AWCWindowsActions -ArgumentList $root, $form, $windowsActionsScript -ScriptBlock {
            param($Root, $Owner, $Script)
            . $Script -Root $Root -Owner $Owner
        }
    } catch { Write-TrayError -ErrorRecord $_; $script:windowsActions = $null }
}

# Load the control panel's tabs into this window. If it fails, the Status tab still works.
if (Test-Path -LiteralPath $panelScript) {
    try {
        $script:panelModule = New-Module -Name AWCControlPanel -ArgumentList $form, $mainTabs, $panelScript -ScriptBlock {
            param($HostForm, $HostTabs, $PanelScript)
            . $PanelScript -HostForm $HostForm -HostTabs $HostTabs
        }
    } catch {
        Write-TrayError -ErrorRecord $_
        $script:panelModule = $null
    }
}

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
    if ($script:vmOperation) { $script:vmOperation.Dispose() }
    if ($optionalHttp) { $optionalHttp.Dispose() }
    foreach ($item in $optionalServices) {
        if ($item.Process) {
            if (!$item.Process.HasExited) {
                try { $item.Process.Kill() } catch [InvalidOperationException] {}
            }
            $item.Process.Dispose()
        }
    }
    if ($script:monitor -and -not $script:monitor.HasExited) {
        Stop-Process -Id $script:monitor.Id -Force -ErrorAction SilentlyContinue
    }
    # Deliberately do not stop an in-progress Start/Stop operation.
    $tray.Visible = $false
    if ($script:panelModule) { try { & $script:panelModule { Stop-AWCPanel } } catch { } }
    $timer.Dispose(); $tray.Dispose(); $menu.Dispose(); $form.Dispose()
    foreach ($bitmap in $script:mascotBitmaps.Values) { $bitmap.Dispose() }
    foreach ($icon in $script:mascotIcons.Values) { $icon.Dispose() }
    if ($script:ownsInstance) { $script:instanceMutex.ReleaseMutex() }
    $script:instanceMutex.Dispose()
    [AIWorkstationTrayLifecycleDiagnostics]::Write('CLEANUP_COMPLETE', 'Tray cleanup finished.')
}
