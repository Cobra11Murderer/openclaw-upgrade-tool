<#
  Unofficial Upgrade Tool for OpenClaw - GUI wrapper around the same logic as upgrade.ps1.
  Double-click upgrade-gui.vbs to launch (hides the console, self-elevates via UAC).
#>

param(
    [string]$Version  = "latest",
    [string]$TaskName = "OpenClaw Gateway",
    # Start hidden in the tray (used by the "Start with Windows" logon task).
    [switch]$Tray
)

$logFile = "$PSScriptRoot\upgrade-gui.log"
# What this process is running, taken before anything else so a copy replaced later is noticed
# (Test-NewToolCopy).
$script:ownHash = $(try { (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash } catch { '' })
# Persisted copy of every job's output (Upgrade/Plugins/Doctor/Restart) -- the on-screen log
# textbox vanishes when the window closes, which cost real time this build: the backup-path
# failure, the empty $TaskName bug, and others all had to be reproduced live to even see what
# happened, because nothing was kept afterward. Every line written to the screen also lands
# here now, with a clear start/end marker per run.
$runLogFile = "$PSScriptRoot\upgrade-gui-runs.log"
# Must NOT be inside ~\.openclaw -- `openclaw backup create` refuses outright with
# "Backup output must not be written inside a source path" since ~\.openclaw is itself one of
# the things being backed up. Confirmed live: every real backup silently failed (exit 1,
# zero files written) until this was moved outside the source tree.
$backupDir = "$env:USERPROFILE\OpenClawBackups"
# Cached watchdog-disabled flag -- see Update-GatewayStatus/Update-WatchdogButton below.
$script:watchdogDisabled = $false
function Log($m) {
    # Same 5MB-trim safety net as Write-RunMarker below -- this file had no cap at all while it
    # carried the diagnostic step-logging added to find the Update-BackupStats hang; trimmed that
    # logging back out of the 10s-recurring gateway-status path, but a hard cap here too means a
    # future round of temporary diagnostic logging can't grow this file unbounded either.
    try {
        if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 5MB) {
            Set-Content -Path $logFile -Value (Get-Content $logFile -Tail 1000) -Encoding utf8
        }
    } catch {}
    "$(Get-Date -Format 'HH:mm:ss.fff')  $m" | Out-File -FilePath $logFile -Append -Encoding utf8
}
Log "---- launched. PID=$PID elevated-check starting ----"

try {

# --- Self-elevate if needed (UAC prompt), staying hidden except for the GUI window ---------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Log "isAdmin=$isAdmin"

# Single instance. With tray mode the tool is often already running with its window hidden, so a
# second launch asks that copy to show itself and exits. The running copy creates this event with
# access for the current user, so even a non-elevated launch can signal it -- no UAC prompt.
$showEventName = 'Local\OpenClawUpgradeTool.Show'
try {
    $existing = [System.Threading.EventWaitHandle]::OpenExisting($showEventName)
    [void]$existing.Set()
    $existing.Dispose()
    Log "Already running -- asked the running copy to show its window; exiting"
    exit
} catch {}

if (-not $isAdmin) {
    Log "Not elevated -- requesting UAC relaunch"
    # Elevate via elevate-hidden.vbs (ShellExecute "runas" + hidden window style) rather than
    # PowerShell's own `Start-Process -Verb RunAs -WindowStyle Hidden`, which was found to
    # suppress the WinForms window along with the console (not just cosmetic -- the GUI never
    # rendered at all). ShellExecute is a different code path, and mirrors exactly how the
    # first, non-elevated hop already hides its console successfully via upgrade-gui.vbs's
    # own shell.Run with window style 0 -- so the console no longer visibly flashes before
    # a self-hide call can run, the way it used to with the old visible-then-self-hide approach.
    $elevateVbs = "$PSScriptRoot\elevate-hidden.vbs"
    Start-Process wscript.exe -ArgumentList @(
        "`"$elevateVbs`"", "-File", "`"$PSCommandPath`"",
        "-Version", "`"$Version`"", "-TaskName", "`"$TaskName`""
    )
    Log "Relaunch via elevate-hidden.vbs requested; exiting non-elevated instance"
    exit
}

try {
    # Load the console-hide helper from a precompiled DLL when it's shipped alongside the
    # script (installer/repo both include it) -- Add-Type -Path is ~instant. Compiling the same
    # P/Invoke signatures inline via Add-Type -MemberDefinition instead invokes csc.exe on every
    # launch, which is slow enough (several hundred ms) that the console window was visibly
    # flashing on screen for that whole duration before the hide call below could run. Falling
    # back to an inline compile (and caching the result for next time) only matters for someone
    # running straight from source without the shipped DLL.
    $helperDll = "$PSScriptRoot\OpenClawUpgradeHelper.dll"
    if (Test-Path $helperDll) {
        Add-Type -Path $helperDll
    } else {
        Add-Type -Name Win32Console -Namespace OpenClawUpgrade -MemberDefinition '
            [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
            [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
            [DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appID);
        ' -OutputAssembly $helperDll -PassThru -ErrorAction Stop | Out-Null
    }
    $hwnd = [OpenClawUpgrade.Win32Console]::GetConsoleWindow()
    [OpenClawUpgrade.Win32Console]::ShowWindow($hwnd, 0) | Out-Null  # SW_HIDE
    Log "Elevated. Console hidden (DLL: $(Test-Path $helperDll))"
} catch {
    Log "Could not hide console: $($_.Exception.Message)"
}
try {
    $evSec = New-Object System.Security.AccessControl.EventWaitHandleSecurity
    $evSec.AddAccessRule((New-Object System.Security.AccessControl.EventWaitHandleAccessRule(
        [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
        [System.Security.AccessControl.EventWaitHandleRights]'Synchronize, Modify', 'Allow')))
    $evCreated = $false
    $script:showEvent = New-Object System.Threading.EventWaitHandle($false, 'AutoReset', $showEventName, [ref]$evCreated, $evSec)
    if (-not $evCreated) {
        [void]$script:showEvent.Set()
        Log "Another copy started at the same moment -- asked it to show; exiting"
        exit
    }
} catch {
    Log "Could not create the single-instance event: $($_.Exception.Message)"
    $script:showEvent = $null
}
# Without its own AppUserModelID this process is grouped under powershell.exe on the taskbar,
# which shows PowerShell's icon instead of the window's own app.ico. Must run before any window.
try {
    [OpenClawUpgrade.Win32Console]::SetCurrentProcessExplicitAppUserModelID("Cobra11Murderer.OpenClawUpgradeTool") | Out-Null
} catch {
    Log "Could not set AppUserModelID: $($_.Exception.Message)"
}

Log "Loading WinForms assemblies"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# Without visual styles WinForms draws with the old common-controls look, where a Marquee
# progress bar never animates -- the progress bar did nothing during every job until this was
# added. Must run before the first window or control is created.
[System.Windows.Forms.Application]::EnableVisualStyles()
Log "Assemblies loaded"

# --- Build the window -------------------------------------------------------------------
$toolVersion = "1.24.0"

# Palette matching app.ico's dark-slate-and-teal badge, used throughout instead of default
# Windows control colors -- flat buttons with a hover state instead of the stock 3D-beveled
# look, and the main CTA (Upgrade Now) picked out in the accent color so it reads as the
# primary action at a glance.
$colorBg          = [System.Drawing.Color]::FromArgb(255, 250, 250, 252)
$colorAccent      = [System.Drawing.Color]::FromArgb(255,  47, 143, 128)
$colorAccentHover = [System.Drawing.Color]::FromArgb(255,  38, 120, 107)
$colorButtonBg    = [System.Drawing.Color]::White
$colorButtonHover = [System.Drawing.Color]::FromArgb(255, 238, 247, 245)
$colorButtonBorder = [System.Drawing.Color]::FromArgb(255, 216, 220, 226)
$colorText        = [System.Drawing.Color]::FromArgb(255,  32,  36,  42)

# Flat-styled button with a hover color swap -- applied to every button on the main window via
# $allMainButtons at the bottom of the layout section, so every button gets identical styling
# from one place rather than repeating five lines per button.
function Set-FlatButtonStyle([System.Windows.Forms.Button]$btn, [bool]$Primary = $false) {
    $btn.FlatStyle = "Flat"
    $btn.FlatAppearance.BorderSize = 1
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Primary) {
        # Switched off, it's gray: Windows only dims the text, which on green still looked like something to click.
        $look = { $c = $(if ($btn.Enabled) { $colorAccent } else { $colorButtonBorder }); $btn.BackColor = $c; $btn.FlatAppearance.BorderColor = $c }.GetNewClosure()
        $btn.ForeColor = [System.Drawing.Color]::White
        & $look
        $btn.Add_EnabledChanged($look)
        $btn.Add_MouseEnter({ $btn.BackColor = $colorAccentHover }.GetNewClosure())
        $btn.Add_MouseLeave($look)
    } else {
        $btn.BackColor = $colorButtonBg
        $btn.ForeColor = $colorText
        $btn.FlatAppearance.BorderColor = $colorButtonBorder
        $btn.Add_MouseEnter({ $btn.BackColor = $colorButtonHover }.GetNewClosure())
        $btn.Add_MouseLeave({ $btn.BackColor = $colorButtonBg }.GetNewClosure())
    }
}
# For windows without a Close button: Esc closes them too.
function Set-EscCloses([System.Windows.Forms.Form]$Window) { $Window.KeyPreview = $true; $Window.Add_KeyDown({ if ($_.KeyCode -eq 'Escape') { $this.Close() } }) }
# A 1080p laptop at 150% has room for about 670 pixels. A window that's taller gets smaller once everything is in it;
# one with a fixed size also gets a scroll bar, or its Save button would be out of reach.
function Get-ScreenRoom { [System.Windows.Forms.Screen]::FromControl($form).WorkingArea }
function Limit-ToScreen([System.Windows.Forms.Form]$Window) {
    $room = Get-ScreenRoom
    if ($Window.Height -le $room.Height) { return }
    if ("$($Window.FormBorderStyle)" -eq 'Sizable') { $Window.Height = $room.Height; return }
    $Window.AutoScrollMargin = New-Object System.Drawing.Size(0, 12); $Window.AutoScroll = $true
    $Window.Size = New-Object System.Drawing.Size(($Window.Width + [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth), $room.Height)
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "Unofficial Upgrade Tool for OpenClaw"
$form.Size = New-Object System.Drawing.Size(560, 688)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)
$form.BackColor = $colorBg
try {
    $iconPath = "$PSScriptRoot\app.ico"
    if (Test-Path $iconPath) {
        $form.Icon = New-Object System.Drawing.Icon($iconPath)
    }
} catch { Log "Could not load app icon: $($_.Exception.Message)" }

# Remember where the window was last placed, so it doesn't always reopen dead-center on
# whichever monitor is "primary" -- restores to CenterScreen (the pre-existing default) if the
# saved position would be off-screen (e.g. a monitor was unplugged since last run).
$prefsFile = "$PSScriptRoot\upgrade-gui-prefs.json"
$script:tourShownBefore = $false
# Tray mode (default on): closing the window keeps the tool running in the notification area.
$script:trayMode = $true
$script:reallyExit = $false
# Update notifications: the newest OpenClaw / tool version a notification was already shown for,
# so each release is announced once.
$script:updateNotify = $true
$script:notifiedOpenClaw = ''
$script:notifiedTool = ''
# Settings window values (overnight upgrades, weekly report), saved under "settings" in the prefs.
$script:cfg = [ordered]@{
    autoUpgrade = $false; autoUpgradeHour = 3; autoUpgradeMinAgeHours = 24; autoRollback = $true; autoCloseOthers = $false
    lastAutoUpgradeDay = ''
    weeklyReport = $true; reportDay = 'Monday'; reportHour = 9; reportFolder = ''; lastWeeklyReport = ''
}
try {
    if (Test-Path $prefsFile) {
        $prefs = Get-Content $prefsFile -Raw | ConvertFrom-Json
        $pt = New-Object System.Drawing.Point([int]$prefs.x, [int]$prefs.y)
        $onScreen = [System.Windows.Forms.Screen]::AllScreens | Where-Object { $_.WorkingArea.Contains($pt) }
        if ($onScreen) {
            $form.StartPosition = "Manual"
            $form.Location = $pt
        }
        if ($prefs.tourShown) { $script:tourShownBefore = $true }
        if ($null -ne $prefs.trayMode) { $script:trayMode = [bool]$prefs.trayMode }
        $script:trayHintShown = [bool]$prefs.trayHintShown
        if ($null -ne $prefs.updateNotify) { $script:updateNotify = [bool]$prefs.updateNotify }
        if ($prefs.notifiedOpenClaw) { $script:notifiedOpenClaw = "$($prefs.notifiedOpenClaw)" }
        if ($prefs.notifiedTool) { $script:notifiedTool = "$($prefs.notifiedTool)" }
        if ($prefs.settings) {
            foreach ($k in @($script:cfg.Keys)) {
                $pp = $prefs.settings.PSObject.Properties[$k]
                if ($pp -and $null -ne $pp.Value) { $script:cfg[$k] = $pp.Value }
            }
        }
    }
} catch { Log "Could not restore window position: $($_.Exception.Message)" }
function Save-Prefs {
    try {
        [PSCustomObject]@{ x = $form.Location.X; y = $form.Location.Y; tourShown = $true
                           trayMode = $script:trayMode; trayHintShown = [bool]$script:trayHintShown
                           updateNotify = $script:updateNotify; notifiedOpenClaw = $script:notifiedOpenClaw
                           notifiedTool = $script:notifiedTool; settings = [pscustomobject]$script:cfg } | ConvertTo-Json -Depth 4 | Set-Content -Path $prefsFile
    } catch { Log "Could not save prefs: $($_.Exception.Message)" }
}
$form.Add_FormClosing({ Save-Prefs })

$toolTip = New-Object System.Windows.Forms.ToolTip
$toolTip.AutoPopDelay = 15000
$toolTip.InitialDelay = 400
$toolTip.ReshowDelay = 200

$lblGateway = New-Object System.Windows.Forms.Label
$lblGateway.Location = New-Object System.Drawing.Point(15, 15)
$lblGateway.Size = New-Object System.Drawing.Size(450, 19)
$lblGateway.Text = "Gateway: checking..."
$lblGateway.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($lblGateway)

$btnRefreshGateway = New-Object System.Windows.Forms.Button
$btnRefreshGateway.Location = New-Object System.Drawing.Point(470, 6)
$btnRefreshGateway.Size = New-Object System.Drawing.Size(65, 24)
$btnRefreshGateway.Text = "&Refresh"
$form.Controls.Add($btnRefreshGateway)
$toolTip.SetToolTip($btnRefreshGateway, "Re-check gateway status and watchdog state right now, instead of waiting for the next 10s auto-refresh.")

$lblWatchdog = New-Object System.Windows.Forms.Label
$lblWatchdog.Location = New-Object System.Drawing.Point(15, 36)
$lblWatchdog.Size = New-Object System.Drawing.Size(360, 20)
$lblWatchdog.Text = "Last watchdog event: checking..."
$lblWatchdog.ForeColor = [System.Drawing.Color]::DimGray
$lblWatchdog.AutoEllipsis = $true   # what doesn't fit shows when pointed at
$form.Controls.Add($lblWatchdog)

$btnToggleWatchdog = New-Object System.Windows.Forms.Button
$btnToggleWatchdog.Location = New-Object System.Drawing.Point(385, 34)
$btnToggleWatchdog.Size = New-Object System.Drawing.Size(150, 24)
$btnToggleWatchdog.Text = "Watchdog: ..."
$btnToggleWatchdog.Enabled = $false
$form.Controls.Add($btnToggleWatchdog)
$toolTip.SetToolTip($btnToggleWatchdog, "Manually enable or disable the external auto-restart watchdog. Every action below pauses and resumes it automatically -- this is for leaving it off on purpose.")

# Lock-holder row: hidden while the gateway is up. While it's down, says what (if anything) holds
# OpenClaw's gateway state lock -- the thing that kept the gateway from starting twice on
# 2026-12-11 -- and offers to stop it. Shown by sliding everything below it down (Set-LockRow).
$lblLockHolder = New-Object System.Windows.Forms.Label
$lblLockHolder.Location = New-Object System.Drawing.Point(15, 58)
$lblLockHolder.Size = New-Object System.Drawing.Size(365, 32)
$lblLockHolder.AutoEllipsis = $true
$lblLockHolder.Visible = $false
$form.Controls.Add($lblLockHolder)

$btnStopLockHolder = New-Object System.Windows.Forms.Button
$btnStopLockHolder.Location = New-Object System.Drawing.Point(385, 61)
$btnStopLockHolder.Size = New-Object System.Drawing.Size(150, 24)
$btnStopLockHolder.Text = "&Stop it, start gateway"
$btnStopLockHolder.Visible = $false
$form.Controls.Add($btnStopLockHolder)
$toolTip.SetToolTip($btnStopLockHolder, "Stop the program holding OpenClaw's gateway lock, then start the gateway. Asks first.")

$lblCurrent = New-Object System.Windows.Forms.Label
$lblCurrent.Location = New-Object System.Drawing.Point(15, 64)
$lblCurrent.Size = New-Object System.Drawing.Size(365, 20)
$lblCurrent.Text = "Current version: checking..."
$form.Controls.Add($lblCurrent)

# Node.js version, and the way in to updating it (Show-NodeUpdate).
$linkNode = New-Object System.Windows.Forms.LinkLabel
$linkNode.Location = New-Object System.Drawing.Point(385, 64)
$linkNode.Size = New-Object System.Drawing.Size(150, 20)
$linkNode.Text = "Node: checking..."
$linkNode.LinkColor = [System.Drawing.Color]::DimGray
$form.Controls.Add($linkNode)

$lblLatest = New-Object System.Windows.Forms.Label
$lblLatest.Location = New-Object System.Drawing.Point(15, 87)
$lblLatest.Size = New-Object System.Drawing.Size(360, 20)
$lblLatest.Text = "Latest on npm: checking..."
$form.Controls.Add($lblLatest)

$linkWhatsNew = New-Object System.Windows.Forms.LinkLabel
$linkWhatsNew.Location = New-Object System.Drawing.Point(385, 87)
$linkWhatsNew.Size = New-Object System.Drawing.Size(150, 18)
$linkWhatsNew.TextAlign = "MiddleRight"
$linkWhatsNew.Text = "What's new?"
$linkWhatsNew.Visible = $false
$form.Controls.Add($linkWhatsNew)

$lblBackups = New-Object System.Windows.Forms.Label
$lblBackups.Location = New-Object System.Drawing.Point(15, 110)
$lblBackups.Size = New-Object System.Drawing.Size(360, 20)
$lblBackups.Text = "Backups: checking..."
$form.Controls.Add($lblBackups)

$btnBackups = New-Object System.Windows.Forms.Button
$btnBackups.Location = New-Object System.Drawing.Point(385, 106)
$btnBackups.Size = New-Object System.Drawing.Size(150, 24)
$btnBackups.Text = "&Backups..."
$form.Controls.Add($btnBackups)
$toolTip.SetToolTip($btnBackups, "Back up OpenClaw now or on a schedule, keep a second copy on another drive, test that a backup works, or restore one.")

$btnUpgrade = New-Object System.Windows.Forms.Button
$btnUpgrade.Location = New-Object System.Drawing.Point(15, 140)
$btnUpgrade.Size = New-Object System.Drawing.Size(160, 32)
$btnUpgrade.Text = "&Upgrade Now"
$btnUpgrade.Enabled = $false
$form.Controls.Add($btnUpgrade)
$upgradeTip = "Back up, stop the gateway, install the target version via npm, run doctor --fix, then restart and wait for it to come back up."
$toolTip.SetToolTip($btnUpgrade, $upgradeTip)

$btnUpdatePlugins = New-Object System.Windows.Forms.Button
$btnUpdatePlugins.Location = New-Object System.Drawing.Point(185, 140)
$btnUpdatePlugins.Size = New-Object System.Drawing.Size(160, 32)
$btnUpdatePlugins.Text = "Update &Plugins"
$btnUpdatePlugins.Enabled = $false
$form.Controls.Add($btnUpdatePlugins)
$toolTip.SetToolTip($btnUpdatePlugins, "Stop the gateway, run 'openclaw plugins update --all' (offline-only), then restart. Doesn't touch the openclaw package version itself.")

$btnRunDoctor = New-Object System.Windows.Forms.Button
$btnRunDoctor.Location = New-Object System.Drawing.Point(355, 140)
$btnRunDoctor.Size = New-Object System.Drawing.Size(160, 32)
$btnRunDoctor.Text = "Run &Doctor"
$btnRunDoctor.Enabled = $false
$form.Controls.Add($btnRunDoctor)
$toolTip.SetToolTip($btnRunDoctor, "Run 'openclaw doctor --fix' on its own, with automatic recovery if it leaves the Gateway Scheduled Task disabled.")

$btnViewLog = New-Object System.Windows.Forms.Button
$btnViewLog.Location = New-Object System.Drawing.Point(15, 178)
$btnViewLog.Size = New-Object System.Drawing.Size(160, 28)
$btnViewLog.Text = "&View Live Log"
$form.Controls.Add($btnViewLog)
$toolTip.SetToolTip($btnViewLog, "Open a live-tailing window on this month's gateway watchdog log.")

$btnViewCrashes = New-Object System.Windows.Forms.Button
$btnViewCrashes.Location = New-Object System.Drawing.Point(185, 178)
$btnViewCrashes.Size = New-Object System.Drawing.Size(160, 28)
$btnViewCrashes.Text = "Recent &Crashes"
$form.Controls.Add($btnViewCrashes)
$toolTip.SetToolTip($btnViewCrashes, "Browse OpenClaw's crash bundles (~\.openclaw\logs\stability) and the gateway-down snapshots the watchdog and this tool save (~\.openclaw\logs\gateway-down).")

$btnRestartGateway = New-Object System.Windows.Forms.Button
$btnRestartGateway.Location = New-Object System.Drawing.Point(355, 178)
$btnRestartGateway.Size = New-Object System.Drawing.Size(160, 28)
$btnRestartGateway.Text = "Restart &Gateway"
$btnRestartGateway.Enabled = $false
$form.Controls.Add($btnRestartGateway)
$toolTip.SetToolTip($btnRestartGateway, "A plain graceful restart -- for when the process is alive but wedged. No backup, no doctor, no plugin update.")

$btnRollback = New-Object System.Windows.Forms.Button
$btnRollback.Location = New-Object System.Drawing.Point(15, 212)
$btnRollback.Size = New-Object System.Drawing.Size(160, 28)
$btnRollback.Text = "Ro&llback..."
$btnRollback.Enabled = $false
$form.Controls.Add($btnRollback)
$toolTip.SetToolTip($btnRollback, "Same backup/stop/install/doctor-fix/restart sequence as Upgrade Now, but targeting a version you pick -- for undoing a bad upgrade.")

$btnOpenPortal = New-Object System.Windows.Forms.Button
$btnOpenPortal.Location = New-Object System.Drawing.Point(185, 212)
$btnOpenPortal.Size = New-Object System.Drawing.Size(160, 28)
$btnOpenPortal.Text = "&Open Portal"
$btnOpenPortal.Enabled = $false
$form.Controls.Add($btnOpenPortal)
$toolTip.SetToolTip($btnOpenPortal, "Open the gateway's Control UI in your browser with a short-lived auto-auth token -- no manual login.")

$btnClearCache = New-Object System.Windows.Forms.Button
$btnClearCache.Location = New-Object System.Drawing.Point(355, 212)
$btnClearCache.Size = New-Object System.Drawing.Size(160, 28)
$btnClearCache.Text = "Cle&ar Cache"
$btnClearCache.Enabled = $false
$form.Controls.Add($btnClearCache)
$toolTip.SetToolTip($btnClearCache, "npm cache clean --force, plus known-safe OpenClaw leftover files. Never touches live config, sessions, or credentials.")

# Fourth row: troubleshooting. Diagnose & Fix checks for every known trap and offers safe fixes;
# Upstream Report writes a bug report for OpenClaw with personal details taken out; Plugin Times
# shows each plugin's start-up cost and can test a start-up without one.
$btnDiagnose = New-Object System.Windows.Forms.Button
$btnDiagnose.Location = New-Object System.Drawing.Point(15, 246)
$btnDiagnose.Size = New-Object System.Drawing.Size(160, 28)
$btnDiagnose.Text = "Diagnose && F&ix..."
$form.Controls.Add($btnDiagnose)
$toolTip.SetToolTip($btnDiagnose, "Check Node, the openclaw command, the gateway task, its lock and port, the watchdog, stuck commands, disk space and config -- and fix what can be fixed safely, one click each (asks first).")

$btnReport = New-Object System.Windows.Forms.Button
$btnReport.Location = New-Object System.Drawing.Point(185, 246)
$btnReport.Size = New-Object System.Drawing.Size(160, 28)
$btnReport.Text = "Upstream R&eport..."
$form.Controls.Add($btnReport)
$btnPluginTimes = New-Object System.Windows.Forms.Button
$btnPluginTimes.Location = New-Object System.Drawing.Point(355, 246)
$btnPluginTimes.Size = New-Object System.Drawing.Size(160, 28)
$btnPluginTimes.Text = "Plugin Ti&mes..."
$form.Controls.Add($btnPluginTimes)
$toolTip.SetToolTip($btnPluginTimes, "How long each plugin takes to load at gateway start-up, and a one-click test: turn a plugin off, restart, and measure the start-up without it.")

$toolTip.SetToolTip($btnReport, "Write a bug report for OpenClaw's developers: versions, uptime, freezes and their causes, start-up times, top errors. Personal details and anything token-like are taken out; nothing is sent.")

# Flat styling + hover color for every button on the main window, applied from one place --
# Upgrade Now alone gets the accent/primary treatment since it's the main action, everything
# else gets the same neutral flat style so the window doesn't turn into a wall of equally
# "loud" buttons.
foreach ($b in @($btnRefreshGateway, $btnToggleWatchdog, $btnBackups, $btnUpdatePlugins,
                 $btnRunDoctor, $btnViewLog, $btnViewCrashes, $btnRestartGateway, $btnRollback,
                 $btnOpenPortal, $btnClearCache, $btnStopLockHolder, $btnDiagnose, $btnReport, $btnPluginTimes)) {
    Set-FlatButtonStyle $b
}
Set-FlatButtonStyle $btnUpgrade -Primary $true

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Location = New-Object System.Drawing.Point(15, 288)
$progress.Size = New-Object System.Drawing.Size(520, 22)
$progress.Style = "Blocks"
$progress.Value = 0
$form.Controls.Add($progress)

# Busy = a moving marquee; idle = an empty bar. Switching Style rather than only setting the
# marquee speed to 0, which under visual styles leaves a frozen stripe that looks like progress.
# $Change: OpenClaw is being changed, so Windows shows why a shutdown should wait.
function Set-Busy([bool]$on, [bool]$Change = $true) {
    if ($Change -or -not $on) { try { [void][OCTool.Keeper]::HoldShutdown($form.Handle, $(if ($on) { "OpenClaw is being changed. Give it a few minutes: cut off now, it can be left without a running gateway." } else { [NullString]::Value })) } catch {} }
    if ($on) {
        $progress.Style = "Marquee"
        $progress.MarqueeAnimationSpeed = 30
    } else {
        $progress.MarqueeAnimationSpeed = 0
        $progress.Style = "Blocks"
        $progress.Value = 0
    }
}

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(15, 318)
$txtLog.Size = New-Object System.Drawing.Size(520, 265)
$txtLog.Multiline = $true
$txtLog.ScrollBars = "Vertical"
$txtLog.ReadOnly = $true
$txtLog.BackColor = [System.Drawing.Color]::Black
$txtLog.ForeColor = [System.Drawing.Color]::LightGray
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 9)
$form.Controls.Add($txtLog)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Location = New-Object System.Drawing.Point(15, 589)
$lblStatus.Size = New-Object System.Drawing.Size(520, 20)
$lblStatus.Text = "Ready."; $lblStatus.AutoEllipsis = $true
$form.Controls.Add($lblStatus)

$sep = New-Object System.Windows.Forms.Label
$sep.Location = New-Object System.Drawing.Point(15, 612)
$sep.Size = New-Object System.Drawing.Size(520, 2)
$sep.BorderStyle = "Fixed3D"
$form.Controls.Add($sep)

$lblVersionFooter = New-Object System.Windows.Forms.Label
$lblVersionFooter.Location = New-Object System.Drawing.Point(15, 619)
$lblVersionFooter.Size = New-Object System.Drawing.Size(45, 20)
$lblVersionFooter.Text = "v$toolVersion"
$lblVersionFooter.ForeColor = [System.Drawing.Color]::Gray
$lblVersionFooter.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($lblVersionFooter)

$linkAbout = New-Object System.Windows.Forms.LinkLabel
$linkAbout.Location = New-Object System.Drawing.Point(61, 619)
$linkAbout.Size = New-Object System.Drawing.Size(40, 20)
$linkAbout.Text = "About"
$linkAbout.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkAbout)

$linkTour = New-Object System.Windows.Forms.LinkLabel
$linkTour.Location = New-Object System.Drawing.Point(102, 619)
$linkTour.Size = New-Object System.Drawing.Size(32, 20)
$linkTour.Text = "Tour"
$linkTour.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkTour)

$linkUptime = New-Object System.Windows.Forms.LinkLabel
$linkSettings = New-Object System.Windows.Forms.LinkLabel
$linkSettings.Location = New-Object System.Drawing.Point(135, 619)
$linkSettings.Size = New-Object System.Drawing.Size(50, 20)
$linkSettings.Text = "Settings"
$linkSettings.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkSettings)

# Watched OpenClaw issues (Show-WatchedIssues); bold with a count while there's news.
$linkIssues = New-Object System.Windows.Forms.LinkLabel
$linkIssues.Location = New-Object System.Drawing.Point(186, 619)
$linkIssues.Size = New-Object System.Drawing.Size(56, 20)
$linkIssues.Text = "Issues"
$linkIssues.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkIssues)

# Security Check; bold with a count while there are known holes (Update-SecurityLink).
$linkSecurity = New-Object System.Windows.Forms.LinkLabel
$linkSecurity.Location = New-Object System.Drawing.Point(243, 619)
$linkSecurity.Size = New-Object System.Drawing.Size(76, 20)
$linkSecurity.Text = "Security"
$linkSecurity.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkSecurity)
$toolTip.SetToolTip($linkSecurity, "Known security holes, who else can read OpenClaw's data, and what OpenClaw's own security check says.")

$linkUptime.Location = New-Object System.Drawing.Point(320, 619)
$linkUptime.Size = New-Object System.Drawing.Size(105, 20)
$linkUptime.Text = "Uptime history"
$linkUptime.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkUptime)
$toolTip.SetToolTip($linkUptime, "Gateway uptime and every outage the watchdog has logged, with what caused it.")

$linkCheckUpdate = New-Object System.Windows.Forms.LinkLabel
$linkCheckUpdate.Location = New-Object System.Drawing.Point(426, 619)
$linkCheckUpdate.Size = New-Object System.Drawing.Size(109, 20)
$linkCheckUpdate.Text = "Check for updates"
$linkCheckUpdate.TextAlign = "MiddleRight"
$linkCheckUpdate.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkCheckUpdate)

$linkAbout.Add_Click({
    [System.Windows.Forms.MessageBox]::Show(
        "Unofficial Upgrade Tool for OpenClaw`nVersion $toolVersion`n`nA one-click upgrade/maintenance GUI for a local OpenClaw gateway on Windows.`n`nNot made, endorsed or supported by the OpenClaw Foundation. MIT license.`n`nhttps://github.com/Cobra11Murderer/unofficial-upgrade-tool-for-openclaw`n`nPress F5 to refresh status, Esc to close (or hide to the tray).",
        "About", "OK", "Information") | Out-Null
}.GetNewClosure())

# --- Guided tour -------------------------------------------------------------------------
# A small borderless "frame" window positioned exactly around the target control, using the
# standard WinForms transparent-window trick: the outer form is opaque in the accent color,
# an inner Panel exactly the size of the target is colored with TransparencyKey's color, so
# that inner area renders as see-through (showing the real window underneath) while the few
# pixels around it stay opaque, reading as a highlight ring. Not click-through -- the tour is
# narration, not something you operate the real buttons through mid-step.
function Show-TourHighlight([System.Windows.Forms.Control]$target) {
    $topLeft = $target.PointToScreen([System.Drawing.Point]::Empty)
    $pad = 5
    $frame = New-Object System.Windows.Forms.Form
    $frame.FormBorderStyle = "None"
    $frame.ShowInTaskbar = $false
    $frame.TopMost = $true
    $frame.StartPosition = "Manual"
    $frame.Location = New-Object System.Drawing.Point(($topLeft.X - $pad), ($topLeft.Y - $pad))
    $frame.Size = New-Object System.Drawing.Size(($target.Width + 2 * $pad), ($target.Height + 2 * $pad))
    $frame.BackColor = $colorAccent
    $keyColor = [System.Drawing.Color]::FromArgb(255, 255, 0, 255)
    $inner = New-Object System.Windows.Forms.Panel
    $inner.BackColor = $keyColor
    $inner.Location = New-Object System.Drawing.Point($pad, $pad)
    $inner.Size = $target.Size
    $frame.Controls.Add($inner)
    $frame.TransparencyKey = $keyColor
    $frame.Show()
    return $frame
}

# One step's caption bubble: title, body text, and Back/Next/Skip -- a small FixedToolWindow
# positioned near the target (below it if there's room on screen, otherwise above), returning
# which way the user navigated so Show-Tour's loop can decide the next index.
function Show-TourStepDialog([System.Windows.Forms.Control]$target, [string]$title, [string]$text, [bool]$showBack, [bool]$isLast) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.FormBorderStyle = "FixedToolWindow"
    $dlg.Text = "Tour"
    $dlg.ShowInTaskbar = $false
    $dlg.TopMost = $true
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    # Total form size, not client area -- FixedToolWindow's own title bar eats ~30px of this,
    # which wasn't accounted for before and clipped the button row at the bottom (confirmed
    # live: "Skip tour"/"Back"/"Next" all rendered cramped right at the window's edge).
    $dlg.Size = New-Object System.Drawing.Size(330, 230)
    $dlg.StartPosition = "Manual"
    $dlg.BackColor = [System.Drawing.Color]::White
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    # Positioned entirely outside the main window -- never overlapping it. Two earlier attempts
    # (beside it with a left/right fallback, then always-below-or-above) each still overlapped
    # the window on a real layout where the preferred side(s) didn't have enough room and the
    # screen-edge clamp pulled the dialog back on top of the window. This picks whichever of the
    # four sides (below/above/right/left) actually has the most free space, so it degrades to
    # the least-bad option instead of a fixed preference order that can run out of room.
    $screen = [System.Windows.Forms.Screen]::FromControl($target).WorkingArea
    $mainBounds = $form.Bounds
    $roomBelow = $screen.Bottom - $mainBounds.Bottom
    $roomAbove = $mainBounds.Top - $screen.Top
    $roomRight = $screen.Right - $mainBounds.Right
    $roomLeft  = $mainBounds.Left - $screen.Left
    $best = @("below", $roomBelow), @("above", $roomAbove), @("right", $roomRight), @("left", $roomLeft) |
        Sort-Object { $_[1] } -Descending | Select-Object -First 1
    switch ($best[0]) {
        "below" { $x = $mainBounds.Left; $y = $mainBounds.Bottom + 10 }
        "above" { $x = $mainBounds.Left; $y = $mainBounds.Top - $dlg.Height - 10 }
        "right" { $x = $mainBounds.Right + 10; $y = $mainBounds.Top }
        "left"  { $x = $mainBounds.Left - $dlg.Width - 10; $y = $mainBounds.Top }
    }
    # Clamp onto the screen as a last resort (e.g. a very short/narrow display) -- this can
    # still end up adjacent to the window rather than fully clear of it in that case, but never
    # worse than the chosen side already was.
    if ($x + $dlg.Width -gt $screen.Right) { $x = $screen.Right - $dlg.Width - 5 }
    if ($x -lt $screen.Left) { $x = $screen.Left + 5 }
    if ($y + $dlg.Height -gt $screen.Bottom) { $y = $screen.Bottom - $dlg.Height - 5 }
    if ($y -lt $screen.Top) { $y = $screen.Top + 5 }
    $dlg.Location = New-Object System.Drawing.Point($x, $y)

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.Location = New-Object System.Drawing.Point(15, 15)
    $lblTitle.Size = New-Object System.Drawing.Size(300, 24)
    $lblTitle.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
    $lblTitle.ForeColor = $colorAccent
    $lblTitle.Text = $title
    $dlg.Controls.Add($lblTitle)

    $lblBody = New-Object System.Windows.Forms.Label
    $lblBody.Location = New-Object System.Drawing.Point(15, 44)
    $lblBody.Size = New-Object System.Drawing.Size(300, 95)
    $lblBody.Text = $text
    $dlg.Controls.Add($lblBody)

    $btnSkip = New-Object System.Windows.Forms.Button
    $btnSkip.Text = "Skip tour"
    $btnSkip.Size = New-Object System.Drawing.Size(85, 30)
    $btnSkip.Location = New-Object System.Drawing.Point(15, 150)
    Set-FlatButtonStyle $btnSkip
    $dlg.Controls.Add($btnSkip)

    $btnBack = New-Object System.Windows.Forms.Button
    $btnBack.Text = "< Back"
    $btnBack.Size = New-Object System.Drawing.Size(75, 30)
    $btnBack.Location = New-Object System.Drawing.Point(140, 150)
    $btnBack.Enabled = $showBack
    Set-FlatButtonStyle $btnBack
    $dlg.Controls.Add($btnBack)

    $btnNext = New-Object System.Windows.Forms.Button
    $btnNext.Text = $(if ($isLast) { "Done" } else { "Next >" })
    $btnNext.Size = New-Object System.Drawing.Size(90, 30)
    $btnNext.Location = New-Object System.Drawing.Point(225, 150)
    Set-FlatButtonStyle $btnNext -Primary $true
    $dlg.Controls.Add($btnNext)

    # DialogResult rather than click handlers setting $script:tourNav: a .GetNewClosure() handler
    # gets its own module scope, so its $script: writes never reached this function and every
    # step returned "skip" -- the tour silently ended after step 1.
    $btnSkip.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnBack.DialogResult = [System.Windows.Forms.DialogResult]::Retry
    $btnNext.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.AcceptButton = $btnNext
    $dlg.CancelButton = $btnSkip

    $choice = $dlg.ShowDialog()
    $dlg.Dispose()
    switch ($choice) {
        ([System.Windows.Forms.DialogResult]::OK)    { return "next" }
        ([System.Windows.Forms.DialogResult]::Retry) { return "back" }
        default                                      { return "skip" }
    }
}

function Show-Tour {
    $steps = @(
        @{ Control = $lblGateway;      Title = "Gateway status";   Text = "Live status of your OpenClaw gateway -- up or down, which port, and the last watchdog event. Refreshes automatically every 10 seconds." }
        @{ Control = $btnToggleWatchdog; Title = "Watchdog toggle"; Text = "Turns the external auto-restart watchdog on or off. Every action below already pauses and resumes it automatically -- this is only for leaving it off on purpose." }
        @{ Control = $btnUpgrade;      Title = "Upgrade Now";      Text = "The main action: a real backup while npm installs the new version next to the current one, then a graceful stop, the switch, doctor --fix, restart, and a wait to confirm the gateway actually comes back up." }
        @{ Control = $btnRollback;     Title = "Rollback";         Text = "Picked a bad version? The one you had before is still here, so going back is quick. If it can't read today's data, your data from before the upgrade comes back with it." }
        @{ Control = $btnBackups;      Title = "Backups";          Text = "All backups, and whether each one was proven to work. Set up automatic ones here, with a second copy on another drive, or go back to any of them." }
        @{ Control = $btnDiagnose;     Title = "Diagnose & Fix";   Text = "Something off? This checks for the usual traps on Windows, says in plain words what it found, and offers fixes that ask first." }
        @{ Control = $btnViewCrashes;  Title = "Recent Crashes";   Text = "Browse past crash bundles with their error and slowest startup phases. From here you can also export a diagnostics bundle to share when asking for help." }
        @{ Control = $btnOpenPortal;   Title = "Open Portal";      Text = "Jumps straight to the gateway's own web Control UI, already signed in with a short-lived token -- no manual login." }
        @{ Control = $linkSecurity;    Title = "Security";         Text = "Known security holes in your OpenClaw, its plugins and Node.js, who else on this PC can read its data, and what OpenClaw's own security check says, in plain words." }
        @{ Control = $linkUptime;      Title = "Uptime";           Text = "How often the gateway was down and why, when it froze, and whether the last upgrade made things better or worse." }
        @{ Control = $linkCheckUpdate; Title = "This tool updates itself too"; Text = "Click here anytime to check whether a newer version of this upgrade tool is out." }
    )
    $i = 0
    while ($i -ge 0 -and $i -lt $steps.Count) {
        $step = $steps[$i]
        $highlight = Show-TourHighlight $step.Control
        try {
            $nav = Show-TourStepDialog $step.Control $step.Title $step.Text ($i -gt 0) ($i -eq $steps.Count - 1)
        } finally {
            $highlight.Close()
            $highlight.Dispose()
        }
        switch ($nav) {
            "next" { $i++ }
            "back" { $i-- }
            default { $i = -1 }
        }
    }
}

$linkTour.Add_Click({
    try { Show-Tour } catch { Log "TOUR ERROR: $($_.Exception.Message)" }
}.GetNewClosure())

function Append-Log([string]$text) {
    $txtLog.AppendText("$text`r`n")
    try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $text" | Out-File -FilePath $runLogFile -Append -Encoding utf8 } catch {}
}

function Write-RunMarker([string]$text) {
    # Cap the file at ~5MB by dropping it to its last ~1000 lines before it grows unbounded --
    # this tool runs occasionally, not continuously, so simple truncation is enough; no need for
    # dated rotation like the watchdog log.
    try {
        if ((Test-Path $runLogFile) -and (Get-Item $runLogFile).Length -gt 5MB) {
            $tail = Get-Content $runLogFile -Tail 1000
            Set-Content -Path $runLogFile -Value $tail -Encoding utf8
        }
    } catch {}
    try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $text" | Out-File -FilePath $runLogFile -Append -Encoding utf8 } catch {}
}

# Opens a separate, independent window that live-tails this month's watchdog log -- the same
# file this whole session's manual diagnosis kept reading by hand (Get-Content -Tail). Reads
# with FileShare.ReadWrite so it never fights the watchdog task's own writer for the file.
function Show-LiveLogViewer {
    $logForm = New-Object System.Windows.Forms.Form
    Set-EscCloses $logForm
    $logForm.Text = "Gateway Watchdog Log (live)"
    if ($form.Icon) { $logForm.Icon = $form.Icon }
    $logForm.Size = New-Object System.Drawing.Size(760, 520)
    $logForm.StartPosition = "CenterScreen"
    $logForm.Font = New-Object System.Drawing.Font("Segoe UI", 9)

    $logTop = New-Object System.Windows.Forms.Panel
    $logTop.Dock = "Top"
    $logTop.Height = 26
    $logForm.Controls.Add($logTop)
    $logStatus = New-Object System.Windows.Forms.Label
    $logStatus.Dock = "Fill"
    $logStatus.Padding = New-Object System.Windows.Forms.Padding(8, 5, 0, 0)
    $logStatus.AutoEllipsis = $true
    $logStatus.Text = "Watching: ..."
    $logTop.Controls.Add($logStatus)

    $btnCopyLog = New-Object System.Windows.Forms.Button
    $btnCopyLog.Text = "Copy All"
    $btnCopyLog.Width = 90
    $btnCopyLog.Dock = "Right"
    $logTop.Controls.Add($btnCopyLog)

    $logBox = New-Object System.Windows.Forms.TextBox
    $logBox.Multiline = $true
    $logBox.ScrollBars = "Vertical"
    $logBox.ReadOnly = $true
    $logBox.Dock = "Fill"
    $logBox.BackColor = [System.Drawing.Color]::Black
    $logBox.ForeColor = [System.Drawing.Color]::LightGreen
    $logBox.Font = New-Object System.Drawing.Font("Consolas", 9)
    $logForm.Controls.Add($logBox)
    $logBox.BringToFront()   # laid out last, so it gets what the line above leaves (that line used to cover the first line of the log)

    $btnCopyLog.Add_Click({
        try {
            if ($logBox.TextLength -gt 0) {
                [System.Windows.Forms.Clipboard]::SetText($logBox.Text)
            }
        } catch { Log "COPY LOG ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $logState = [PSCustomObject]@{ Path = $null; Position = [int64]0 }

    $refresh = {
        $path = "$env:USERPROFILE\.openclaw\logs\watchdog-$(Get-Date -Format yyyy-MM).log"
        if ($path -ne $logState.Path) {
            $logState.Path = $path
            $logState.Position = 0
            $logBox.Clear()
        }
        if (-not (Test-Path $path)) {
            $logStatus.Text = "Watching: $path (file doesn't exist yet)"
            return
        }
        try {
            $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                if ($fs.Length -lt $logState.Position) { $logState.Position = 0; $logBox.Clear() }  # rotated/truncated
                $fs.Seek($logState.Position, [System.IO.SeekOrigin]::Begin) | Out-Null
                $reader = New-Object System.IO.StreamReader($fs)
                $newText = $reader.ReadToEnd()
                $logState.Position = $fs.Position
                if ($newText) {
                    $wasAtBottom = ($logBox.SelectionStart -ge $logBox.TextLength - 1)
                    $logBox.AppendText($newText)
                    if ($wasAtBottom -or $logBox.Text.Length -eq $newText.Length) {
                        $logBox.SelectionStart = $logBox.TextLength
                        $logBox.ScrollToCaret()
                    }
                }
            } finally { $fs.Dispose() }
            $logStatus.Text = "Watching: $path (auto-refreshes every 2s)"
        } catch {
            $logStatus.Text = "Watching: $path (read error: $($_.Exception.Message))"
        }
    }.GetNewClosure()
    # GetNewClosure() above (and on both handlers below) is required: a plain `{...}` scriptblock
    # used as a WinForms event handler does NOT keep access to this function's local variables
    # once Show-LiveLogViewer has returned -- confirmed live, `$refresh` was $null by the time
    # Shown actually fired, throwing "expression after '&' produced an object that was not
    # valid". GetNewClosure() bakes the current local-variable bindings into the scriptblock.

    $tailTimer = New-Object System.Windows.Forms.Timer
    $tailTimer.Interval = 2000
    $tailTimer.Add_Tick($refresh)
    $logForm.Add_Shown({ $refresh.Invoke(); $tailTimer.Start() }.GetNewClosure())
    $logForm.Add_FormClosed({ $tailTimer.Stop(); $tailTimer.Dispose() }.GetNewClosure())

    $logForm.Show() | Out-Null
}

$btnViewLog.Add_Click({
    try { Show-LiveLogViewer } catch { Log "VIEW LOG ERROR: $($_.Exception.Message)" }
})

# Lists ~\.openclaw\logs\stability\*.json crash bundles (newest first) and, on selection, shows
# the error plus its slowest startup phases -- the exact two things manually dug out of these
# files, by hand, for every gateway outage diagnosed this session and the many before it.
function Show-CrashViewer {
    $crashForm = New-Object System.Windows.Forms.Form
    Set-EscCloses $crashForm
    $crashForm.Text = "OpenClaw Recent Crashes and Outages"
    if ($form.Icon) { $crashForm.Icon = $form.Icon }
    $crashForm.Size = New-Object System.Drawing.Size(820, 520)
    $crashForm.StartPosition = "CenterScreen"
    $crashForm.Font = New-Object System.Drawing.Font("Segoe UI", 9)

    $split = New-Object System.Windows.Forms.SplitContainer
    $split.Dock = "Fill"
    $split.SplitterDistance = 280
    $crashForm.Controls.Add($split)

    $listBox = New-Object System.Windows.Forms.ListBox
    $listBox.Dock = "Fill"
    $listBox.Font = New-Object System.Drawing.Font("Consolas", 8.5)
    $split.Panel1.Controls.Add($listBox)

    $btnExportDiag = New-Object System.Windows.Forms.Button
    $btnExportDiag.Dock = "Bottom"
    $btnExportDiag.Height = 28
    $btnExportDiag.Text = "Export Diagnostics..."
    $split.Panel1.Controls.Add($btnExportDiag)

    $btnRefreshCrashes = New-Object System.Windows.Forms.Button
    $btnRefreshCrashes.Dock = "Bottom"
    $btnRefreshCrashes.Height = 28
    $btnRefreshCrashes.Text = "Refresh"
    $split.Panel1.Controls.Add($btnRefreshCrashes)

    $btnCopyDetail = New-Object System.Windows.Forms.Button
    $btnCopyDetail.Dock = "Bottom"
    $btnCopyDetail.Height = 28
    $btnCopyDetail.Text = "Copy Details"
    $split.Panel2.Controls.Add($btnCopyDetail)

    $btnOpenItem = New-Object System.Windows.Forms.Button
    $btnOpenItem.Dock = "Bottom"
    $btnOpenItem.Height = 28
    $btnOpenItem.Text = "Open in Explorer"
    $split.Panel2.Controls.Add($btnOpenItem)

    $detailBox = New-Object System.Windows.Forms.TextBox
    $detailBox.Multiline = $true
    $detailBox.ScrollBars = "Vertical"
    $detailBox.ReadOnly = $true
    $detailBox.Dock = "Fill"
    $detailBox.BackColor = [System.Drawing.Color]::Black
    $detailBox.ForeColor = [System.Drawing.Color]::LightGray
    $detailBox.Font = New-Object System.Drawing.Font("Consolas", 9)
    $split.Panel2.Controls.Add($detailBox)
    # Fill-docked controls must be docked last (front of the z-order), or they cover the
    # bottom-docked buttons -- Copy Details was never visible before this.
    $detailBox.BringToFront()

    $btnCopyDetail.Add_Click({
        try {
            if ($detailBox.TextLength -gt 0) {
                [System.Windows.Forms.Clipboard]::SetText($detailBox.Text)
            }
        } catch { Log "COPY DETAIL ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $stabilityDir = "$env:USERPROFILE\.openclaw\logs\stability"
    $snapshotDir = "$env:USERPROFILE\.openclaw\logs\gateway-down"
    # Parallel list, indexed the same as $listBox.Items -- simpler and collision-proof vs.
    # keying a hashtable by the display label, which isn't guaranteed unique to the minute.
    # Holds a crash bundle's .json path or a gateway-down snapshot's folder path.
    $filePaths = New-Object 'System.Collections.Generic.List[string]'

    $loadList = {
        $listBox.Items.Clear()
        $filePaths.Clear()
        $detailBox.Text = ""
        $entries = New-Object System.Collections.ArrayList
        foreach ($f in @(Get-ChildItem $stabilityDir -Filter "*.json" -ErrorAction SilentlyContinue)) {
            $reason = ($f.Name -replace '^openclaw-stability-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z-\d+-', '') -replace '\.json$', ''
            [void]$entries.Add([PSCustomObject]@{ Time = $f.LastWriteTime; Label = "crash  $reason"; Path = $f.FullName })
        }
        foreach ($d in @(Get-ChildItem $snapshotDir -Directory -ErrorAction SilentlyContinue)) {
            [void]$entries.Add([PSCustomObject]@{ Time = $d.CreationTime; Label = "DOWN   gateway-down snapshot"; Path = $d.FullName })
        }
        if ($entries.Count -eq 0) {
            $detailBox.Text = "No crash bundles in:`r`n$stabilityDir`r`n`r`nand no gateway-down snapshots in:`r`n$snapshotDir`r`n`r`nThat's a good sign."
            return
        }
        foreach ($e in ($entries | Sort-Object Time -Descending)) {
            [void]$listBox.Items.Add("$($e.Time.ToString('yyyy-MM-dd HH:mm'))  $($e.Label)")
            $filePaths.Add($e.Path)
        }
        $detailBox.Text = "$($entries.Count) item(s). Select one on the left for details.`r`n`r`n" +
            "crash = a bundle OpenClaw wrote itself when its gateway failed.`r`n" +
            "DOWN  = a snapshot the watchdog (or this tool) saved when it found the gateway down: OpenClaw's log tail, who held the gateway lock, processes, task state, Windows errors."
    }.GetNewClosure()

    $btnOpenItem.Add_Click({
        try {
            $idx = $listBox.SelectedIndex
            $target = $(if ($idx -ge 0 -and $idx -lt $filePaths.Count) { $filePaths[$idx] } elseif (Test-Path $snapshotDir) { $snapshotDir } else { $stabilityDir })
            if (Test-Path $target -PathType Container) { Start-Process explorer.exe "`"$target`"" }
            elseif (Test-Path $target) { Start-Process explorer.exe "/select,`"$target`"" }
        } catch { Log "OPEN ITEM ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $showDetail = {
        $idx = $listBox.SelectedIndex
        if ($idx -lt 0 -or $idx -ge $filePaths.Count) { return }
        $path = $filePaths[$idx]
        if (Test-Path $path -PathType Container) {
            try {
                $text = New-Object 'System.Collections.Generic.List[string]'
                $text.Add("Folder: $path")
                $text.Add("")
                $summary = Join-Path $path 'summary.txt'
                if (Test-Path $summary) { foreach ($l in (Get-Content $summary)) { $text.Add($l) } }
                $tail = Join-Path $path 'openclaw-log-tail.txt'
                if (Test-Path $tail) {
                    $text.Add("")
                    $text.Add("== OpenClaw log, last 60 lines (full tail in openclaw-log-tail.txt) ==")
                    foreach ($l in (Get-Content $tail -Tail 60)) { $text.Add($(if ($l.Length -gt 600) { $l.Substring(0, 600) + '...' } else { $l })) }
                }
                $detailBox.Text = ($text -join "`r`n")
            } catch {
                $detailBox.Text = "Could not read:`r`n$path`r`n`r`n$($_.Exception.Message)"
            }
            return
        }
        try {
            $json = Get-Content $path -Raw | ConvertFrom-Json
            $lines = New-Object 'System.Collections.Generic.List[string]'
            $lines.Add("File: $path")
            $lines.Add("Reason: $($json.reason)")
            $lines.Add("Generated: $($json.generatedAt)")
            if ($json.error) {
                $lines.Add("")
                $lines.Add("Error: $($json.error.name): $($json.error.message)")
            }
            if ($json.snapshot -and $json.snapshot.events) {
                $lines.Add("")
                $lines.Add("Slowest startup phases (the usual place to look -- one phase taking")
                $lines.Add("far longer than the rest is what actually caused the timeout):")
                $sorted = $json.snapshot.events | Where-Object { $_.durationMs } | Sort-Object -Property durationMs -Descending | Select-Object -First 8
                foreach ($e in $sorted) {
                    $lines.Add(("  {0,9:N1}ms  {1}" -f $e.durationMs, $e.phase))
                }
            }
            $detailBox.Text = ($lines -join "`r`n")
        } catch {
            $detailBox.Text = "Could not parse:`r`n$path`r`n`r`n$($_.Exception.Message)"
        }
    }.GetNewClosure()

    $listBox.Add_SelectedIndexChanged($showDetail)
    $btnRefreshCrashes.Add_Click($loadList)
    # Purely additive and read-only: copies (never moves or deletes) this month's watchdog log,
    # this tool's own run logs, and every crash bundle into a single timestamped zip on the
    # Desktop, for sharing when asking for help. Deliberately doesn't touch openclaw.json,
    # credentials, or sessions -- same "never touch live config/secrets" rule as Clear Cache.
    $btnExportDiag.Add_Click({
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
            $stageDir = Join-Path $env:TEMP "openclaw-diag-$stamp"
            New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

            $watchdogLog = "$env:USERPROFILE\.openclaw\logs\watchdog-$(Get-Date -Format yyyy-MM).log"
            foreach ($f in @($watchdogLog, $logFile, $runLogFile)) {
                if (Test-Path $f) { Copy-Item $f -Destination $stageDir -ErrorAction SilentlyContinue }
            }
            if (Test-Path $stabilityDir) {
                $crashDest = Join-Path $stageDir "stability"
                New-Item -ItemType Directory -Path $crashDest -Force | Out-Null
                Get-ChildItem $stabilityDir -Filter "*.json" -ErrorAction SilentlyContinue |
                    Copy-Item -Destination $crashDest -ErrorAction SilentlyContinue
            }
            if (Test-Path $snapshotDir) {
                Copy-Item $snapshotDir -Destination (Join-Path $stageDir "gateway-down") -Recurse -ErrorAction SilentlyContinue
            }

            $desktop = [Environment]::GetFolderPath("Desktop")
            $zipPath = Join-Path $desktop "openclaw-diagnostics-$stamp.zip"
            [System.IO.Compression.ZipFile]::CreateFromDirectory($stageDir, $zipPath)
            Remove-Item $stageDir -Recurse -Force -ErrorAction SilentlyContinue

            [System.Windows.Forms.MessageBox]::Show(
                "Diagnostics bundle created:`n$zipPath`n`nContains: this month's watchdog log, this tool's own logs, all crash bundles, and the gateway-down snapshots. Nothing from openclaw.json, credentials, or sessions is included -- but the snapshots hold the tail of OpenClaw's own log, which can include message text. Look it over before sharing.",
                "Export Diagnostics", "OK", "Information") | Out-Null
        } catch {
            Log "EXPORT DIAGNOSTICS ERROR: $($_.Exception.Message)"
            [System.Windows.Forms.MessageBox]::Show("Could not create the diagnostics bundle: $($_.Exception.Message)", "Export Diagnostics", "OK", "Error") | Out-Null
        }
    }.GetNewClosure())
    # Set once the window has its real size: set earlier, the splitter clamps against the
    # container's default width and the details pane ends up a sliver.
    $crashForm.Add_Shown({ $split.SplitterDistance = 330; $loadList.Invoke() }.GetNewClosure())

    $crashForm.Show() | Out-Null
}

# --- Uptime history -----------------------------------------------------------------------------
# Built from the watchdog's own monthly logs (~\.openclaw\logs\watchdog-yyyy-MM.log): an outage
# runs from a RECOVERED line's "down since" (or the first DOWN line's time minus its "down for")
# to that RECOVERED line. The watchdog probes every 5 minutes, so starts and ends are +-5 min.
# Stretches with no watchdog line for 15+ minutes inside an outage mean the watchdog itself wasn't
# running (PC asleep or off) and are reported as "not observed" instead of counted as downtime.
# Jobs this tool runs pause the watchdog, so planned downtime (upgrades) isn't counted either.
$uptimeSrc = @'
# Outages that don't count (the PC was overloaded, say), by their start: ~\.openclaw\upgrade-tool-uptime.json.
# The watchdog's upgrade results skip them too.
function Get-IgnoredOutages { try { @((Get-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-uptime.json" -Raw -ErrorAction Stop | ConvertFrom-Json).ignored | Where-Object { $_ } | ForEach-Object { [datetime]$_ }) } catch { @() } }
function Get-OutageHistory {
    $logDir = "$env:USERPROFILE\.openclaw\logs"
    $crashes = @(Get-ChildItem "$logDir\stability" -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object {
        [PSCustomObject]@{ Time = $_.LastWriteTime; Reason = (($_.Name -replace '^openclaw-stability-.*?Z-\d+-', '') -replace '\.json$', '') } })
    $snaps = @(Get-ChildItem "$logDir\gateway-down" -Directory -ErrorAction SilentlyContinue)
    $outages = New-Object System.Collections.ArrayList
    $open = $null
    $prevTime = $null
    $firstSeen = $null
    $preemptAt = $null   # a PREEMPT line: the outage that follows was the watchdog's own restart
    $culture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
    foreach ($f in @(Get-ChildItem $logDir -Filter 'watchdog-*.log' -ErrorAction SilentlyContinue | Sort-Object Name)) {
        foreach ($line in [System.IO.File]::ReadAllLines($f.FullName)) {
            if ($line -notmatch '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] (.*)$') { continue }
            $t = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $culture)
            $msg = $Matches[2]
            if (-not $firstSeen) { $firstSeen = $t }
            if ($open -and $prevTime -and ($t - $prevTime).TotalMinutes -gt 15) { $open.Unobserved += ($t - $prevTime).TotalMinutes - 5 }
            if ($msg -match '^DOWN: .*down for ([\d,.]+) min') {
                if (-not $open) {
                    $mins = [double]($Matches[1] -replace ',', '')
                    $open = [PSCustomObject]@{ Start = $t.AddMinutes(-$mins); End = $null; Restarts = 0; Lock = $null; Unblocked = $null; Stuck = $false; Unobserved = 0.0; Probes = 0; Preempt = $false; FirstCause = $null; AutoFix = $null }
                    if ($preemptAt -and ($t - $preemptAt).TotalMinutes -le 15) { $open.Preempt = $true }
                    $preemptAt = $null
                }
                $open.Probes++
                if ($msg -match 'Lock: (role=(?!gateway)\S+ PID \d+ \((openclaw [\w-]+)[^)]*\)?.*)$' -and -not $open.Lock) { $open.Lock = $Matches[2] + ($(if ($msg -match 'from ([^()]+?) \(PID') { " from $($Matches[1])" } else { "" })) }
            } elseif ($msg -match '^Attempting automatic') {
                if ($open) { $open.Restarts++ }
            } elseif ($msg -match '^STUCK: stopped ') {
                if ($open) { $open.Stuck = $true }
            } elseif ($msg -match '^CAUSE \([\w-]+\): (.+)$') {
                # The watchdog's plain-words reason (v1.13.0+). First sentence only, e.g. "no gateway process is running".
                if ($open -and -not $open.FirstCause) { $open.FirstCause = ($Matches[1] -split '\.(\s|$)')[0] }
            } elseif ($msg -match '^AUTOFIX: (turned|removed) ') {
                if ($open) { $open.AutoFix = $(if ($Matches[1] -eq 'turned') { 'turned the gateway task back on' } else { 'removed a stale gateway lock' }) }
            } elseif ($msg -match '^PREEMPT: stopped ') {
                $preemptAt = $t
            } elseif ($msg -match '^UNBLOCK: stopped .*?\((openclaw [\w-]+)') {
                if ($open) { $open.Unblocked = $Matches[1] }
            } elseif ($msg -match '^RECOVERED: .*down since (.+?)\)\.?$') {
                $since = $null
                try { $since = [datetime]::Parse($Matches[1], $culture) } catch {}
                if (-not $open) { $open = [PSCustomObject]@{ Start = $since; End = $null; Restarts = 0; Lock = $null; Unblocked = $null; Stuck = $false; Unobserved = 0.0; Probes = 0; Preempt = $false; FirstCause = $null; AutoFix = $null } }
                if ($since -and $since -lt $open.Start) { $open.Start = $since }
                if (-not $open.Start) { $open.Start = $t }
                $open.End = $t
                [void]$outages.Add($open)
                $open = $null
            }
            $prevTime = $t
        }
    }
    if ($open) {
        $now = Get-Date
        if (($now - $prevTime).TotalMinutes -gt 15) { $open.Unobserved += ($now - $prevTime).TotalMinutes - 5 }
        [void]$outages.Add($open)
    }
    foreach ($o in $outages) {
        $end = $(if ($o.End) { $o.End } else { Get-Date })
        $total = ($end - $o.Start).TotalMinutes
        $o | Add-Member -NotePropertyName Minutes -NotePropertyValue ([math]::Max(0.0, $total - $o.Unobserved))
        # Plain loops, not Where-Object: this runs per outage and the pipeline version took ~1s.
        $crash = $null; $snap = $null
        foreach ($c in $crashes) { if ($c.Time -ge $o.Start.AddMinutes(-10) -and $c.Time -le $end) { $crash = $c; break } }
        foreach ($d in $snaps) { if ($d.CreationTime -ge $o.Start.AddMinutes(-1) -and $d.CreationTime -le $end.AddMinutes(1) -and (-not $snap -or $d.CreationTime -lt $snap.CreationTime)) { $snap = $d } }
        $cause = $(if (-not $o.End) { "ongoing" }
                   elseif ($o.Unblocked) { "auto-unblocked: $($o.Unblocked) held the lock" }
                   elseif ($o.Lock) { "blocked by $($o.Lock)" }
                   elseif ($o.Preempt) { "early restart -- the gateway was struggling" }
                   elseif ($o.Stuck) { "gateway stuck starting -- restarted by the watchdog" }
                   elseif ($crash) { "crash: $($crash.Reason)" }
                   elseif ($o.AutoFix) { "auto-fixed: the watchdog $($o.AutoFix)" }
                   elseif ($o.Restarts) { "restarted by the watchdog$(if ($o.FirstCause) { " -- $($o.FirstCause)" })" }
                   elseif ($o.FirstCause) { "came back on its own -- $($o.FirstCause)" }
                   else { "came back on its own" })
        $o | Add-Member -NotePropertyName Cause -NotePropertyValue $cause
        $o | Add-Member -NotePropertyName Snapshot -NotePropertyValue $(if ($snap) { $snap.FullName } else { $null })
    }
    # Out of Outages, so nothing that counts them has to know.
    $skip = @(Get-IgnoredOutages); $ignored = New-Object System.Collections.ArrayList
    if ($skip) {
        foreach ($o in @($outages)) { foreach ($s in $skip) { if ($o.End -and [math]::Abs(($o.Start - $s).TotalSeconds) -le 90) { [void]$ignored.Add($o); $outages.Remove($o); break } } }
    }
    [PSCustomObject]@{ Outages = $outages; Ignored = $ignored; Since = $firstSeen }
}

function Get-UptimePercent($history, [double]$days) {
    $now = Get-Date
    $from = $now.AddDays(-$days)
    if ($history.Since -and $history.Since -gt $from) { $from = $history.Since }
    $span = ($now - $from).TotalMinutes
    if ($span -le 0) { return $null }
    $down = 0.0; $count = 0
    foreach ($o in $history.Outages) {
        $end = $(if ($o.End) { $o.End } else { $now })
        if ($end -le $from) { continue }
        $start = $(if ($o.Start -lt $from) { $from } else { $o.Start })
        $part = ($end - $start).TotalMinutes
        $full = ($end - $o.Start).TotalMinutes
        # Scale out the unobserved share so the PC being asleep isn't counted as downtime.
        if ($full -gt 0) { $part *= $o.Minutes / $full }
        $down += $part; $count++
    }
    # 0.0, not 0: [math]::Max(0, <double>) picks the int overload and rounds the percentage.
    [PSCustomObject]@{ Percent = [math]::Max(0.0, 100 * (1 - $down / $span)); DownMinutes = $down; Count = $count }
}

function Format-Minutes([double]$m) {
    if ($m -lt 1) { return "<1 min" }
    if ($m -lt 90) { return "{0:N0} min" -f $m }
    if ($m -lt 2880) { return "{0:N1} h" -f ($m / 60) }
    "{0:N1} days" -f ($m / 1440)
}
'@
. ([scriptblock]::Create($uptimeSrc))

# --- What froze it, and the gateway's speed (v1.19.0) ---------------------------------------------
# Stretches with 45+ seconds of freezes in 5 minutes, from the watchdog's stall history (every run),
# with the reason it recorded for each (freeze-history.jsonl, v1.19.0 and later). Older ones only have
# a reason if the gateway was starting up then (startup-history.csv).
$freezeSrc = @'
function Get-FreezeHistory([double]$Days = 7, [datetime]$Now = (Get-Date), [string]$Dir = "$env:USERPROFILE\.openclaw\logs") {
    $inv = [Globalization.CultureInfo]::InvariantCulture; $from = $Now.AddDays(-$Days)
    $read = { param($n) $p = Join-Path $Dir $n; if (Test-Path -LiteralPath $p) { [IO.File]::ReadAllLines($p) } }
    $rec = @{}; $first = $from.ToString('yyyy-MM-dd HH:mm')
    foreach ($l in @(& $read 'freeze-history.jsonl')) {
        if ("$l" -notmatch '^\{"t":"([\d-]{10} \d\d:\d\d)"' -or [string]::CompareOrdinal($Matches[1], $first) -lt 0) { continue }
        $k = $Matches[1]; try { $rec[$k] = $l | ConvertFrom-Json } catch {}
    }
    $starts = @(foreach ($l in @(& $read 'startup-history.csv')) { if ("$l" -match '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d),(\d+)') { $t = [datetime]::ParseExact($Matches[1], 'yyyy-MM-ddTHH:mm:ss', $inv); [pscustomobject]@{ From = $t.AddSeconds(-[int]$Matches[2]); Ready = $t } } })
    $total = 0.0; $by = @{}; $eps = New-Object System.Collections.Generic.List[object]; $ep = $null
    foreach ($l in @(& $read 'stall-history.csv' | Sort-Object)) {
        if ("$l" -notmatch '^(\d{4}-\d\d-\d\dT\d\d:\d\d),(\d+)') { continue }
        $sec = [double]$Matches[2]; $t = [datetime]::ParseExact($Matches[1], 'yyyy-MM-ddTHH:mm', $inv)
        if ($t -lt $from -or $t -gt $Now) { continue }
        $total += $sec
        if ($sec -lt 45) { continue }
        $r = $null; foreach ($m in 0, -1, 1) { if (-not $r) { $r = $rec[$t.AddMinutes($m).ToString('yyyy-MM-dd HH:mm')] } }
        $code = ''; $text = ''; $who = @()
        if ($r) { $code = "$($r.code)"; $text = "$($r.text)"; $who = @($r.who | Where-Object { $_ }) }
        else { foreach ($s in $starts) { if ($t -ge $s.From -and $t.AddMinutes(-5) -le $s.Ready.AddMinutes(10)) { $code = 'startup'; $text = "The gateway was starting up (ready at $($s.Ready.ToString('h:mm tt')))."; break } } }
        if (-not $by[$code]) { $by[$code] = [pscustomobject]@{ Code = $code; Sec = 0.0; Who = @{} } }
        $by[$code].Sec += $sec
        for ($i = 0; $i -lt $who.Count; $i++) { $by[$code].Who["$($who[$i])"] = [double]$by[$code].Who["$($who[$i])"] + $sec / ($i + 1) }
        if (-not $ep -or ($t - $ep.End).TotalMinutes -gt 11) { $ep = [pscustomobject]@{ Start = $t.AddMinutes(-5); End = $t; Sec = 0.0; Code = ''; Text = ''; Runs = (New-Object System.Collections.Generic.List[object]) }; $eps.Add($ep) }
        $ep.End = $t; $ep.Sec += $sec; $ep.Runs.Add([pscustomobject]@{ T = $t; Sec = $sec; Code = $code; Text = $text })
    }
    foreach ($e in $eps) {
        # The reason behind most of it; its worst 5 minutes tell the story.
        $e.Code = ($e.Runs | Group-Object Code | Sort-Object { ($_.Group | Measure-Object Sec -Sum).Sum } -Descending | Select-Object -First 1).Name
        $e.Text = ($e.Runs | Where-Object { $_.Code -eq $e.Code } | Sort-Object Sec -Descending | Select-Object -First 1).Text
    }
    $reasons = @($by.Values | Sort-Object Sec -Descending | ForEach-Object { [pscustomobject]@{ Code = $_.Code; Name = (Get-FreezeName $_.Code); Sec = $_.Sec; Who = @($_.Who.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { $_.Key }) } })
    [pscustomobject]@{ TotalSec = $total; Sec = [double]($reasons | Measure-Object Sec -Sum).Sum; Reasons = $reasons; Episodes = $eps }
}
function Get-FreezeName([string]$Code) {
    switch ($Code) { 'slowcores' { 'Kept on the slow cores' } 'cpu' { 'The PC was busy' } 'own' { 'OpenClaw itself was busy' } 'startup' { 'Gateway starting up' } 'memory' { 'Its memory had gone to disk' } 'waiting' { 'Waiting, reason unclear' } default { 'Not recorded' } }
}
'@
. ([scriptblock]::Create($freezeSrc))

# Windows treats the gateway as a background program, which holds it back in two ways:
# - On a processor with fast and slow cores (many since 2021), such programs can be kept on the slow
#   ones, together with every Windows service. Measured here, with the slow ones busy: stand-ins for the
#   gateway were frozen 25-33 of 35 seconds that way, and never once they were told not to slow down.
# - Task Scheduler starts a task at priority 7 unless told otherwise: below-normal CPU, and low disk and
#   memory priority. OpenClaw asks for normal priority in tasks it creates since 2026.12.16, but one from
#   before that can stay as it was.
# "Full speed" lifts both. The watchdog script does it, and does it again after each start.
$speedSrc = @'
# Get-ScheduledTask takes 1.5 seconds a call here, because it asks Windows for every task there is; the
# window stood still for that, two or three times, while it opened. Asking Task Scheduler itself for one
# task takes 0.02. $null if there's no such task. State is the same word Get-ScheduledTask uses.
$script:taskFolder = $null
function Get-TaskQuick([string]$Name) {
    foreach ($try in 1, 2) {
        try {
            if (-not $script:taskFolder) { $s = New-Object -ComObject Schedule.Service; $s.Connect(); $script:taskFolder = $s.GetFolder('\') }
            $t = $script:taskFolder.GetTask($Name); $d = $t.Definition; $a = $(if ($d.Actions.Count) { $d.Actions.Item(1) })
            return [pscustomobject]@{ Name = $Name; State = @('Unknown', 'Disabled', 'Queued', 'Ready', 'Running')[[int]$t.State]; Priority = [int]$d.Settings.Priority; Execute = "$($a.Path)"; Arguments = "$($a.Arguments)" }
        } catch {
            $script:taskFolder = $null
            if ($_.Exception.GetBaseException().HResult -eq -2147024894) { return $null }   # no such task
        }   # otherwise Task Scheduler has restarted since: once more
    }
    $null
}
if (-not ('OCTool.Speed' -as [type])) { Add-Type -TypeDefinition @"
using System; using System.Collections.Concurrent; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text.RegularExpressions; using System.Threading;
namespace OCTool {
  public static class Speed {
    [StructLayout(LayoutKind.Sequential)] struct Throttle { public uint Version, Control, State; }
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint a, bool b, int p);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool GetProcessInformation(IntPtr h, int c, ref Throttle v, int l);
    [DllImport("kernel32.dll")] static extern bool GetSystemCpuSetInformation(IntPtr b, int l, out int r, IntPtr p, int f);
    // Told never to slow it down?
    public static bool NeverSlowed(int id) {
      IntPtr h = OpenProcess(0x1000, false, id); if (h == IntPtr.Zero) return false;
      try { var t = new Throttle { Version = 1 }; return GetProcessInformation(h, 4, ref t, 12) && (t.Control & 1) == 1 && (t.State & 1) == 0; } finally { CloseHandle(h); }
    }
    // How many slow cores the processor has (as Windows counts them); 0 if they are all alike.
    public static int SlowCores() {
      try {
        int len; GetSystemCpuSetInformation(IntPtr.Zero, 0, out len, IntPtr.Zero, 0); if (len <= 0) return 0;
        IntPtr b = Marshal.AllocHGlobal(len);
        try {
          if (!GetSystemCpuSetInformation(b, len, out len, IntPtr.Zero, 0)) return 0;
          int max = 0, n = 0;
          for (int o = 0; o < len; o += Marshal.ReadInt32(b, o)) max = Math.Max(max, Marshal.ReadByte(b, o + 18));
          for (int o = 0; o < len; o += Marshal.ReadInt32(b, o)) if (Marshal.ReadByte(b, o + 18) < max) n++;
          return n;
        } finally { Marshal.FreeHGlobal(b); }
      } catch (EntryPointNotFoundException) { return 0; }
    }
    [DllImport("ntdll.dll")] static extern int NtSetInformationProcess(IntPtr h, int c, ref uint v, int l);
    [DllImport("kernel32.dll")] static extern uint GetPriorityClass(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool SetPriorityClass(IntPtr h, uint c);
    [DllImport("kernel32.dll")] static extern bool SetProcessInformation(IntPtr h, int c, ref uint v, int l);
    [DllImport("kernel32.dll")] static extern bool SetProcessInformation(IntPtr h, int c, ref Throttle v, int l);
    // Full speed for one program: normal CPU, disk and memory priority, any core. Unless it's forced, one
    // that chose another priority or efficiency mode for itself keeps that. True if something changed.
    public static bool SetFull(int id, bool force) {
      IntPtr h = OpenProcess(0x1200, false, id); if (h == IntPtr.Zero) return false;
      try {
        uint c = GetPriorityClass(h), io = 2, mem = 5; var t = new Throttle { Version = 1 }; GetProcessInformation(h, 4, ref t, 12);
        bool never = (t.Control & 1) == 1 && (t.State & 1) == 0, eco = (t.Control & 1) == 1 && !never;
        if ((c == 0x20 && never) || (!force && (eco || (c != 0x20 && c != 0x4000)))) return false;
        bool ok = SetPriorityClass(h, 0x20); NtSetInformationProcess(h, 33, ref io, 4); SetProcessInformation(h, 0, ref mem, 4);
        t = new Throttle { Version = 1, Control = 1 }; SetProcessInformation(h, 4, ref t, 12);
        return ok;
      } finally { CloseHandle(h); }
    }
  }
  // Windows gives full speed to one program, not to those it starts, so new ones have to be found: while
  // this tool runs a job, the ones the job starts; and, if it's switched on, the gateway and its programs.
  public static class Keeper {
    class Row { public long Id, Parent, Started; public string Name; }
    class Seen { public long Started; public bool Done; public int Gateway; }
    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int c, IntPtr b, int l, out int r);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int c, IntPtr b, int l, out int r);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint a, bool b, int p);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint s);
    // Windows shows the reason to whoever shuts the PC down while a job runs. Null: no reason any more.
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool ShutdownBlockReasonCreate(IntPtr h, string why);
    [DllImport("user32.dll")] static extern bool ShutdownBlockReasonDestroy(IntPtr h);
    public static bool HoldShutdown(IntPtr window, string why) { return why == null ? ShutdownBlockReasonDestroy(window) : ShutdownBlockReasonCreate(window, why); }
    public static volatile bool Awake;     // the PC is kept from falling asleep: a job runs
    public static int Port;                // the gateway's; 0: never look for one
    public static volatile bool Gateway;   // keep the gateway at full speed
    public static readonly ConcurrentQueue<string> Said = new ConcurrentQueue<string>();
    static readonly List<IAsyncResult> jobs = new List<IAsyncResult>();
    static readonly AutoResetEvent wake = new AutoResetEvent(false);
    static Dictionary<long, Seen> seen = new Dictionary<long, Seen>();
    static readonly int me = System.Diagnostics.Process.GetCurrentProcess().Id;
    static Thread thread;
    // Not everything this tool starts: a browser or an Explorer window it opens is the user's.
    static readonly Regex ours = new Regex("^(node|cmd|powershell|pwsh|npm|git|tar|msiexec)\\.exe", RegexOptions.IgnoreCase);
    public static void Watch(IAsyncResult job) { lock (jobs) jobs.Add(job); Start(); }
    public static void Start() {
      lock (jobs) if (thread == null) { thread = new Thread(Loop); thread.IsBackground = true; thread.Start(); }
      wake.Set();
    }
    static void Loop() {
      bool failed = false;
      while (true) {
        bool busy; lock (jobs) { jobs.RemoveAll(j => j.IsCompleted); busy = jobs.Count > 0; }
        // Asked for by this thread, so it also ends with this program. The screen may still go dark.
        if (busy != Awake && SetThreadExecutionState(busy ? 0x80000001 : 0x80000000) != 0) Awake = busy;
        try { if (busy || (Gateway && Port > 0)) Pass(busy); }
        catch (Exception x) { if (!failed) Said.Enqueue("stopped looking: " + x.Message); failed = true; }
        wake.WaitOne(busy ? 700 : Gateway ? 5000 : Timeout.Infinite);
      }
    }
    static void Pass(bool busy) {
      var all = Rows(); var now = new Dictionary<long, Seen>();
      foreach (var p in all) { Seen s; now[p.Id] = seen.TryGetValue(p.Id, out s) && s.Started == p.Started ? s : new Seen { Started = p.Started }; }
      seen = now;
      foreach (var p in all) {
        if (busy && p.Id == me) Tree(all, p, true);
        if (Gateway && Port > 0 && IsGateway(p)) {
          if (!seen[p.Id].Done && Speed.SetFull((int)p.Id, true)) Said.Enqueue("the gateway (PID " + p.Id + ") runs at full speed, " + Math.Max(0, (DateTime.UtcNow - DateTime.FromFileTimeUtc(p.Started)).TotalSeconds).ToString("F0") + " s after it started");
          seen[p.Id].Done = true; Tree(all, p, false);
        }
      }
    }
    static void Tree(List<Row> all, Row root, bool own) {
      var t = new List<Row>(); t.Add(root);
      for (int i = 0; i < t.Count; i++) foreach (var p in all) if (p.Parent == t[i].Id && p.Started >= t[i].Started && !t.Contains(p)) t.Add(p);
      for (int i = 1; i < t.Count; i++) {
        var s = seen[t[i].Id]; if (s.Done || (own && (!ours.IsMatch(t[i].Name) || IsGateway(t[i])))) continue;
        s.Done = true; Speed.SetFull((int)t[i].Id, false);
      }
    }
    static bool IsGateway(Row p) {
      if (Port == 0 || !p.Name.Equals("node.exe", StringComparison.OrdinalIgnoreCase)) return false;
      var s = seen[p.Id];
      if (s.Gateway == 0) s.Gateway = Regex.IsMatch(CommandLine((int)p.Id), "index\\.js\"?\\s+gateway\\b.*--port[= ]" + Port + "\\b") ? 1 : 2;
      return s.Gateway == 1;
    }
    static string CommandLine(int id) {
      IntPtr h = OpenProcess(0x1000, false, id); if (h == IntPtr.Zero) return "";
      try {
        int len; NtQueryInformationProcess(h, 60, IntPtr.Zero, 0, out len); if (len <= 0) return "";
        IntPtr b = Marshal.AllocHGlobal(len);
        try { return NtQueryInformationProcess(h, 60, b, len, out len) == 0 ? Marshal.PtrToStringUni(Marshal.ReadIntPtr(b, 8), (ushort)Marshal.ReadInt16(b, 0) / 2) : ""; } finally { Marshal.FreeHGlobal(b); }
      } finally { CloseHandle(h); }
    }
    static List<Row> Rows() {
      var list = new List<Row>(); if (IntPtr.Size != 8) return list;
      int len = 1 << 20, need;
      for (int i = 0; i < 8; i++) {
        IntPtr b = Marshal.AllocHGlobal(len);
        try {
          int st = NtQuerySystemInformation(5, b, len, out need);
          if (st == unchecked((int)0xC0000004)) { len = Math.Max(len * 2, need + 65536); continue; }
          if (st != 0) return list;
          for (long p = b.ToInt64(); ; ) {
            IntPtr e = new IntPtr(p), s = Marshal.ReadIntPtr(e, 64);
            list.Add(new Row { Started = Marshal.ReadInt64(e, 32), Name = s == IntPtr.Zero ? "" : Marshal.PtrToStringUni(s, (ushort)Marshal.ReadInt16(e, 56) / 2), Id = Marshal.ReadInt64(e, 80), Parent = Marshal.ReadInt64(e, 88) });
            int next = Marshal.ReadInt32(e, 0); if (next == 0) return list; p += next;
          }
        } finally { Marshal.FreeHGlobal(b); }
      }
      return list;
    }
  }
}
"@ }
# What -SpeedTest of the watchdog script measured, if that was on this Windows and this processor.
function Get-SpeedTest {
    try {
        $t = Get-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-speedtest.json" -Raw -ErrorAction Stop | ConvertFrom-Json
        if ("$($t.build)" -eq "$([Environment]::OSVersion.Version)" -and [int]$t.slow -eq [OCTool.Speed]::SlowCores()) { $t }
    } catch {}
}
function Format-SpeedTest($T) {
    $x = [double]$T.full.work / [math]::Max(1, [double]$T.asIs.work)
    $gain = $(if ($x -ge 1.15) { 'full speed got {0:N1} times as much done' -f $x } else { 'full speed got about as much done' })
    $(if ([double]$T.asIs.fast -lt 50) { "Windows keeps background programs on the slow cores of this PC: $($T.asIs.fast)% of the test's work ran on a fast core. At full speed it was $($T.full.fast)%, and $gain." }
      else { "Windows lets background programs use the fast cores of this PC: $($T.asIs.fast)% of the test's work ran on one. In the test, $gain." })
}
function Get-GatewaySpeedState([string]$TaskName) {
    $r = [pscustomobject]@{ Task = $null; Process = ''; Full = $false; Kept = $false; SlowCores = [OCTool.Speed]::SlowCores(); Low = $false; Known = $false; Short = ''; Text = "Couldn't read the gateway's speed settings." }
    $gt = Get-TaskQuick $TaskName; if ($gt) { $r.Task = $gt.Priority }
    try { $r.Kept = [bool](Get-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-watchdog.json" -Raw -ErrorAction Stop | ConvertFrom-Json).fullSpeed } catch {}
    $new = $false
    try {
        $fs = [IO.File]::Open("$env:USERPROFILE\.openclaw\tmp\openclaw\gateway.state.lock", 'Open', 'Read', 'ReadWrite, Delete')
        try { $raw = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        $l = $raw.Substring(0, $raw.LastIndexOf('}') + 1) | ConvertFrom-Json
        if ("$($l.role)" -eq 'gateway') {
            $p = Get-Process -Id ([int]$l.pid) -ErrorAction Stop
            if ($p.ProcessName -eq 'node') { $r.Process = "$($p.PriorityClass)"; $r.Full = [OCTool.Speed]::NeverSlowed($p.Id); $new = ((Get-Date) - $p.StartTime).TotalMinutes -lt 10 }
        }
    } catch {}
    $test = Get-SpeedTest
    $on = $(if (-not $r.SlowCores) { '' } elseif (-not $test) { 'possibly only on' } elseif ([double]$test.asIs.fast -lt 5) { 'only on' } elseif ([double]$test.asIs.fast -lt 50) { 'mostly on' } else { '' })
    $taskLow = $null -ne $r.Task -and $r.Task -ge 7; $procLow = $r.Process -in 'BelowNormal', 'Idle'
    $slow = $on -and $r.Process -and -not $r.Full
    $r.Known = $null -ne $r.Task -or [bool]$r.Process
    $why = @($(if ($procLow -or (-not $r.Process -and $taskLow)) { 'at below-normal priority' }), $(if ($slow -or ($on -and -not $r.Process -and -not $r.Kept)) { "$on this processor's $($r.SlowCores) slow cores" }) | Where-Object { $_ })
    if (-not $r.Known) { return $r }
    if ($r.Kept -and $r.Process -and ($procLow -or $slow) -and $new) { $r.Short = 'Just started: gets full speed within 5 minutes'; $r.Text = "The gateway has just started. The watchdog gives it full speed at its next run, within 5 minutes." }
    elseif ($why -and ($r.Process -or -not $r.Kept)) {
        $r.Low = $true; $r.Short = "Held back by Windows: runs $($why -join ', ')"
        $r.Text = "Windows treats the gateway as a background program: it runs $($why -join ', ')." + $(if ($r.Kept) { " The watchdog should have changed that; its log says why it didn't." } else { ' That can freeze it even when most of the PC is idle.' })
    }
    elseif ($taskLow -and -not $r.Kept) { $r.Low = $true; $r.Short = 'Fine now, but its task starts it at below-normal priority'; $r.Text = "The gateway runs at full speed now, but its next start will be at below-normal priority." }
    elseif ($r.Kept) { $r.Short = 'Full speed'; $r.Text = 'The gateway runs at full speed: normal priority, on any core. The watchdog keeps it that way.' }
    else { $r.Short = 'Normal'; $r.Text = "The gateway runs at normal priority, like the programs you use." }
    $r
}
'@
. ([scriptblock]::Create($speedSrc))
# Started with Windows, this tool is a background program too, and an overnight upgrade ran on the slow
# cores as well. So it takes full speed for itself, and gives it to what its jobs start.
try { [OCTool.Keeper]::Port = 18789; [void][OCTool.Speed]::SetFull($PID, $true) } catch { Log "FULL SPEED ERROR: $($_.Exception.Message)" }
# While this tool runs, a new gateway doesn't have to wait up to 5 minutes for the watchdog.
function Update-SpeedKeeper {
    $on = $false; try { $on = [bool](Get-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-watchdog.json" -Raw -ErrorAction Stop | ConvertFrom-Json).fullSpeed } catch {}
    if ($on -and -not [OCTool.Keeper]::Gateway) { [OCTool.Keeper]::Gateway = $true; [OCTool.Keeper]::Start() } elseif (-not $on) { [OCTool.Keeper]::Gateway = $false }
    $m = ''; while ([OCTool.Keeper]::Said.TryDequeue([ref]$m)) { Log "Full speed: $m" }
}

# Runs the watchdog script in one of its "just do this" ways and returns the JSON it prints.
$watchdogCallSrc = @'
function Invoke-WatchdogScript([string]$Arguments, [string]$Needs, [string]$Beside) {
    $wd = @(@((Join-Path $env:USERPROFILE '.openclaw\gateway-watchdog.ps1'), (Join-Path $Beside 'gateway-watchdog.ps1')) |
        Where-Object { (Test-Path -LiteralPath $_ -PathType Leaf) -and (Select-String -LiteralPath $_ -Pattern $Needs -SimpleMatch -Quiet) })[0]
    if (-not $wd) { throw "the watchdog script is missing or older than v1.19.0. Install or update the watchdog first (this tool's installer does both)." }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$wd`" $Arguments"
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi); $o = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch {}; throw 'it took longer than 2 minutes' }
    $t = "$($o.GetAwaiter().GetResult())".Trim(); $i = $t.IndexOf('{')
    if ($i -lt 0) { throw $(if ($t) { $t -replace '^ERROR: ', '' } else { 'the watchdog script gave no answer' }) }
    $t.Substring($i) | ConvertFrom-Json
}
'@
. ([scriptblock]::Create($watchdogCallSrc))

# Has the watchdog script change it: it also keeps it that way. Takes a few seconds. Returns what was
# done, as text; throws if nothing could be.
function Set-GatewaySpeed([ValidateSet('Full', 'Background')][string]$Speed) {
    if ($Speed -eq 'Background') { [OCTool.Keeper]::Gateway = $false }
    $r = Invoke-WatchdogScript "-SetSpeed $Speed -GatewayTaskName `"$TaskName`"" '$SetSpeed' $PSScriptRoot
    Update-SpeedKeeper
    Log "Gateway speed $Speed`: did: $($r.did -join '; '); failed: $($r.failed -join '; ')"
    $did = @($r.did | Where-Object { $_ } | ForEach-Object { "- $_" }); $bad = @($r.failed | Where-Object { $_ } | ForEach-Object { "- $_" })
    if ($bad -and -not $did) { throw (@($r.failed) -join '; ') }
    $(if ($did) { "Done, without a restart:`n$($did -join "`n")" } else { 'It was already set that way.' }) +
        $(if ($bad) { "`n`nNot done:`n$($bad -join "`n")" }) +
        $(if ($Speed -eq 'Full') { "`n`nThe watchdog keeps it that way from now on, after restarts too." })
}
# Asks, changes it, says what happened. True if something may have changed.
function Request-GatewaySpeed([string]$Speed, $Owner) {
    $n = [OCTool.Speed]::SlowCores()
    $q = $(if ($Speed -eq 'Full') { "Let the gateway run at full speed?`n`nWindows treats it as a background program: it starts at below-normal priority$(if ($n) { ", and can be kept on this processor's $n slow cores, which it shares with every Windows service" }). When $(if ($n) { 'those are' } else { 'the PC is' }) busy, the gateway hardly gets a turn and freezes$(if ($n) { ', even if the fast cores are idle' }).`n`nFull speed means normal priority, on any core. This changes the '$TaskName' task and the gateway that's running now, and the watchdog keeps it that way. Nothing is restarted. The gateway may use a bit more power, and you can switch it back in Uptime history > What Froze It." }
           else { "Go back to the way Windows does it?`n`nThe gateway is then a background program again: below-normal priority$(if ($n) { ", and Windows can keep it on this processor's $n slow cores" }). Nothing is restarted." })
    if ([System.Windows.Forms.MessageBox]::Show($Owner, $q, "Gateway speed", "OKCancel", "Question") -ne 'OK') { return $false }
    $Owner.Cursor = 'WaitCursor'
    try { $m = Set-GatewaySpeed $Speed; $icon = $(if ($m -match 'Not done:') { 'Warning' } else { 'Information' }) }
    catch { Log "GATEWAY SPEED ERROR: $($_.Exception.Message)"; $m = "Couldn't change it: $($_.Exception.Message)"; $icon = 'Warning' }
    finally { $Owner.Cursor = 'Default' }
    [void][System.Windows.Forms.MessageBox]::Show($Owner, $m, "Gateway speed", "OK", $icon)
    $true
}

# The footer figure is computed in a Runspace (reading months of logs takes a moment) and
# filled in when ready -- never on the UI thread at startup.
$script:uptimeRun = $null
$uptimeTimer = New-Object System.Windows.Forms.Timer
$uptimeTimer.Interval = 300
$uptimeTimer.Add_Tick({
  try {
    if (-not $script:uptimeRun -or -not $script:uptimeRun.Async.IsCompleted) { return }
    $uptimeTimer.Stop()
    $run = $script:uptimeRun; $script:uptimeRun = $null
    try { $run.PS.EndInvoke($run.Async) | Out-Null } catch {}
    $u = @($run.Output) | Where-Object { $_ -isnot [string] } | Select-Object -Last 1
    $run.PS.Dispose()
    if ($u) {
        $linkUptime.Text = "Uptime 7d: {0:N1}%" -f $u.Percent
        $linkUptime.LinkColor = $(if ($u.Percent -ge 99) { [System.Drawing.Color]::Green } elseif ($u.Percent -ge 95) { [System.Drawing.Color]::FromArgb(255, 200, 100, 0) } else { [System.Drawing.Color]::DarkRed })
        $toolTip.SetToolTip($linkUptime, ("Gateway uptime over the last 7 days: {0:N2}%, {1} outage(s), {2} down. Click for the full history." -f $u.Percent, $u.Count, (Format-Minutes $u.DownMinutes)))
    }
  } catch { Log "UPTIME LINK ERROR: $($_.Exception.Message)"; $script:uptimeRun = $null }
})
function Update-UptimeLink {
    if ($script:uptimeRun) { return }
    $script:uptimeRun = Start-BackgroundScript -ScriptText ($uptimeSrc + "`r`nGet-UptimePercent (Get-OutageHistory) 7`r`n") -ArgumentList @()
    $uptimeTimer.Start()
}

function Set-OutageIgnored([datetime]$Start, [bool]$On) {
    $all = @(Get-IgnoredOutages | Where-Object { [math]::Abs(($_ - $Start).TotalSeconds) -gt 90 }); if ($On) { $all += $Start }
    ConvertTo-Json @{ ignored = @($all | Sort-Object | Select-Object -Last 200 | ForEach-Object { $_.ToString('s') }) } | Set-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-uptime.json" -Encoding ASCII
    Log "Outage of $($Start.ToString('yyyy-MM-dd HH:mm')): $(if ($On) { "doesn't count any more" } else { 'counts again' })"
}
# Shown again, in the same place, after an outage was taken out of the count or put back.
function Show-UptimeHistory { $again = @{ Bounds = $null; Start = $null }; do { $again.Next = $false; Show-UptimeWindow $again } while ($again.Next) }
function Show-UptimeWindow($again) {
    $hist = Get-OutageHistory
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "OpenClaw Gateway Uptime"
    $dlg.Size = New-Object System.Drawing.Size(860, 740)
    $dlg.MinimumSize = New-Object System.Drawing.Size(800, 580)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    Set-EscCloses $dlg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $parts = foreach ($w in @(@('24 hours', 1), @('7 days', 7), @('30 days', 30))) {
        $u = Get-UptimePercent $hist $w[1]
        if ($u) { "{0}: {1:N2}%  ({2} outage{3}, {4})" -f $w[0], $u.Percent, $u.Count, $(if ($u.Count -ne 1) { 's' } else { '' }), (Format-Minutes $u.DownMinutes) }
    }
    $lblSum = New-Object System.Windows.Forms.Label
    $lblSum.Location = New-Object System.Drawing.Point(15, 12)
    $lblSum.Size = New-Object System.Drawing.Size(815, 20)
    $lblSum.Anchor = "Top, Left, Right"
    $lblSum.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
    $lblSum.AutoEllipsis = $true
    $lblSum.Text = $(if ($parts) { $parts -join ("   " + [char]0x00B7 + "   ") } else { "No watchdog log yet." })
    $dlg.Controls.Add($lblSum)

    # Last 7 days as a strip: green = up, red = down, gray = not observed (before logging began).
    $strip = New-Object System.Windows.Forms.Panel
    $strip.Location = New-Object System.Drawing.Point(15, 38)
    $strip.Size = New-Object System.Drawing.Size(815, 46)
    $strip.Anchor = "Top, Left, Right"
    $dlg.Controls.Add($strip)
    $strip.Add_Paint({
        param($sender, $e)
        try {
            $g = $e.Graphics
            $w = $sender.Width; $barH = 22
            $now = Get-Date; $from = $now.AddDays(-7); $span = 7 * 1440.0
            $xOf = { param($t) [int](($t - $from).TotalMinutes / $span * ($w - 1)) }
            $g.FillRectangle([System.Drawing.Brushes]::MediumSeaGreen, 0, 0, $w, $barH)
            if ($hist.Since -and $hist.Since -gt $from) { $g.FillRectangle([System.Drawing.Brushes]::Gainsboro, 0, 0, (& $xOf $hist.Since), $barH) }
            foreach ($o in $hist.Outages) {
                $end = $(if ($o.End) { $o.End } else { $now })
                if ($end -le $from) { continue }
                $x1 = & $xOf $(if ($o.Start -lt $from) { $from } else { $o.Start })
                $x2 = & $xOf $end
                $g.FillRectangle([System.Drawing.Brushes]::Firebrick, $x1, 0, [math]::Max(2, $x2 - $x1), $barH)
            }
            $font = New-Object System.Drawing.Font("Segoe UI", 7.5)
            for ($d = 0; $d -le 7; $d++) {
                $t = $now.Date.AddDays(-$d)
                if ($t -lt $from) { continue }
                $x = & $xOf $t
                $g.DrawLine([System.Drawing.Pens]::White, $x, 0, $x, $barH)
                $g.DrawString($t.ToString('ddd d'), $font, [System.Drawing.Brushes]::DimGray, $x + 2, $barH + 4)
            }
            $font.Dispose()
        } catch {}
    }.GetNewClosure())
    $strip.Add_Resize({ $strip.Invalidate() }.GetNewClosure())

    # Charts: downtime per day (14 days) and main-thread stalls by hour (7 days, from the
    # watchdog's stall-history.csv -- OpenClaw itself keeps only today's log).
    $nowC = Get-Date
    $dayDown = @(); $dayPct = @(); $dayKnown = @()
    for ($d = 13; $d -ge 0; $d--) {
        $a = $nowC.Date.AddDays(-$d); $b = $a.AddDays(1); if ($b -gt $nowC) { $b = $nowC }
        $known = -not ($hist.Since -and $hist.Since -ge $b)
        $start = $(if ($hist.Since -and $hist.Since -gt $a) { $hist.Since } else { $a })
        $down = 0.0
        foreach ($o in $hist.Outages) {
            $end = $(if ($o.End) { $o.End } else { $nowC })
            if ($end -le $start -or $o.Start -ge $b) { continue }
            $s1 = $(if ($o.Start -lt $start) { $start } else { $o.Start }); $e1 = $(if ($end -gt $b) { $b } else { $end })
            $full = ($end - $o.Start).TotalMinutes; $part = ($e1 - $s1).TotalMinutes
            if ($full -gt 0) { $part *= $o.Minutes / $full }
            $down += $part
        }
        $span = ($b - $start).TotalMinutes
        $dayDown += $down; $dayKnown += $known
        $dayPct += $(if ($known -and $span -gt 0) { [math]::Max(0.0, 100 * (1 - $down / $span)) } else { $null })
    }
    $heat = @{}; $heatSeen = @{}
    try {
        $cutH = $nowC.Date.AddDays(-6)
        foreach ($line in [System.IO.File]::ReadAllLines("$env:USERPROFILE\.openclaw\logs\stall-history.csv")) {
            if ($line -notmatch '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}),(\d+)') { continue }
            $t = [datetime]::ParseExact($Matches[1], 'yyyy-MM-ddTHH:mm', [Globalization.CultureInfo]::InvariantCulture).AddMinutes(-1)
            if ($t -lt $cutH) { continue }
            $k = "{0}|{1}" -f [int]($t.Date - $cutH).TotalDays, $t.Hour
            $heat[$k] = [double]$heat[$k] + [double]$Matches[2]; $heatSeen[$k] = $true
        }
    } catch {}

    $charts = New-Object System.Windows.Forms.Panel
    $charts.Location = New-Object System.Drawing.Point(15, 92)
    $charts.Size = New-Object System.Drawing.Size(815, 172)
    $charts.Anchor = "Top, Left, Right"
    $charts.BackColor = [System.Drawing.Color]::White
    $dlg.Controls.Add($charts)
    $toolTipC = New-Object System.Windows.Forms.ToolTip
    $charts.Add_Paint({
        param($sender, $e)
        try {
            $g = $e.Graphics
            $g.SmoothingMode = 'None'
            $fT = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
            $fS = New-Object System.Drawing.Font("Segoe UI", 7)
            $W = $sender.Width; $half = [int]($W * 0.42)

            # Left: downtime per day.
            $g.DrawString("Downtime per day (last 14 days)", $fT, [System.Drawing.Brushes]::Black, 6, 4)
            $top = 40; $bottom = 140; $h = $bottom - $top
            $max = [math]::Max(60.0, ($dayDown | Measure-Object -Maximum).Maximum)
            $bw = [int](($half - 20) / 14)
            for ($i = 0; $i -lt 14; $i++) {
                $x = 8 + $i * $bw
                $day = $nowC.Date.AddDays($i - 13)
                if (-not $dayKnown[$i]) {
                    $g.FillRectangle([System.Drawing.Brushes]::Gainsboro, $x + 2, $bottom - 3, $bw - 4, 3)
                } else {
                    $bh = [int]([math]::Min(1.0, $dayDown[$i] / $max) * $h)
                    $brush = $(if ($dayDown[$i] -lt 1) { [System.Drawing.Brushes]::MediumSeaGreen } elseif ($dayPct[$i] -ge 99) { [System.Drawing.Brushes]::Goldenrod } else { [System.Drawing.Brushes]::Firebrick })
                    if ($bh -lt 3) { $bh = 3 }
                    $g.FillRectangle($brush, $x + 2, $bottom - $bh, $bw - 4, $bh)
                    if ($dayDown[$i] -ge 1) { $g.DrawString(((Format-Minutes $dayDown[$i]) -replace ' min', 'm'), $fS, [System.Drawing.Brushes]::DimGray, $x, $bottom - $bh - 13) }
                }
                $g.DrawString($day.ToString('dd'), $fS, [System.Drawing.Brushes]::DimGray, $x + 3, $bottom + 3)
                if ($day.DayOfWeek -eq 'Monday') { $g.DrawString('Mon', $fS, [System.Drawing.Brushes]::Gray, $x + 1, $bottom + 15) }
            }
            $g.DrawLine([System.Drawing.Pens]::Silver, 6, $bottom, 8 + 14 * $bw, $bottom)

            # Right: stalls by hour.
            $x0 = $half + 40
            $g.DrawString("Main thread frozen, by hour (last 7 days)", $fT, [System.Drawing.Brushes]::Black, $half + 6, 4)
            $cw = [math]::Max(8, [int](($W - $x0 - 10) / 24)); $ch = 15; $y0 = 26
            for ($r = 0; $r -lt 7; $r++) {
                $day = $nowC.Date.AddDays($r - 6)
                $g.DrawString($day.ToString('ddd d'), $fS, [System.Drawing.Brushes]::DimGray, $half + 6, $y0 + $r * $ch + 1)
                for ($c = 0; $c -lt 24; $c++) {
                    $k = "$r|$c"
                    $rect = New-Object System.Drawing.Rectangle(($x0 + $c * $cw), ($y0 + $r * $ch), ($cw - 1), ($ch - 1))
                    if (-not $heatSeen[$k]) { $g.FillRectangle([System.Drawing.Brushes]::WhiteSmoke, $rect); continue }
                    # 0 s = pale green; 10 min frozen in the hour (or more) = deep red.
                    $v = [math]::Min(1.0, [double]$heat[$k] / 600)
                    $col = $(if ($v -lt 0.5) { [System.Drawing.Color]::FromArgb(255, [int](200 + 110 * $v), [int](230 - 40 * $v), [int](190 - 220 * $v)) }
                             else { [System.Drawing.Color]::FromArgb(255, [int](255 - 80 * ($v - 0.5)), [int](210 - 340 * ($v - 0.5)), [int](80 - 120 * ($v - 0.5))) })
                    $br = New-Object System.Drawing.SolidBrush($col); $g.FillRectangle($br, $rect); $br.Dispose()
                }
            }
            for ($c = 0; $c -lt 24; $c += 3) { $g.DrawString(("{0:00}" -f $c), $fS, [System.Drawing.Brushes]::DimGray, $x0 + $c * $cw, $y0 + 7 * $ch + 2) }
            $g.DrawString("pale = calm, red = frozen 10+ min that hour, gray = no data (hover for details)", $fS, [System.Drawing.Brushes]::Gray, $half + 6, $y0 + 7 * $ch + 18)
            $fT.Dispose(); $fS.Dispose()
        } catch { if (-not $sender.Tag) { $sender.Tag = 'logged'; Log "UPTIME CHART ERROR: $($_.Exception.Message)" } }
    }.GetNewClosure())
    $charts.Add_Resize({ $charts.Invalidate() }.GetNewClosure())
    $charts.Add_MouseMove({
        param($sender, $e)
        try {
            $W = $sender.Width; $half = [int]($W * 0.42); $x0 = $half + 40
            $cw = [math]::Max(8, [int](($W - $x0 - 10) / 24)); $ch = 15; $y0 = 26
            $tip = ''
            if ($e.X -ge $x0 -and $e.Y -ge $y0 -and $e.Y -lt $y0 + 7 * $ch) {
                $c = [int][math]::Floor(($e.X - $x0) / $cw); $r = [int][math]::Floor(($e.Y - $y0) / $ch)
                if ($c -ge 0 -and $c -lt 24) {
                    $k = "$r|$c"; $day = $nowC.Date.AddDays($r - 6)
                    $tip = $(if ($heatSeen[$k]) { "{0} {1:00}:00-{1:00}:59 -- frozen {2:N0} s" -f $day.ToString('ddd MMM d'), $c, [double]$heat[$k] } else { "{0} {1:00}:00 -- no data" -f $day.ToString('ddd MMM d'), $c })
                }
            } elseif ($e.X -lt $half -and $e.Y -ge 30 -and $e.Y -le 160) {
                $bw = [int](($half - 20) / 14); $i = [int][math]::Floor(($e.X - 8) / $bw)
                if ($i -ge 0 -and $i -lt 14) {
                    $day = $nowC.Date.AddDays($i - 13)
                    $tip = $(if ($dayKnown[$i]) { "{0}: down {1}, uptime {2:N2}%" -f $day.ToString('ddd MMM d'), (Format-Minutes $dayDown[$i]), $dayPct[$i] } else { "{0}: before the watchdog log began" -f $day.ToString('ddd MMM d') })
                }
            }
            if ($toolTipC.GetToolTip($sender) -ne $tip) { $toolTipC.SetToolTip($sender, $tip) }
        } catch {}
    }.GetNewClosure())

    # Start-up times, from the watchdog's startup-history.csv (time from process start to "ready").
    $lblStart = New-Object System.Windows.Forms.Label
    $lblStart.Location = New-Object System.Drawing.Point(15, 270)
    $lblStart.Size = New-Object System.Drawing.Size(675, 20)
    $lblStart.Anchor = "Top, Left, Right"; $lblStart.AutoEllipsis = $true
    $lblStart.Text = "Start-ups: none recorded yet (the watchdog records each one from OpenClaw's log)."
    try {
        $sf = "$env:USERPROFILE\.openclaw\logs\startup-history.csv"
        if (Test-Path $sf) {
            $su = @([System.IO.File]::ReadAllLines($sf) | Select-Object -Skip 1 | Where-Object { $_ -match '^\d{4}-' } | ForEach-Object {
                $c = $_ -split ','
                [pscustomobject]@{ Ready = [datetime]::ParseExact($c[0], 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture); Sec = [int]$c[1]; Plugins = "$($c[2])" -replace '\+', ', '; PluginSec = "$($c[3])" }
            } | Sort-Object Ready)
            if ($su) {
                $fmt = { param($s) "{0}m {1:00}s" -f [math]::Floor($s / 60), ($s % 60) }
                $lastS = $su[-1]
                $recent = @($su | Select-Object -Last 10 | ForEach-Object { $_.Sec } | Sort-Object)
                $median = $recent[[math]::Floor(($recent.Count - 1) / 2)]
                $txt = "Start-ups: last ready in $(& $fmt $lastS.Sec) ($($lastS.Ready.ToString('MMM d HH:mm'))"
                if ($lastS.Plugins) { $txt += "; slowest: $($lastS.Plugins), $($lastS.PluginSec) s" }
                $txt += ")"
                if ($recent.Count -gt 1) { $txt += "   $([char]0x00B7)   median of last $($recent.Count): $(& $fmt $median)" }
                $lblStart.Text = $txt
                if ($lastS.Sec -ge 600) { $lblStart.ForeColor = [System.Drawing.Color]::FromArgb(255, 170, 60, 0) }
                $tipLines = @($su | Select-Object -Last 12 | Sort-Object Ready -Descending | ForEach-Object {
                    "{0}  {1}{2}" -f $_.Ready.ToString('ddd MMM d HH:mm'), (& $fmt $_.Sec), $(if ($_.Plugins) { "   ($($_.Plugins), $($_.PluginSec) s)" } else { '' }) })
                $tipS = New-Object System.Windows.Forms.ToolTip
                $tipS.AutoPopDelay = 20000
                $tipS.SetToolTip($lblStart, ("Recent start-ups (process start to ready):`n" + ($tipLines -join "`n")))
            }
        }
    } catch { Log "UPTIME STARTUP ERROR: $($_.Exception.Message)" }
    $dlg.Controls.Add($lblStart)

    $list = New-Object System.Windows.Forms.ListView
    $list.Location = New-Object System.Drawing.Point(15, 294)
    $list.Size = New-Object System.Drawing.Size(815, 356)
    $list.Anchor = "Top, Bottom, Left, Right"
    $list.View = "Details"
    $list.FullRowSelect = $true
    $list.GridLines = $true
    [void]$list.Columns.Add("Started", 130)
    [void]$list.Columns.Add("Down", 70)
    [void]$list.Columns.Add("Cause", 330)
    [void]$list.Columns.Add("Notes", 260)
    foreach ($o in (@($hist.Outages) + @($hist.Ignored) | Sort-Object Start -Descending)) {
        $item = New-Object System.Windows.Forms.ListViewItem($o.Start.ToString('yyyy-MM-dd HH:mm'))
        [void]$item.SubItems.Add((Format-Minutes $o.Minutes))
        [void]$item.SubItems.Add($o.Cause)
        $notes = @()
        if ($o.Restarts) { $notes += "$($o.Restarts) restart attempt$(if ($o.Restarts -ne 1) { 's' })" }
        if ($o.Unobserved -ge 15) { $notes += "$(Format-Minutes $o.Unobserved) unobserved (PC off?)" }
        $counts = -not $hist.Ignored.Contains($o); if (-not $counts) { $notes = @('not counted') + $notes }
        if ($o.Snapshot) { $notes += "snapshot -- double-click" }
        [void]$item.SubItems.Add(($notes -join "; "))
        $item.Tag = [pscustomobject]@{ Snapshot = $o.Snapshot; Start = $o.Start; Over = [bool]$o.End; Counts = $counts }
        if (-not $counts) { $item.ForeColor = [System.Drawing.Color]::Gray }
        elseif (-not $o.End) { $item.ForeColor = [System.Drawing.Color]::DarkRed }
        elseif ($o.Cause -like 'early restart*') { $item.ForeColor = [System.Drawing.Color]::FromArgb(255, 30, 90, 160) }
        elseif ($o.Cause -like 'blocked*' -or $o.Cause -like 'auto-unblocked*' -or $o.Cause -like 'crash*' -or $o.Cause -like 'gateway stuck*' -or $o.Cause -like 'auto-fixed*') { $item.ForeColor = [System.Drawing.Color]::FromArgb(255, 170, 60, 0) }
        [void]$list.Items.Add($item)
        if ($again.Start -and $o.Start -eq $again.Start) { $item.Selected = $true; $item.Focused = $true }
    }
    $list.MultiSelect = $false; $list.HideSelection = $false
    $list.Add_DoubleClick({
        try {
            $sel = $list.SelectedItems
            if ($sel.Count -and $sel[0].Tag.Snapshot) { Start-Process explorer.exe "`"$($sel[0].Tag.Snapshot)`"" }
        } catch {}
    }.GetNewClosure())
    $dlg.Controls.Add($list)

    $btnCount = New-Object System.Windows.Forms.Button
    $btnCount.Location = New-Object System.Drawing.Point(700, 264)
    $btnCount.Size = New-Object System.Drawing.Size(130, 26)
    $btnCount.Anchor = "Top, Right"
    Set-FlatButtonStyle $btnCount
    $dlg.Controls.Add($btnCount)
    $tipCount = New-Object System.Windows.Forms.ToolTip
    $tipCount.SetToolTip($btnCount, "For an outage that says nothing about OpenClaw, like while the PC was overloaded.`nIt stays in the list, but not in the percentages, the charts, the weekly report or the upgrade results.")
    $label = {
        $t = $(if ($list.SelectedItems.Count) { $list.SelectedItems[0].Tag })
        $btnCount.Text = $(if ($t -and -not $t.Counts) { 'Count it again' } else { "Don't count it" }); $btnCount.Enabled = [bool]($t -and $t.Over)
    }.GetNewClosure()
    & $label
    $list.Add_SelectedIndexChanged($label)
    $btnCount.Add_Click({
        try {
            $t = $list.SelectedItems[0].Tag; Set-OutageIgnored $t.Start $t.Counts
            $again.Start = $t.Start; $again.Bounds = $dlg.Bounds; $again.Next = $true; $dlg.Close()
        } catch { Log "UPTIME COUNT ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    if ($again.Bounds) { $dlg.StartPosition = 'Manual'; $dlg.Bounds = $again.Bounds }

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Location = New-Object System.Drawing.Point(15, 653)
    $lblNote.Size = New-Object System.Drawing.Size(330, 47)
    $lblNote.Anchor = "Bottom, Left, Right"
    $lblNote.ForeColor = [System.Drawing.Color]::DimGray
    $lblNote.Text = "From the watchdog's 5-minute checks$(if ($hist.Since) { " since $($hist.Since.ToString('MMM d, yyyy'))" }) (+-5 min). Not counted: upgrades, and time the PC was asleep or off."
    $lblNote.AutoEllipsis = $true
    $dlg.Controls.Add($lblNote)

    $btnLog = New-Object System.Windows.Forms.Button
    $btnLog.Location = New-Object System.Drawing.Point(715, 658)
    $btnLog.Size = New-Object System.Drawing.Size(115, 28)
    $btnLog.Anchor = "Bottom, Right"
    $btnLog.Text = "Watchdog Logs"
    Set-FlatButtonStyle $btnLog
    $btnLog.Add_Click({ Start-Process explorer.exe "`"$env:USERPROFILE\.openclaw\logs`"" })
    $dlg.Controls.Add($btnLog)

    $btnDig = New-Object System.Windows.Forms.Button
    $btnDig.Location = New-Object System.Drawing.Point(594, 658)
    $btnDig.Size = New-Object System.Drawing.Size(115, 28)
    $btnDig.Anchor = "Bottom, Right"
    $btnDig.Text = "Daily Digests"
    Set-FlatButtonStyle $btnDig
    $btnDig.Add_Click({ try { Show-DigestViewer } catch { Log "DIGEST VIEWER ERROR: $($_.Exception.Message)" } })
    $dlg.Controls.Add($btnDig)

    $btnImpact = New-Object System.Windows.Forms.Button
    $btnImpact.Location = New-Object System.Drawing.Point(473, 658)
    $btnImpact.Size = New-Object System.Drawing.Size(115, 28)
    $btnImpact.Anchor = "Bottom, Right"
    $btnImpact.Text = "Upgrade Results"
    Set-FlatButtonStyle $btnImpact
    $btnImpact.Add_Click({ try { Show-UpgradeImpact } catch { Log "UPGRADE RESULTS ERROR: $($_.Exception.Message)" } })
    $dlg.Controls.Add($btnImpact)

    $btnFroze = New-Object System.Windows.Forms.Button
    $btnFroze.Location = New-Object System.Drawing.Point(352, 658)
    $btnFroze.Size = New-Object System.Drawing.Size(115, 28)
    $btnFroze.Anchor = "Bottom, Right"
    $btnFroze.Text = "What Froze It"
    Set-FlatButtonStyle $btnFroze
    $btnFroze.Add_Click({ try { Show-FreezeCauses } catch { Log "WHAT FROZE IT ERROR: $($_.Exception.Message)" } })
    $dlg.Controls.Add($btnFroze)

    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
    if ($again.Next) { Update-UptimeLink }
}

# Day-by-day view of the watchdog's daily digests of OpenClaw's own log (logs\daily\*.json):
# how long the main thread was frozen, start-ups, errors, and what the stall profiler caught.
function Format-DigestFrame([string]$fr) {
    # "[native] in writeConsoleLine@openclaw:dist/subsystem.mjs:3" -> "writeConsoleLine (subsystem.mjs)"
    # Bundle hashes ("executable-path-Dk-IGodt.mjs") are dropped; digests from before v1.11.0 kept some.
    $x = $fr -replace '^\[native\] in ', '' -replace '@:\d+$', '' -creplace '-(?=[A-Za-z0-9_-]{0,7}[A-Z0-9])[A-Za-z0-9_-]{8}\.mjs', '.mjs'
    if ($x -match '^(.*?)@(?:openclaw:)?(?:dist/)?([^:]+)') { $n = $Matches[1]; $f = [IO.Path]::GetFileName($Matches[2]); if ($f) { "$n ($f)" } else { $n } } else { $x }
}
function Show-DigestViewer {
    $dir = Join-Path $env:USERPROFILE '.openclaw\logs\daily'
    $days = @()
    foreach ($f in @(Get-ChildItem $dir -Filter 'openclaw-*.json' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        try { $days += Get-Content $f.FullName -Raw | ConvertFrom-Json } catch { Log "DIGEST READ ERROR: $($f.Name): $($_.Exception.Message)" }
    }
    $fm = { param($s) $s = [double]$s; if ($s -ge 60) { "{0}m {1:00}s" -f [math]::Floor($s / 60), [math]::Round($s % 60) } else { "{0:N0} s" -f $s } }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "OpenClaw Daily Digests"
    $dlg.Size = New-Object System.Drawing.Size(900, 680)
    $dlg.MinimumSize = New-Object System.Drawing.Size(700, 500)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    Set-EscCloses $dlg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblTop = New-Object System.Windows.Forms.Label
    $lblTop.Location = New-Object System.Drawing.Point(15, 10)
    $lblTop.Size = New-Object System.Drawing.Size(855, 34)
    $lblTop.Anchor = "Top, Left, Right"
    $lblTop.ForeColor = [System.Drawing.Color]::DimGray
    $lblTop.Text = $(if ($days) { "One row per day, from the watchdog's digest of OpenClaw's own log (OpenClaw deletes yesterday's log; digests are kept 180 days). Select a day for its details." }
                     else { "No digests yet. The watchdog writes one per day to $dir once it's v1.11.0 or later." })
    $dlg.Controls.Add($lblTop)

    $list = New-Object System.Windows.Forms.ListView
    $list.Location = New-Object System.Drawing.Point(15, 48)
    $list.Size = New-Object System.Drawing.Size(855, 220)
    $list.Anchor = "Top, Left, Right"
    $list.View = "Details"; $list.FullRowSelect = $true; $list.GridLines = $true; $list.HideSelection = $false; $list.MultiSelect = $false
    foreach ($c in @(@('Day', 105), @('Frozen', 75), @('Longest', 65), @('Start-ups', 140), @('Errors', 55), @('Warnings', 65), @('Top freeze cause', 330))) { [void]$list.Columns.Add($c[0], $c[1]) }
    foreach ($d in $days) {
        $dt = $null; try { $dt = [datetime]::ParseExact("$($d.date)", 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } catch {}
        $item = New-Object System.Windows.Forms.ListViewItem($(if ($dt) { $dt.ToString('ddd MMM d') } else { "$($d.date)" }))
        [void]$item.SubItems.Add((& $fm $d.stalls.totalSec))
        [void]$item.SubItems.Add(("{0:N1} s" -f [double]$d.stalls.longestSec))
        $st = @($d.starts | Where-Object { $_ })
        [void]$item.SubItems.Add($(if ($st) { "{0} (slowest {1})" -f $st.Count, (& $fm (($st | Measure-Object seconds -Maximum).Maximum)) } else { '0' }))
        [void]$item.SubItems.Add("$($d.errors.count)")
        [void]$item.SubItems.Add("$($d.errors.warnCount)")
        $h = @($d.hotSpots | Where-Object { $_ }) | Select-Object -First 1
        [void]$item.SubItems.Add($(if ($h) { "{0} ({1:N0}%)" -f (Format-DigestFrame $h.frame), [double]$h.pct } else { '' }))
        if (($st | Measure-Object seconds -Maximum).Maximum -ge 600 -or [double]$d.stalls.longestSec -ge 60) { $item.ForeColor = [System.Drawing.Color]::FromArgb(255, 170, 60, 0) }
        $item.Tag = $d
        [void]$list.Items.Add($item)
    }
    $dlg.Controls.Add($list)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(15, 276)
    $txt.Size = New-Object System.Drawing.Size(855, 316)
    $txt.Anchor = "Top, Bottom, Left, Right"
    $txt.Multiline = $true; $txt.ReadOnly = $true; $txt.ScrollBars = "Both"; $txt.WordWrap = $false
    $txt.BackColor = [System.Drawing.Color]::White
    $txt.Font = New-Object System.Drawing.Font("Consolas", 9)
    $dlg.Controls.Add($txt)

    $list.Add_SelectedIndexChanged({
        try {
            if (-not $list.SelectedItems.Count) { return }
            $d = $list.SelectedItems[0].Tag
            $o = New-Object System.Collections.Generic.List[string]
            $o.Add("$($d.date): log covers $(([datetime]$d.firstAt).ToString('HH:mm'))-$(([datetime]$d.lastAt).ToString('HH:mm')), $($d.lines) lines.")
            $o.Add("")
            $o.Add("MAIN THREAD FROZEN: $(& $fm $d.stalls.totalSec) in $($d.stalls.count) stalls, longest $($d.stalls.longestSec) s")
            $hrs = @($d.stalls.byHourSec)
            $mx = [math]::Max(60.0, [double](($hrs | Measure-Object -Maximum).Maximum))
            for ($i = 0; $i -lt $hrs.Count; $i++) {
                if ([double]$hrs[$i] -le 0) { continue }
                $o.Add(("  {0:00}:00  {1,-40} {2}" -f $i, ('#' * [math]::Max(1, [int](40 * [double]$hrs[$i] / $mx))), (& $fm $hrs[$i])))
            }
            $o.Add("")
            $hs = @($d.hotSpots | Where-Object { $_ })
            if ($hs) {
                $o.Add("WHAT THE STALL PROFILER CAUGHT ($(& $fm $d.hotTotalSec) profiled):")
                foreach ($h in $hs) { $o.Add(("  {0,3:N0}%  {1,9}  {2}" -f [double]$h.pct, (& $fm $h.sec), (Format-DigestFrame $h.frame))) }
                $o.Add("")
            }
            $st = @($d.starts | Where-Object { $_ })
            $o.Add("START-UPS: $($st.Count)")
            foreach ($s in $st) {
                $pl = @($s.plugins | Where-Object { $_ } | ForEach-Object { "$($_.name) $($_.sec) s" }) -join ', '
                $o.Add(("  ready {0}  after {1,-8}  slowest plugins: {2}" -f ([datetime]$s.ready).ToString('HH:mm'), (& $fm $s.seconds), $pl))
            }
            $o.Add("")
            $o.Add("ERRORS: $($d.errors.count)   WARNINGS: $($d.errors.warnCount)")
            foreach ($e in @($d.errors.top | Where-Object { $_ } | Select-Object -First 20)) { $o.Add(("  {0,4}x  {1}" -f $e.count, $e.msg)) }
            $txt.Text = $o -join "`r`n"
        } catch { $txt.Text = "Couldn't show this day: $($_.Exception.Message)" }
    }.GetNewClosure())

    $btnDir = New-Object System.Windows.Forms.Button
    $btnDir.Location = New-Object System.Drawing.Point(755, 600)
    $btnDir.Size = New-Object System.Drawing.Size(115, 28)
    $btnDir.Anchor = "Bottom, Right"
    $btnDir.Text = "Open Folder"
    Set-FlatButtonStyle $btnDir
    $btnDir.Add_Click({ if (Test-Path $dir) { Start-Process explorer.exe "`"$dir`"" } }.GetNewClosure())
    $dlg.Controls.Add($btnDir)

    $dlg.Add_Shown({ if ($list.Items.Count) { $list.Items[0].Selected = $true } }.GetNewClosure())
    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}

$linkUptime.Add_Click({
    try { Show-UptimeHistory; Update-UptimeLink } catch { Log "UPTIME HISTORY ERROR: $($_.Exception.Message)" }
})

$btnViewCrashes.Add_Click({
    try { Show-CrashViewer } catch { Log "VIEW CRASHES ERROR: $($_.Exception.Message)" }
})

# --- Tool self-update ------------------------------------------------------------------------
# Checks this tool's GitHub releases in a Runspace (never on the UI thread -- a slow network
# must not freeze the window). Once on launch, quietly: if something newer exists, the footer link
# turns into "Update to vX". Clicking it (or "Check for updates") downloads the installer, checks
# it against the SHA-256 GitHub publishes for the release asset, runs it silently once this
# window has closed, and reopens the tool. Installing this way also moves a copy that was
# installed from inside the Claude app's sandbox (where %LOCALAPPDATA% is redirected) to the real
# %LOCALAPPDATA%\OpenClawUpgradeTool, because this process runs outside that sandbox.
$toolReleaseScriptText = @'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try {
    $r = Invoke-RestMethod -Uri 'https://api.github.com/repos/Cobra11Murderer/unofficial-upgrade-tool-for-openclaw/releases/latest' -Headers @{ 'User-Agent' = 'OpenClawUpgradeTool' } -TimeoutSec 10
    # The file keeps its old name (and so do the install folder and the exe): versions before v1.18.0,
    # when this was called OpenClaw Upgrade Tool, only accept that one.
    $asset = @($r.assets | Where-Object { $_.name -match '^OpenClawUpgradeTool-Setup-[\d.]+\.exe$' })[0]
    [PSCustomObject]@{ Tag = ("$($r.tag_name)" -replace '^v', ''); Page = $r.html_url; Url = $asset.browser_download_url
                       Name = $asset.name; Size = [long]$asset.size; Digest = "$($asset.digest)" }
} catch {
    "__ERR__:$($_.Exception.Message)"
}
'@

$toolDownloadScriptText = @'
param($Url, $Name, $Size, $Digest)
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try {
    if ($Digest -notmatch '^sha256:([0-9a-fA-F]{64})$') { "__FAIL__:the release has no SHA-256 checksum to verify the download against"; return }
    $expected = $Matches[1]
    $dir = Join-Path $env:TEMP 'OpenClawUpgradeTool-update'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $dest = Join-Path $dir ($Name -replace '[^\w.\-]', '_')
    Invoke-WebRequest -Uri $Url -OutFile $dest -UseBasicParsing -TimeoutSec 180 -Headers @{ 'User-Agent' = 'OpenClawUpgradeTool' }
    $len = (Get-Item $dest).Length
    if ($Size -and $len -ne $Size) { Remove-Item $dest -Force; "__FAIL__:download was $len bytes, expected $Size"; return }
    $hash = (Get-FileHash $dest -Algorithm SHA256).Hash
    if ($hash -ne $expected.ToUpperInvariant()) { Remove-Item $dest -Force; "__FAIL__:checksum mismatch -- the download was deleted"; return }
    "__OK__:$dest"
} catch {
    "__FAIL__:$($_.Exception.Message)"
}
'@

$script:toolRelease = $null
$script:toolUpdateRun = $null
$script:toolUpdateMode = $null   # 'startup' / 'poll' (quiet; tray notice if newer), 'manual' (dialogs), 'download'
$toolUpdateTimer = New-Object System.Windows.Forms.Timer
$toolUpdateTimer.Interval = 300

function Test-NewerToolVersion([string]$tag) {
    try { return ([version]$tag -gt [version]$toolVersion) } catch { return $false }
}

function Set-UpdateLinkIdle {
    $linkCheckUpdate.Enabled = $true
    if ($script:newCopy) {
        $linkCheckUpdate.Text = "Restart for v$($script:newCopy.Version)"
        $linkCheckUpdate.LinkColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
        $linkCheckUpdate.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
        $toolTip.SetToolTip($linkCheckUpdate, "v$($script:newCopy.Version) is installed, but this window is still running v$toolVersion. Click to restart the tool.")
    } elseif ($script:toolRelease -and (Test-NewerToolVersion $script:toolRelease.Tag)) {
        $linkCheckUpdate.Text = "Update to v$($script:toolRelease.Tag)"
        $linkCheckUpdate.LinkColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
        $linkCheckUpdate.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
        $toolTip.SetToolTip($linkCheckUpdate, "v$($script:toolRelease.Tag) is out (you have v$toolVersion). Click to download, verify, and install it.")
    } else {
        $linkCheckUpdate.Text = "Check for updates"
        $linkCheckUpdate.LinkColor = [System.Drawing.Color]::FromArgb(255, 0, 0, 255)
        $linkCheckUpdate.Font = New-Object System.Drawing.Font("Segoe UI", 8)
    }
}

function Start-ToolUpdateCheck([string]$Mode) {
    if ($script:toolUpdateRun) { return }
    $script:toolUpdateMode = $Mode
    if ($Mode -eq 'manual') { $linkCheckUpdate.Enabled = $false; $linkCheckUpdate.Text = "Checking..." }
    $script:toolUpdateRun = Start-BackgroundScript -ScriptText $toolReleaseScriptText -ArgumentList @()
    $toolUpdateTimer.Start()
}

# Asks, then downloads. Returns without doing anything while a job is running: the installer
# replaces this tool's files, so the window has to close first.
function Request-ToolUpdateInstall {
    $rel = $script:toolRelease
    if ($script:bgRun) {
        [System.Windows.Forms.MessageBox]::Show("Wait for the current job to finish first -- installing the update closes this window.", "Update Upgrade Tool for OpenClaw", "OK", "Information") | Out-Null
        return
    }
    if (-not $rel.Url) {
        $open = [System.Windows.Forms.MessageBox]::Show("v$($rel.Tag) is out, but its release has no installer attached.`n`nOpen the release page?", "Update Available", "YesNo", "Information")
        if ($open -eq [System.Windows.Forms.DialogResult]::Yes) { Start-Process $rel.Page }
        return
    }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "Unofficial Upgrade Tool for OpenClaw v$($rel.Tag) is available (you have v$toolVersion).`n`n" +
        "Yes = download it ($([math]::Round($rel.Size / 1MB, 1)) MB), check its SHA-256 against the one GitHub publishes, then close this window, install it silently and reopen the tool.`n" +
        "No = open the release page instead.",
        "Update Available", "YesNoCancel", "Information")
    if ($answer -eq [System.Windows.Forms.DialogResult]::No) { Start-Process $rel.Page; return }
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $linkCheckUpdate.Enabled = $false
    $linkCheckUpdate.Text = "Downloading..."
    $lblStatus.Text = "Downloading Unofficial Upgrade Tool for OpenClaw v$($rel.Tag)..."
    $lblStatus.ForeColor = $colorText
    $script:toolUpdateMode = 'download'
    $script:toolUpdateRun = Start-BackgroundScript -ScriptText $toolDownloadScriptText -ArgumentList @($rel.Url, $rel.Name, $rel.Size, $rel.Digest)
    $toolUpdateTimer.Start()
}

# Runs the verified installer from a separate hidden PowerShell that first waits for this process
# to exit (its DLL and script are in use until then), then reopens the freshly installed tool.
function Start-ToolInstallerAndExit([string]$Installer) {
    $exe = Join-Path $env:LOCALAPPDATA 'OpenClawUpgradeTool\OpenClawUpgradeTool.exe'
    $q = { param($t) "'" + ($t -replace "'", "''") + "'" }
    $cmd = "Wait-Process -Id $PID -Timeout 60 -ErrorAction SilentlyContinue; Start-Sleep -Seconds 1; " +
           "`$p = Start-Process -FilePath $(& $q $Installer) -ArgumentList '/SP-','/SILENT','/SUPPRESSMSGBOXES','/NORESTART' -PassThru -Wait; " +
           "if (`$p.ExitCode -eq 0 -and (Test-Path $(& $q $exe))) { Start-Process -FilePath $(& $q $exe) }"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmd))
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    [System.Diagnostics.Process]::Start($psi) | Out-Null
    Log "Self-update: installer $Installer scheduled; closing so it can replace files"
    $script:reallyExit = $true
    $form.Close()
}

$toolUpdateTimer.Add_Tick({
  try {
    if (-not $script:toolUpdateRun) { $toolUpdateTimer.Stop(); return }
    if (-not $script:toolUpdateRun.Async.IsCompleted) { return }
    $toolUpdateTimer.Stop()
    $run = $script:toolUpdateRun
    $script:toolUpdateRun = $null
    try { $run.PS.EndInvoke($run.Async) | Out-Null } catch {}
    $out = @($run.Output)
    $run.PS.Dispose()
    $mode = $script:toolUpdateMode
    if ($mode -eq 'download') {
        $line = "$($out | Select-Object -Last 1)"
        if ($line -like "__OK__:*") {
            $lblStatus.Text = "Update downloaded and verified -- installing..."
            Start-ToolInstallerAndExit $line.Substring(7)
        } else {
            $why = $line -replace '^__FAIL__:', ''
            Log "Self-update download failed: $why"
            $lblStatus.Text = "Update download failed -- $why"
            $lblStatus.ForeColor = [System.Drawing.Color]::Red
            Set-UpdateLinkIdle
        }
        return
    }
    $rel = $out | Where-Object { $_ -isnot [string] -and $_.PSObject.Properties['Tag'] } | Select-Object -First 1
    if ($rel) { $script:toolRelease = $rel }
    Set-UpdateLinkIdle
    if ($rel -and $mode -ne 'manual' -and (Test-NewerToolVersion $rel.Tag)) { Send-UpdateNotice 'tool' "$($rel.Tag)" $toolVersion }
    if ($mode -ne 'manual') { return }
    if (-not $rel) {
        Log "Tool update check failed: $($out -join ' ')"
        [System.Windows.Forms.MessageBox]::Show("Couldn't check for updates (offline, or GitHub didn't respond in time).", "Check for Updates", "OK", "Warning") | Out-Null
    } elseif (-not (Test-NewerToolVersion $rel.Tag)) {
        [System.Windows.Forms.MessageBox]::Show("You're on the latest version (v$toolVersion).", "Check for Updates", "OK", "Information") | Out-Null
    } else {
        Request-ToolUpdateInstall
    }
  } catch {
    Log "TOOL UPDATE TIMER ERROR: $($_.Exception.Message)"
    $script:toolUpdateRun = $null
    Set-UpdateLinkIdle
  }
})

$linkCheckUpdate.Add_Click({
    try {
        if ($script:newCopy) { Request-ToolRestart }
        elseif ($script:toolRelease -and (Test-NewerToolVersion $script:toolRelease.Tag)) { Request-ToolUpdateInstall }
        else { Start-ToolUpdateCheck 'manual' }
    } catch {
        Log "UPDATE CHECK ERROR: $($_.Exception.Message)"
        Set-UpdateLinkIdle
    }
})

# Get-NetTCPConnection is WMI-backed and has no timeout of its own -- under system load
# (confirmed live: this call is what froze the whole window, "Not Responding", while the
# gateway itself was struggling and other work was adding CPU/disk pressure) it can block for
# many seconds, and since this runs on the UI thread every 10s via the status timer, that
# directly freezes the message pump for exactly as long as the call takes. A raw socket connect
# with an explicit short timeout can never block longer than that, no matter how loaded the
# system is, so the UI can never freeze on this check again.
function Test-PortOpen([string]$ComputerName, [int]$Port, [int]$TimeoutMs = 800) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($ComputerName, $Port, $null, $null)
        if ($async.AsyncWaitHandle.WaitOne($TimeoutMs) -and $client.Connected) {
            $client.EndConnect($async)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Update-GatewayStatus {
    # No step-by-step Log() calls in here on purpose: this runs every 10s via $statusTimer for
    # as long as the window stays open, and per-call diagnostic logging (added, and useful,
    # while hunting the Update-BackupStats hang below) would otherwise grow upgrade-gui.log
    # without bound for no ongoing benefit now that both functions are known-fast. The Shown
    # handler's own STEP log lines around the call to this function are enough to localize any
    # future one-time hang to "inside Update-GatewayStatus" without this per-tick noise.
    # Windows needs 2 seconds to say that nobody listens on a port, and the window stands still meanwhile. Its list of
    # ports says so at once.
    $listening = (Test-GatewayPort) -and (Test-PortOpen -ComputerName "127.0.0.1" -Port 18789 -TimeoutMs 800)
    $wasUp = $script:gatewayUp
    $script:gatewayUp = $listening
    if (-not $script:openClawMissing) { try { Update-LockHolderCheck -JustWentDown ($wasUp -eq $true -and -not $listening) } catch { Log "LOCK CHECK ERROR: $($_.Exception.Message)" } }
    if ($listening) {
        $lblGateway.Text = [char]0x25CF + "  Gateway: UP  (listening on 127.0.0.1:18789)"
        $lblGateway.ForeColor = [System.Drawing.Color]::DarkGreen
    } elseif ($script:openClawMissing -or $script:openClawNew) {
        $lblGateway.Text = [char]0x25CF + "  Gateway: none yet  (it comes with OpenClaw's setup)"
        $lblGateway.ForeColor = [System.Drawing.Color]::DimGray
    } else {
        $lblGateway.Text = [char]0x25CF + "  Gateway: DOWN  (not listening on 18789)"
        $lblGateway.ForeColor = [System.Drawing.Color]::DarkRed
    }
    # Real incident: the watchdog got manually disabled, forgotten about, and the gateway sat
    # down for 144 minutes with nothing trying to recover it. $script:watchdogDisabled is a cache
    # -- not a fresh Get-ScheduledTask call every 10s, which is the same class of WMI call that
    # caused an earlier freeze bug in this file -- set by Update-WatchdogButton (Shown, Refresh,
    # the toggle button, and after every job), but rendered here on every tick so the warning
    # can't silently disappear between those refreshes the way an un-cached version would.
    if ($script:watchdogDisabled) {
        $lblGateway.Text += "   |   WATCHDOG OFF -- won't auto-recover"
        $lblGateway.ForeColor = [System.Drawing.Color]::DarkOrange
    }
    # The watchdog's early warning: up, but its main thread frozen much of the last 10 minutes.
    $script:struggling = $null
    if ($listening) {
        try {
            $ws = Get-Content (Join-Path $env:USERPROFILE '.openclaw\watchdog-state.json') -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($ws.PSObject.Properties['struggleSince'] -and $ws.struggleSince) {
                $script:struggling = [pscustomobject]@{ Since = [datetime]$ws.struggleSince; Sec = $(if ($ws.PSObject.Properties['stallSec10']) { [int]$ws.stallSec10 } else { 0 }) }
                if (-not $script:watchdogDisabled) {
                    $lblGateway.Text = [char]0x25CF + "  Gateway: UP but struggling  (frozen $($script:struggling.Sec)s of the last 10 min)"
                    $lblGateway.ForeColor = [System.Drawing.Color]::DarkOrange
                }
            }
        } catch {}
    }
    Update-TrayStatus

    $watchdogPath = "$env:USERPROFILE\.openclaw\logs\watchdog-$(Get-Date -Format yyyy-MM).log"
    if (Test-Path $watchdogPath) {
        $last = Get-Content $watchdogPath -Tail 1 -ErrorAction SilentlyContinue
        $lblWatchdog.Text = if ($last -match '^\[(\d{4}-\d\d-\d\d \d\d:\d\d):\d\d\] (.*)$') { "Watchdog, $(([datetime]$Matches[1]).ToString('MMM d h:mm tt')): $($Matches[2])" } elseif ($last) { "Last watchdog event: $last" } else { "Last watchdog event: (log empty)" }
    } else {
        $lblWatchdog.Text = "Last watchdog event: (no watchdog log found)"
    }
}

# --- Gateway lock holder + gateway-down snapshots -----------------------------------------
# The lookup enumerates every process (~1s, WMI-backed), so it always runs in a Runspace --
# never on the UI thread, which is what froze this window in earlier versions. It only runs while
# the gateway is down and no job is running (a job stops the gateway on purpose).
$script:gatewayUp = $null
$script:lockRun = $null
$script:lockHolder = $null
$script:lockRowShown = $false
$script:lastSnapshotAt = [datetime]::MinValue
$lockRowHeight = 36

function Set-LockRow([bool]$show) {
    if ($show -eq $script:lockRowShown) { return }
    $delta = $(if ($show) { $lockRowHeight } else { -$lockRowHeight })
    $form.SuspendLayout()
    foreach ($c in @($form.Controls)) {
        if ($c -eq $lblLockHolder -or $c -eq $btnStopLockHolder) { continue }
        if ($c.Top -ge 58) { $c.Top += $delta }
    }
    $form.Height += $delta
    $lblLockHolder.Visible = $show
    if (-not $show) { $btnStopLockHolder.Visible = $false }
    $script:lockRowShown = $show
    $form.ResumeLayout()
}

# Saves a gateway-down snapshot (OpenClaw's log tail, the lock, processes, task state, event log)
# via the watchdog script, which owns that code so snapshots look the same whoever takes them.
function Start-GatewayDownSnapshot([string]$Reason, [switch]$Force) {
    $wd = Join-Path $env:USERPROFILE '.openclaw\gateway-watchdog.ps1'
    if (-not (Test-Path $wd)) { Log "No watchdog script at $wd -- snapshot skipped"; return }
    if (-not $Force -and ((Get-Date) - $script:lastSnapshotAt).TotalMinutes -lt 2) { return }
    $script:lastSnapshotAt = Get-Date
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$wd`" -SnapshotOnly -Reason `"$($Reason -replace '"', '')`"" + $(if ($Force) { " -Force" } else { "" })
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    [System.Diagnostics.Process]::Start($psi) | Out-Null
    Log "Gateway-down snapshot requested: $Reason"
}

function Update-LockHolderCheck([bool]$JustWentDown) {
    if ($script:gatewayUp -or $script:bgRun) { Set-LockRow $false; return }
    if ($JustWentDown) { Start-GatewayDownSnapshot "gateway stopped answering (seen by the upgrade tool)" }
    if ($script:lockRun) { return }
    $script:lockRun = Start-BackgroundScript -ScriptText ($openClawProcSrc + "`r`nGet-GatewayLockHolder`r`n") -ArgumentList @()
    $script:lockRun | Add-Member -NotePropertyName Mode -NotePropertyValue 'check'
    $lockTimer.Start()
}

function Format-ShortTime($d) { if ($d) { ([datetime]$d).ToString('h:mm tt') } else { '?' } }

function Show-LockHolder($h) {
    $script:lockHolder = $h
    if ($script:gatewayUp -or $script:bgRun -or -not $h) { Set-LockRow $false; return }
    $btnStopLockHolder.Enabled = $true
    switch ("$($h.State)") {
        'blocker' {
            $from = $(if ($h.Launcher) { " from $($h.Launcher)" } else { "" })
            $text = [char]0x26A0 + " Blocked by openclaw $($h.Kind) (PID $($h.Pid))$from, since $(Format-ShortTime $h.Started)"
            $tip = "$text`n`nWith the gateway down, OpenClaw commands run OpenClaw themselves and hold its state lock, so no gateway can start until they exit."
            $lblLockHolder.ForeColor = [System.Drawing.Color]::DarkRed
            $btnStopLockHolder.Visible = $true
        }
        'gateway' {
            $text = "Gateway process (PID $($h.Pid)) holds the lock -- still starting up? Since $(Format-ShortTime $h.Started)"
            $tip = "$text`n`nCold starts on this machine have taken several minutes. If it never comes up, use Restart Gateway."
            $lblLockHolder.ForeColor = [System.Drawing.Color]::DimGray
            $btnStopLockHolder.Visible = $false
        }
        'stale' {
            $text = [char]0x26A0 + " A gateway that's gone (PID $($h.Pid)) left its lock behind$(if ($h.NowIs) { "; that number is $($h.NowIs)'s now" })"
            $tip = "$text`n`nThe watchdog removes such a lock and starts the gateway again. Diagnose does it right away."
            $lblLockHolder.ForeColor = [System.Drawing.Color]::DarkRed
            $btnStopLockHolder.Visible = $false
        }
        default {
            $text = "Nothing holds the gateway lock -- the gateway just isn't running."
            $tip = "$text`n`nThe watchdog restarts it after 8 minutes down, or use Restart Gateway now."
            $lblLockHolder.ForeColor = [System.Drawing.Color]::DimGray
            $btnStopLockHolder.Visible = $false
        }
    }
    $lblLockHolder.Text = $text
    $toolTip.SetToolTip($lblLockHolder, $tip)
    Set-LockRow $true
    Update-TrayStatus
}

$lockTimer = New-Object System.Windows.Forms.Timer
$lockTimer.Interval = 300
$lockTimer.Add_Tick({
  try {
    if (-not $script:lockRun) { $lockTimer.Stop(); return }
    if (-not $script:lockRun.Async.IsCompleted) { return }
    $lockTimer.Stop()
    $run = $script:lockRun
    $script:lockRun = $null
    try { $run.PS.EndInvoke($run.Async) | Out-Null } catch { Log "LOCK RUN ERROR: $($_.Exception.Message)" }
    $holder = $null
    foreach ($o in $run.Output) {
        $s = "$o"
        if ($s -like "__STOP__:*") {
            $msg = $s.Substring(9)
            Append-Log "[$(Get-Date -Format 'HH:mm:ss')] Lock holder: $msg"
            $lblStatus.Text = "Lock holder: $msg"
            $lblStatus.ForeColor = $(if ($msg -like 'stopped*') { [System.Drawing.Color]::Green } else { [System.Drawing.Color]::DarkOrange })
        } elseif ($s -like "__START__:*") {
            Append-Log "[$(Get-Date -Format 'HH:mm:ss')] Gateway: $($s.Substring(10))"
        } elseif ($o -is [psobject] -and $o.PSObject.Properties['State']) {
            $holder = $o
        }
    }
    $run.PS.Dispose()
    if (-not $script:openClawMissing) { Show-LockHolder $holder }   # nothing to hold it otherwise
  } catch {
    Log "LOCK TIMER ERROR: $($_.Exception.Message)"
    $script:lockRun = $null
  }
})

$btnStopLockHolder.Add_Click({
  try {
    $h = $script:lockHolder
    if (-not $h -or $h.State -ne 'blocker' -or $script:bgRun) { return }
    if ($script:lockRun) {
        if ($script:lockRun.Mode -eq 'stop') { return }
        # A routine re-check is in flight -- drop it rather than ignoring the click.
        $lockTimer.Stop()
        try { $null = $script:lockRun.PS.BeginStop($null, $null) } catch {}
        $script:lockRun = $null
    }
    $from = $(if ($h.Launcher) { ", started by $($h.Launcher)" } else { "" })
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "Stop openclaw $($h.Kind) (PID $($h.Pid))$from, and start the gateway?`n`n" +
        "While the gateway is down, OpenClaw commands like this one run OpenClaw themselves and hold its state lock, so the gateway can't start until they finish.`n`n" +
        "Whatever it was doing (for example sending a message) is cancelled. The program that started it may try again once the gateway is up.",
        "Stop the lock holder?", "YesNo", "Warning")
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $btnStopLockHolder.Enabled = $false
    $lblStatus.Text = "Stopping PID $($h.Pid) and starting the gateway..."
    $lblStatus.ForeColor = $colorText
    Write-RunMarker "Stopping gateway lock holder: openclaw $($h.Kind) PID $($h.Pid)$from"
    Start-GatewayDownSnapshot "before stopping lock holder openclaw $($h.Kind) PID $($h.Pid)" -Force
    $stopScript = "param(`$ExpectedPid, `$TaskName)`r`n" + $openClawProcSrc + @'

$r = Stop-GatewayLockHolder $ExpectedPid
"__STOP__:$r"
if ($r -like 'stopped*') {
    try {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        if ($t.State -eq 'Disabled') { Enable-ScheduledTask -TaskName $TaskName | Out-Null }
        if ($t.State -ne 'Running') { Start-ScheduledTask -TaskName $TaskName; "__START__:started task '$TaskName'" }
        else { "__START__:task '$TaskName' already running -- its gateway can take the lock now" }
    } catch { "__START__:could not start task '$TaskName': $($_.Exception.Message)" }
}
Start-Sleep -Seconds 2
Get-GatewayLockHolder
'@
    $script:lockRun = Start-BackgroundScript -ScriptText $stopScript -ArgumentList @($h.Pid, $TaskName)
    $script:lockRun | Add-Member -NotePropertyName Mode -NotePropertyValue 'stop'
    $lockTimer.Start()
  } catch {
    Log "STOP LOCK HOLDER ERROR: $($_.Exception.Message)"
    $btnStopLockHolder.Enabled = $true
  }
})

# Deliberately NOT called from the 10s $statusTimer: a WMI-backed call bit us earlier in this file with
# Get-NetTCPConnection, and this used to be one (Get-TaskQuick isn't). Only refreshed on
# Shown, Refresh, and after a job finishes -- same cadence as Update-BackupStats.
function Update-WatchdogButton {
    $t = Get-TaskQuick "OpenClaw Gateway Watchdog"
    if ($t) {
        if ($t.State -eq "Disabled") {
            $btnToggleWatchdog.Text = [char]0x25CF + " &Watchdog: OFF"
            $toolTip.SetToolTip($btnToggleWatchdog, "The auto-restart watchdog is OFF -- click to turn it back on. If the gateway goes down, nothing restarts it while it's off.")
            $btnToggleWatchdog.ForeColor = [System.Drawing.Color]::DarkRed
            $script:watchdogDisabled = $true
        } else {
            $btnToggleWatchdog.Text = [char]0x25CF + " &Watchdog: ON"
            $toolTip.SetToolTip($btnToggleWatchdog, "The auto-restart watchdog is ON -- click to turn it off. Every action below pauses and resumes it automatically; turn it off only to leave it off on purpose.")
            $btnToggleWatchdog.ForeColor = [System.Drawing.Color]::DarkGreen
            $script:watchdogDisabled = $false
        }
    } else {
        $btnToggleWatchdog.Text = "Watchdog: not found"
        $btnToggleWatchdog.ForeColor = [System.Drawing.Color]::Gray
        $script:watchdogDisabled = $false
    }
    # Re-render the gateway label immediately with the fresh cached value, rather than waiting
    # for the next 10s tick to pick up a state that may have just changed (e.g. right after the
    # toggle button itself, or after a job's own pause/resume).
    Update-GatewayStatus
}

$btnToggleWatchdog.Add_Click({
    try {
        $t = Get-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop
        if ($t.State -eq "Disabled") {
            Enable-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" | Out-Null
            Append-Log "[$(Get-Date -Format 'HH:mm:ss')] Watchdog task manually re-enabled."
        } else {
            Disable-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" | Out-Null
            Append-Log "[$(Get-Date -Format 'HH:mm:ss')] Watchdog task manually disabled -- remember to re-enable it later."
        }
        Update-WatchdogButton
    } catch {
        Log "TOGGLE WATCHDOG ERROR: $($_.Exception.Message)"
    }
})

function Update-BackupStats {
    # THE ACTUAL ROOT CAUSE of every multi-minute-to-80-minute hang this whole investigation:
    # $backupDir was, for days, a plain 62MB FILE rather than a directory (a leftover from an
    # early manual test of `openclaw backup create --output <path>`, which writes directly to
    # <path> as a file when it doesn't already exist as a directory). Test-Path still returns
    # true for a file, so this function went ahead and called Get-ChildItem -File -Recurse on a
    # literal file path -- not a directory -- which hung catastrophically (confirmed: >60s and
    # still not returned, reproduced directly outside the GUI entirely). Every bug fixed earlier
    # in this file (a timeout, the taskkill -Wait) was real but was never the
    # actual blocker for THIS symptom. Now verifies it's genuinely a directory first, and if
    # something else is sitting at that path, reports that clearly instead of ever calling
    # Get-ChildItem on it.
    Log "  SUBSTEP: Update-BackupStats checking path type"
    if (Test-Path $backupDir -PathType Container) {
        Log "  SUBSTEP: Get-ChildItem backupDir starting"
        $files = Get-ChildItem $backupDir -File -Recurse -ErrorAction SilentlyContinue
        Log "  SUBSTEP: Get-ChildItem backupDir returned ($($files.Count) files)"
        $lblBackups.ForeColor = $colorText
        $newest = $files | Sort-Object LastWriteTime | Select-Object -Last 1
        $s = Get-BackupStatus; $on = (Get-BackupSettings).enabled
        if ($newest) {
            $lblBackups.Text = "Backups: $(@($files).Count), newest $($newest.LastWriteTime.ToString('MMM d')) ($(Format-Ago $newest.LastWriteTime))"
            if (((Get-Date) - $newest.LastWriteTime).TotalDays -gt 14) { $lblBackups.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0) }
        } else {
            $lblBackups.Text = "Backups: none yet"
            $lblBackups.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
        }
        if ($on -and $s -and "$($s.error)") { $lblBackups.Text += " -- last one FAILED"; $lblBackups.ForeColor = [System.Drawing.Color]::DarkRed }
    } elseif (Test-Path $backupDir) {
        $lblBackups.Text = "Backups: ERROR -- $backupDir exists but is a file, not a folder"
    } else {
        $lblBackups.Text = "Backups: none yet"
    }
    Log "  SUBSTEP: Update-BackupStats done"
}

function Invoke-StatusRefresh {
    Update-GatewayStatus
    Update-WatchdogButton
    # Visible confirmation that a refresh actually happened -- without this, clicking Refresh
    # (or pressing F5) when nothing changed looks indistinguishable from doing nothing at all,
    # confirmed live: exactly this was reported as "F5 doesn't do anything."
    $lblStatus.Text = "Refreshed at $(Get-Date -Format 'HH:mm:ss')."
}

$btnRefreshGateway.Add_Click({
    try { Invoke-StatusRefresh } catch { Log "REFRESH BUTTON ERROR: $($_.Exception.Message)" }
}.GetNewClosure())

# Escape closes the window; F5 refreshes status -- matches the convention most Windows tool
# windows and browsers already use, so it works without being discoverable from the UI alone.
$form.KeyPreview = $true
$form.Add_KeyDown({
    param($sender, $e)
    try {
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
            $form.Close()
        } elseif ($e.KeyCode -eq [System.Windows.Forms.Keys]::F5) {
            Invoke-StatusRefresh
        }
    } catch { Log "KEYDOWN HANDLER ERROR: $($_.Exception.Message)" }
}.GetNewClosure())

# Auto-refresh the gateway status every 10s so the window stays live without needing clicks.
$statusTimer = New-Object System.Windows.Forms.Timer
$statusTimer.Interval = 10000
$statusTimer.Add_Tick({
    try { Update-GatewayStatus } catch { Log "STATUS TIMER ERROR: $($_.Exception.Message)" }
    try { Update-SpeedKeeper } catch { Log "FULL SPEED ERROR: $($_.Exception.Message)" }
})
$statusTimer.Start()

# Finds OpenClaw CLI/TUI processes this tool didn't start (e.g. an `openclaw tui` agent seat, a
# `message send` from another script). Real incident: an agent seat's TUI, started before an
# upgrade and relaunching itself every 30s, kept the old version holding OpenClaw's database --
# npm couldn't replace its native module, doctor's migration stalled until it was killed at its
# timeout, and the restarted gateway sat blocked for an hour. CLI entry points run openclaw.mjs;
# the gateway itself runs dist\index.js and is never matched. Anything descended from this
# process (version checks, the portal lookup, the job's own commands) is excluded. Defined once
# as text so both the UI (dot-sourced below) and every job Runspace get the same copy.
$openClawProcSrc = @'
# Is this PC overloaded? Its processor use doesn't say: programs in the background share a few slow cores. Here, with
# 27% of the processor in use, 140 threads were waiting for their turn and programs took up to a minute to start.
# $null if it isn't, or if it can't be told.
function Get-PcJam {
    $cpu = { $h = @{}; foreach ($p in @(Get-Process)) { try { $h[$p.Id] = @($p.ProcessName, $p.TotalProcessorTime.TotalSeconds) } catch {} }; $h }
    $a = & $cpu; $sw = [Diagnostics.Stopwatch]::StartNew(); $n = @()
    foreach ($i in 1..3) {
        try { $n += [int](Get-CimInstance Win32_PerfFormattedData_PerfOS_System -Property ProcessorQueueLength -OperationTimeoutSec 15 -ErrorAction Stop).ProcessorQueueLength } catch { return }
        if ($i -lt 3) { Start-Sleep -Milliseconds 600 }
    }
    $wait = @($n | Sort-Object)[0]; if ($wait -lt 2 * [Environment]::ProcessorCount) { return }
    $b = & $cpu; $sec = $sw.Elapsed.TotalSeconds; $by = @{}
    foreach ($id in $b.Keys) { if ($a[$id]) { $by[$b[$id][0]] += $b[$id][1] - $a[$id][1] } }
    [pscustomobject]@{ Waiting = $wait; Top = @($by.Keys | Where-Object { $by[$_] / $sec -ge 0.3 } | Sort-Object { -$by[$_] } | Select-Object -First 3) }
}
# How long something took, for people: "45 s", "6m 40s".
function Format-Took([double]$Sec) { $s = [int][math]::Round($Sec); $(if ($s -lt 60) { "$s s" } else { "{0}m {1:00}s" -f [math]::Floor($s / 60), ($s % 60) }) }
function Get-OpenClawCliProcesses {
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $parent = @{}
    foreach ($p in $all) { $parent[[int]$p.ProcessId] = [int]$p.ParentProcessId }
    foreach ($p in $all) {
        if ($p.Name -ne 'node.exe' -or "$($p.CommandLine)" -notmatch 'openclaw\.mjs') { continue }
        if ("$($p.CommandLine)" -match 'openclaw\.mjs"?\s+channels status --json') { continue }   # the watchdog asking, for a few seconds
        $id = [int]$p.ProcessId
        $ours = $false
        for ($i = 0; $i -lt 40 -and $id; $i++) {
            if ($id -eq $PID) { $ours = $true; break }
            $next = $parent[$id]
            if (-not $next -or $next -eq $id) { break }
            $id = $next
        }
        if ($ours) { continue }
        $kind = if ("$($p.CommandLine)" -match 'openclaw\.mjs"?\s+([\w-]+)') { $Matches[1] } else { 'command' }
        [PSCustomObject]@{ Id = [int]$p.ProcessId; Kind = $kind; Started = $p.CreationDate }
    }
}
function Stop-OpenClawCliProcesses {
    foreach ($p in @(Get-OpenClawCliProcesses)) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; "'$($p.Kind)' (PID $($p.Id))" } catch {}
    }
}
# Kills whatever an `openclaw ...` command left behind. Waiting for the cmd.exe wrapper to exit is
# not enough: real incident, Open Portal's `openclaw dashboard` exited, but its node child kept
# running OpenClaw locally ("agent-embedded", because the gateway had just died) and held the state
# lock, so no gateway could start. Orphans still carry their dead parent's PID, so this walks down
# from $RootId; anything created before $Since is skipped as an unrelated process that reused a PID.
# A gateway process (and anything under it) is never touched -- `gateway restart` or doctor may
# legitimately start the real gateway. Returns how many processes it stopped.
function Stop-ProcessTreeSince([int]$RootId, [datetime]$Since) {
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $kids = @{}
    foreach ($p in $all) {
        $pp = [int]$p.ParentProcessId
        if (-not $kids.ContainsKey($pp)) { $kids[$pp] = New-Object System.Collections.ArrayList }
        [void]$kids[$pp].Add($p)
    }
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($RootId)
    $seen = @{}
    $stopped = 0
    while ($queue.Count) {
        $id = [int]$queue.Dequeue()
        if ($seen.ContainsKey($id)) { continue }
        $seen[$id] = $true
        if (-not $kids.ContainsKey($id)) { continue }
        foreach ($c in $kids[$id]) {
            if ([int]$c.ProcessId -eq $id) { continue }
            if ($c.CreationDate -and $c.CreationDate -lt $Since.AddSeconds(-2)) { continue }
            if ("$($c.CommandLine)" -match 'index\.js"?\s+gateway') { continue }
            $queue.Enqueue([int]$c.ProcessId)
            try { Stop-Process -Id $c.ProcessId -Force -ErrorAction Stop; $stopped++ } catch {}
        }
    }
    try { Stop-Process -Id $RootId -Force -ErrorAction Stop } catch {}
    $stopped
}
# Get-NetTCPConnection takes 1 to 3 seconds for this, .NET 10 milliseconds.
function Test-GatewayPort { foreach ($l in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) { if ($l.Port -eq 18789) { return $true } }; $false }
# The process that listens there, 0 if none. Asked while the gateway still runs, so its seconds don't count.
function Get-GatewayListener { try { [int]@(Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction Stop)[0].OwningProcess } catch { 0 } }
# Until the port is quiet and that process is gone: only then has it let go of its files. 30 seconds at most.
function Wait-GatewayStopped([int]$Id) {
    $end = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $end -and ((Test-GatewayPort) -or ($Id -and (Get-Process -Id $Id -ErrorAction SilentlyContinue)))) { Start-Sleep -Milliseconds 300 }
    Start-Sleep -Seconds 1
}
function Test-GatewayProcessAlive([datetime]$Since = [datetime]::MinValue) {
    [bool](Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { "$($_.CommandLine)" -match 'index\.js"?\s+gateway' -and $_.CreationDate -ge $Since })
}
# The node.exe that the gateway is started with, as its start file says. '' if that says nothing.
function Get-GatewayNodePath {
    try { $m = [regex]::Match([IO.File]::ReadAllText("$env:USERPROFILE\.openclaw\gateway.cmd"), '(?im)^\s*(?:"([^"\r\n]+\\node\.exe)"|([a-z%]\S*\\node\.exe)\s)'); if ($m.Success) { return [Environment]::ExpandEnvironmentVariables("$($m.Groups[1].Value)$($m.Groups[2].Value)") } } catch {}
    ''
}
# After an 'openclaw update', OpenClaw can look after itself: the gateway then runs a release of its own in
# ~\.openclaw\git-install, npm's copy only leads there, and another one from npm doesn't reach the gateway.
# Where that is; '' for an ordinary npm install.
function Get-ManagedRelease {
    $oc = Join-Path $env:USERPROFILE '.openclaw'
    try { $m = [regex]::Match([IO.File]::ReadAllText("$oc\gateway.cmd"), '(?im)^(?!\s*(?:rem\b|::)).*?([a-z%][^"\r\n]*?[\\/]git-install)[\\/]'); if ($m.Success) { return "$oc\git-install" } } catch {}
    if (Test-Path -LiteralPath (Join-Path $env:APPDATA 'npm\node_modules\openclaw\.openclaw-launcher')) { return "$oc\git-install" }
    ''
}
# Whether the process with the lock's number is the one that wrote it. After a restart of the PC, Windows can give that
# number to any program. OpenClaw takes that one for a running gateway then, and doesn't start (its issue #160061).
function Test-LockOwner($Born, $Lock) {
    if (-not $Born) { return $true }
    try { $at = [double]$Lock.startTime; if ($at -gt 1e12 -and $at -lt 1e14) { return [math]::Abs(($Born.ToUniversalTime() - [datetime]'1970-01-01').TotalMilliseconds - $at) -lt 5000 } } catch {}
    try { $at = $(if ($Lock.createdAt -is [datetime]) { $Lock.createdAt } else { [datetime]::Parse("$($Lock.createdAt)", [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind') }); return $Born.ToUniversalTime() -le $at.ToUniversalTime().AddSeconds(30) } catch {}
    $true
}
# Who holds OpenClaw's gateway state lock (~\.openclaw\tmp\openclaw\gateway.state.lock). Real
# incidents (2026-12-11, twice): with the gateway down, `openclaw message send` from a Command
# Center alert and this tool's own Open Portal ran OpenClaw locally ("agent-embedded"), took the
# lock, and no gateway could start until they were found by hand. State is one of:
#   none     -- no lock file;            stale   -- the PID is gone (or was reused since)
#   gateway  -- a gateway process holds it (normal, maybe still starting up)
#   blocker  -- something else holds it;  unreadable -- couldn't parse the lock file
# The holder is often a respawned child whose own command line is just `node --import data:...`,
# so the OpenClaw command and the program that launched it are found by walking up its parents.
# TopPid is the outermost OpenClaw process in that chain -- killing its tree removes the holder.
function Get-GatewayLockHolder([string]$Path = (Join-Path $env:USERPROFILE '.openclaw\tmp\openclaw\gateway.state.lock')) {
    $path = $Path
    if (-not (Test-Path -LiteralPath $path)) { return [PSCustomObject]@{ State = 'none' } }
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete')
        try { $raw = (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        $lock = $raw.Substring(0, $raw.LastIndexOf('}') + 1) | ConvertFrom-Json
    } catch {
        return [PSCustomObject]@{ State = 'unreadable'; Error = $_.Exception.Message }
    }
    $lockedAt = $null
    try {
        $lockedAt = if ($lock.createdAt -is [datetime]) { $lock.createdAt.ToLocalTime() } else {
            [datetime]::Parse("$($lock.createdAt)", [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() }
    } catch {}
    $info = [ordered]@{ State = ''; Pid = [int]$lock.pid; Role = "$($lock.role)"; Phase = "$($lock.startupPhase)"
                        LockedAt = $lockedAt; Kind = $null; TopPid = 0; Started = $null; Launcher = $null; NowIs = '' }
    $byId = @{}
    foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) { $byId[[int]$p.ProcessId] = $p }
    $proc = $byId[$info.Pid]
    if (-not $proc -or -not (Test-LockOwner $proc.CreationDate $lock)) {
        $info.State = 'stale'; if ($proc) { $info.NowIs = "$($proc.Name)" }
        return [PSCustomObject]$info
    }
    $top = $proc; $launcher = $null; $cur = $proc
    for ($i = 0; $i -lt 12 -and $cur; $i++) {
        $cl = "$($cur.CommandLine)"
        if ($cl -match 'index\.js"?\s+gateway') { if (-not $info.Kind) { $info.Kind = 'gateway' }; $top = $cur }
        elseif ($cl -match 'openclaw\.mjs"?\s+([\w-]+)') { if (-not $info.Kind) { $info.Kind = $Matches[1] }; $top = $cur }
        elseif ($cur.Name -in @('node.exe', 'cmd.exe', 'conhost.exe') -or
                ($cur.Name -in @('powershell.exe', 'pwsh.exe') -and $cl -match 'openclaw')) { }
        else { $launcher = $cur; break }
        $parentId = [int]$cur.ParentProcessId
        $parent = $byId[$parentId]
        # A parent created after its "child" is an unrelated process that reused a dead parent's PID.
        if (-not $parent -or $parentId -eq [int]$cur.ProcessId -or
            ($parent.CreationDate -and $cur.CreationDate -and $parent.CreationDate -gt $cur.CreationDate)) { break }
        $cur = $parent
    }
    if (-not $info.Kind) { $info.Kind = 'command' }
    $info.TopPid = [int]$top.ProcessId
    $info.Started = $top.CreationDate
    if ($launcher) {
        $scriptName = if ("$($launcher.CommandLine)" -match '([^\\/"\s]+\.(py|ps1|js|mjs|cjs|ts|sh|cmd|bat|vbs))\b') { " $($Matches[1])" } else { '' }
        $info.Launcher = "$($launcher.Name -replace '\.exe$', '')$scriptName (PID $($launcher.ProcessId))"
    }
    $info.State = if ($info.Role -eq 'gateway' -or $info.Kind -eq 'gateway') { 'gateway' } else { 'blocker' }
    [PSCustomObject]$info
}
# Stops the lock holder found by Get-GatewayLockHolder -- only if the same PID still holds the
# lock and still isn't a gateway, so a stale click can never kill a gateway that just started.
function Stop-GatewayLockHolder([int]$ExpectedPid) {
    $h = Get-GatewayLockHolder
    if ($h.State -ne 'blocker' -or $h.Pid -ne $ExpectedPid) { return "nothing to stop (lock is now: $($h.State))" }
    $null = & taskkill.exe /T /F /PID $h.TopPid 2>&1
    if ($h.TopPid -ne $h.Pid) { try { Stop-Process -Id $h.Pid -Force -ErrorAction Stop } catch {} }
    Start-Sleep -Milliseconds 800
    if (Get-Process -Id $h.Pid -ErrorAction SilentlyContinue) { return "FAILED: PID $($h.Pid) is still running" }
    "stopped openclaw $($h.Kind) (PID $($h.Pid))"
}
'@
. ([scriptblock]::Create($openClawProcSrc))

# Plugins that didn't come with OpenClaw itself (from npm). OpenClaw passes over one that needs a newer OpenClaw,
# and only its log says so. After a rollback that is the plugin of the newer version: 'doctor --fix' gets
# plugins that are too old, but leaves newer ones alone. So Discord, say, would be gone.
$pluginFitSrc = @'
function Get-PlainVersion([string]$v) { if ($v -match '(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" } }
# Enough of npm's range syntax for plugin peerDependencies: >=, <=, >, <, =, ^, ~, x/*,
# space-separated AND, || OR.
function Test-VersionRange([string]$range, [version]$v) {
    if (-not $range -or $range.Trim() -in @('*', 'x', 'latest')) { return $true }
    foreach ($alt in ($range -split '\|\|')) {
        $ok = $true
        foreach ($c in ($alt.Trim() -split '\s+' | Where-Object { $_ })) {
            if ($c -notmatch '^(>=|<=|>|<|=|\^|~)?v?(\d+)\.(\d+)\.(\d+)') { continue }
            $op = $Matches[1]; $b = [version]"$($Matches[2]).$($Matches[3]).$($Matches[4])"
            $pass = switch ($op) {
                '>=' { $v -ge $b } '<=' { $v -le $b } '>' { $v -gt $b } '<' { $v -lt $b }
                '^'  { $v -ge $b -and $v.Major -eq $b.Major }
                '~'  { $v -ge $b -and $v.Major -eq $b.Major -and $v.Minor -eq $b.Minor }
                default { $v -eq $b }
            }
            if (-not $pass) { $ok = $false; break }
        }
        if ($ok) { return $true }
    }
    $false
}
# The copy in use of each. OpenClaw puts a marker next to one that it has replaced; of others, the newest counts.
function Get-OwnPlugins {
    $all = foreach ($d in @(Get-ChildItem -LiteralPath "$env:USERPROFILE\.openclaw\npm\projects" -Directory -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath "$($d.FullName)\.openclaw-retained-npm-installs") { continue }
        try { $deps = ([IO.File]::ReadAllText("$($d.FullName)\package.json") | ConvertFrom-Json).dependencies } catch { continue }
        foreach ($name in @($deps.PSObject.Properties | ForEach-Object { $_.Name })) {
            $at = "$($d.FullName)\node_modules\$($name -replace '/', '\')"
            try { $p = [IO.File]::ReadAllText("$at\package.json") | ConvertFrom-Json } catch { continue }
            if (-not $p.openclaw) { continue }
            # Windows PowerShell can't read a property without a name, and Discord's file has one.
            $id = ''; $title = ''; try { $m = [IO.File]::ReadAllText("$at\openclaw.plugin.json") -replace '""\s*:', '"_":' | ConvertFrom-Json; $id = "$($m.id)"; $title = "$($m.name)" } catch {}
            $lock = "$($d.FullName)\package-lock.json"
            [pscustomobject]@{ Package = $name; Id = $id; Name = $(if ($title) { $title } else { $name }); Version = "$($p.version)"
                               Needs = @(@($p.openclaw.compat.pluginApi, $p.openclaw.install.minHostVersion) | Where-Object { $_ } | ForEach-Object { "$_" }); At = $(if (Test-Path -LiteralPath $lock) { (Get-Item -LiteralPath $lock).LastWriteTime } else { $d.LastWriteTime }) }
        }
    }
    @($all | Where-Object { $_ } | Group-Object Package | Sort-Object Name | ForEach-Object { @($_.Group | Sort-Object At)[-1] })
}
# Why this version of OpenClaw passes over a plugin, '' if it doesn't.
function Get-Misfit($Plugin, [string]$Version) {
    $v = Get-PlainVersion $Version; if (-not $v) { return '' }
    foreach ($n in $Plugin.Needs) { if (-not (Test-VersionRange $n $v)) { return $(if ($n -match '^>=\s*(\S+)$') { "needs OpenClaw $($Matches[1]) or newer" } else { "needs OpenClaw $n" }) } }
    ''
}
# What 'openclaw plugins list --json' says about plugins that are on and can't be loaded: name and reason.
function Get-PluginTrouble([string]$Text) {
    try { $j = $Text.Substring($Text.IndexOf('{')) | ConvertFrom-Json } catch { return }
    $names = @{}; foreach ($p in @($j.plugins)) { if ($p.id) { $names["$($p.id)"] = "$($p.name)" } }
    $all = @($j.plugins | Where-Object { $_ -and $_.status -eq 'error' -and $_.enabled -ne $false } | ForEach-Object { [pscustomobject]@{ Id = "$($_.id)"; Why = "$($_.error)" } }) +
           @($j.diagnostics | Where-Object { $_ -and $_.level -eq 'error' -and $_.pluginId } | ForEach-Object { [pscustomobject]@{ Id = "$($_.pluginId)"; Why = "$($_.message)" } })
    foreach ($g in @($all | Group-Object Id | Sort-Object Name)) { [pscustomobject]@{ Name = $(if ($names[$g.Name]) { $names[$g.Name] } else { $g.Name }); Why = "$(@($g.Group | Where-Object { $_.Why })[0].Why)" } }
}
# In a job, after doctor and before the gateway starts: the matching release of each plugin that doesn't fit.
function Repair-Plugins([string]$Version) {
    $odd = @(Get-OwnPlugins | Where-Object { (Get-Misfit $_ $Version) -and $_.Id -match '^[\w-]+$' }); if (-not $odd) { return }
    foreach ($p in $odd) { "The $($p.Name) plugin ($($p.Version)) $(Get-Misfit $p $Version), so OpenClaw $Version would leave it out." }
    # Doctor can have started the gateway already, and OpenClaw changes no plugins while it runs.
    if (Test-GatewayPort) { $id = Get-GatewayListener; $null = Invoke-OpenClawCommand 'gateway stop --force' 60; Wait-GatewayStopped $id }
    "Getting the release that goes with OpenClaw $Version (this can take a few minutes)..."
    $r = Invoke-OpenClawCommand "plugins update $(@($odd | ForEach-Object { $_.Id }) -join ' ') --accept-capabilities --acknowledge-install-policy-warning" 900
    # A line for every place in a plugin's code that OpenClaw can't compile: hundreds, and nothing to act on.
    "$($r.Output)" -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '^\s*Plugin runtime compatibility:' } | Select-Object -Last 25 | ForEach-Object { "  $_" }
    foreach ($p in @(Get-OwnPlugins | Where-Object { $_.Package -in $odd.Package })) {
        $why = Get-Misfit $p $Version
        if ($why) { "  The $($p.Name) plugin still $why. It won't work until you upgrade OpenClaw again; 'Update Plugins' tries this once more." } else { "  $($p.Name) $($p.Version) is in place." }
    }
}
'@

# Security holes that are publicly known, and which line of releases this PC goes with. The watchdog has the same
# functions -- keep them in step (a test compares them).
$securitySrc = @'
# OpenClaw's releases as text that sorts in their order: 2026.7.1-beta.2, 2026.7.1, 2026.7.1-2.
function ConvertTo-VersionKey([string]$v) {
    if ($v -notmatch '^\s*v?(\d{1,6})\.(\d{1,6})(?:\.(\d{1,6}))?(?:-([0-9A-Za-z.\-]+))?') { return '' }
    $n = @([int]$Matches[1], [int]$Matches[2], [int]"0$($Matches[3])"); $t = "$($Matches[4])"; $kind = 5; $m = 0
    if ($t) { $kind = $(if ($t -match '^\d+$') { 6 } elseif ($t -like 'alpha*') { 1 } elseif ($t -like 'beta*') { 2 } else { 3 }); if ($t -match '(\d{1,9})$') { $m = [int]$Matches[1] } }
    '{0:d6}.{1:d6}.{2:d6}.{3}.{4:d9}' -f $n[0], $n[1], $n[2], $kind, $m
}
function Test-NewerVersion([string]$A, [string]$B) { $x = ConvertTo-VersionKey $A; $y = ConvertTo-VersionKey $B; $x -and $y -and [string]::CompareOrdinal($x, $y) -gt 0 }
# Is a version in a range like ">= 2026.2.26, < 2026.7.1 || = 2026.7.3"?
function Test-HoleRange([string]$Range, [string]$Version) {
    $v = ConvertTo-VersionKey $Version; if (-not $v) { return $false }
    foreach ($alt in ($Range -split '\|\|')) {
        if ($alt.Trim() -eq '*') { return $true }
        $parts = [regex]::Matches($alt, '(>=|<=|<|>|=)?\s*v?(\d+\.\d+[0-9A-Za-z.\-]*)'); if (-not $parts.Count) { continue }
        $in = $true
        foreach ($p in $parts) {
            $d = [string]::CompareOrdinal($v, (ConvertTo-VersionKey $p.Groups[2].Value)); $op = $p.Groups[1].Value
            if (-not $(if ($op -eq '>=') { $d -ge 0 } elseif ($op -eq '<=') { $d -le 0 } elseif ($op -eq '<') { $d -lt 0 } elseif ($op -eq '>') { $d -gt 0 } else { $d -eq 0 })) { $in = $false; break }
        }
        if ($in) { return $true }
    }
    $false
}
# The plugins that came from npm. A folder with that marker was replaced by a newer one.
function Get-PluginPackages {
    $all = @{}
    foreach ($d in @(Get-ChildItem -LiteralPath "$env:USERPROFILE\.openclaw\npm\projects" -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)) {
        if (Test-Path -LiteralPath "$($d.FullName)\.openclaw-retained-npm-installs") { continue }
        try { $deps = ([IO.File]::ReadAllText("$($d.FullName)\package.json") | ConvertFrom-Json).dependencies } catch { continue }
        foreach ($n in @($deps.PSObject.Properties | ForEach-Object { $_.Name })) {
            try { $p = [IO.File]::ReadAllText("$($d.FullName)\node_modules\$($n -replace '/', '\')\package.json") | ConvertFrom-Json } catch { continue }
            if ($p.openclaw -and "$($p.version)" -match '^\d') { $all[$n] = [pscustomobject]@{ Package = $n; Version = "$($p.version)" } }
        }
    }
    @($all.Values | Sort-Object Package)
}
function Read-SecurityInfo { try { [IO.File]::ReadAllText("$env:USERPROFILE\.openclaw\upgrade-tool-security.json") | ConvertFrom-Json } catch { $null } }
# What's publicly known, from two lists that each lack what the other has for a while: OpenClaw's own at GitHub, and
# npm's. They're told names and version numbers, nothing else. Node.js marks the releases that closed a hole. Kept in
# a file that the watchdog and this tool share. $null if nothing is known, and nobody could be asked.
function Update-SecurityInfo([string]$Installed, [string]$Latest = '', [string]$Node = '', [double]$MaxHours = 20, [int]$Sec = 20) {
    $old = Read-SecurityInfo; $ask = [ordered]@{ openclaw = @(@($Installed, $Latest) | Where-Object { $_ -match '^\d' } | Select-Object -Unique) }
    if (-not $ask['openclaw'].Count) { return $old }
    if (-not $Node -and $old -and $old.node) { $Node = "$($old.node.version)" }; $Node = $Node.Trim().TrimStart('v')
    foreach ($p in @(Get-PluginPackages)) { $ask[$p.Package] = @($p.Version) }
    $want = @(foreach ($n in @($ask.Keys)) { foreach ($v in $ask[$n]) { "$n@$v" } }) + @($(if ($Node -match '^\d+\.\d+\.\d+$') { "node@$Node" }) | Where-Object { $_ })
    if ($old -and $old.at) {
        $age = ((Get-Date) - [datetime]$old.at).TotalHours; if (@($old.from).Count -lt 2) { $MaxHours = [math]::Min($MaxHours, 2) }   # one of the lists didn't answer
        if ($age -ge 0 -and $age -lt $MaxHours -and -not @($want | Where-Object { $_ -notin @($old.asked) }).Count) { return $old }
    }
    $new = @{}; $from = @(); $nodeInfo = $(if ($old -and $old.node -and "$($old.node.version)" -eq $Node) { $old.node })
    $clean = { param([string]$t) $t = ($t -replace '[\x00-\x20\x7f]+', ' ').Trim(); if ($t.Length -gt 160) { $t.Substring(0, 157) + '...' } else { $t } }
    $level = { param([string]$s) $(if ($s -eq 'moderate') { 'medium' } elseif ($s -in 'critical', 'high', 'medium', 'low') { $s.ToLower() } else { 'unrated' }) }
    $id = { param([string]$s) $(if ($s -match 'GHSA(-[0-9a-z]{4}){3}') { $Matches[0] } else { '' }) }
    $json = { param($Task) $j = $Task.Result | ConvertFrom-Json; @($j | ForEach-Object { $_ }) }   # Windows PowerShell hands over a list as one thing
    $web = $null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12; Add-Type -AssemblyName System.Net.Http
        $h = New-Object System.Net.Http.HttpClientHandler; $h.AutomaticDecompression = 'GZip, Deflate'
        $web = New-Object System.Net.Http.HttpClient $h; $web.Timeout = [TimeSpan]::FromSeconds($Sec); [void]$web.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', 'OpenClawUpgradeTool')
        # All at once.
        $body = New-Object System.Net.Http.StringContent (ConvertTo-Json $ask -Compress), ([Text.Encoding]::UTF8), 'application/json'
        $atGitHub = $web.GetStringAsync('https://api.github.com/repos/openclaw/openclaw/security-advisories?per_page=100')
        $atNpm = $web.PostAsync('https://registry.npmjs.org/-/npm/v1/security/advisories/bulk', $body)
        $atNode = $(if ($Node -match '^\d+\.\d+\.\d+$') { $web.GetStringAsync('https://nodejs.org/dist/index.json') })
        try {
            foreach ($a in (& $json $atGitHub)) {
                $g = & $id "$($a.ghsa_id)"; if (-not $g) { continue }
                foreach ($v in @($a.vulnerabilities)) {
                    $n = "$($v.package.name)"; if ("$($v.package.ecosystem)" -ne 'npm' -or -not $ask.Contains($n)) { continue }
                    $fix = @([regex]::Matches("$($v.patched_versions)", '\d+\.\d+[0-9A-Za-z.\-]*') | ForEach-Object { $_.Value }) -join ', '; $k = "$g $n"
                    # One per line of releases that it was fixed in.
                    if ($new[$k]) { $new[$k].range += " || $($v.vulnerable_version_range)"; $new[$k].fixed = @(@($new[$k].fixed, $fix) | Where-Object { $_ }) -join ', '; continue }
                    $day = ''; try { $day = ([datetime]$a.published_at).ToUniversalTime().ToString('yyyy-MM-dd') } catch {}
                    $new[$k] = [pscustomobject]@{ id = $g; package = $n; severity = (& $level "$($a.severity)"); title = (& $clean "$($a.summary)"); range = "$($v.vulnerable_version_range)"; fixed = $fix; day = $day; from = 'github' }
                }
            }
            $from += 'github'
        } catch {}
        try {
            $r = $atNpm.Result; if (-not $r.IsSuccessStatusCode) { throw "npm: $($r.StatusCode)" }
            foreach ($p in @(($r.Content.ReadAsStringAsync().Result | ConvertFrom-Json).PSObject.Properties)) {
                foreach ($a in @($p.Value | Where-Object { $_ })) {
                    $g = & $id "$($a.url)"; if (-not $g -or -not $ask.Contains($p.Name) -or $new["$g $($p.Name)"]) { continue }
                    $fix = $(if ("$($a.vulnerable_versions)" -match '<\s*(\d+\.\d+[0-9A-Za-z.\-]*)\s*$') { $Matches[1] } else { '' })
                    $new["$g $($p.Name)"] = [pscustomobject]@{ id = $g; package = $p.Name; severity = (& $level "$($a.severity)"); title = (& $clean "$($a.title)"); range = "$($a.vulnerable_versions)"; fixed = $fix; day = ''; from = 'npm' }
                }
            }
            $from += 'npm'
        } catch {}
        if ($atNode) {
            try {
                $me = [version]$Node
                $best = @((& $json $atNode) | Where-Object { $_.security -eq $true -and "$($_.version)" -match "^v$($me.Major)\.\d+\.\d+$" } | ForEach-Object { [pscustomobject]@{ V = [version]"$($_.version)".Substring(1); Day = "$($_.date)" } } | Where-Object { $_.V -gt $me } | Sort-Object V)[-1]
                $nodeInfo = [pscustomobject]@{ version = $Node; fixedIn = $(if ($best) { "$($best.V)" } else { '' }); day = $(if ($best) { $best.Day } else { '' }) }
            } catch {}
        }
    } catch {} finally { if ($web) { $web.Dispose() } }
    if (-not $from) { return $old }
    # What the list that didn't answer said before still holds.
    if ($old) { foreach ($x in @($old.list | Where-Object { $_ })) { if ($x.from -notin $from -and $ask.Contains("$($x.package)") -and -not $new["$($x.id) $($x.package)"]) { $new["$($x.id) $($x.package)"] = $x } } }
    $info = [pscustomobject]@{ at = (Get-Date).ToString('s'); asked = $want; from = $from; list = @($new.Values | Sort-Object day, id -Descending); node = $nodeInfo }
    $f = "$env:USERPROFILE\.openclaw\upgrade-tool-security.json"; $part = "$f.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try { [IO.File]::WriteAllText($part, (ConvertTo-Json $info -Depth 5)); Move-Item -LiteralPath $part -Destination $f -Force -ErrorAction Stop } catch { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
    $info
}
# The known holes that a version still has, the worst first.
function Get-Holes($Info, [string]$Version, [string]$Package = 'openclaw') {
    if (-not $Info) { return }
    $rank = 'critical', 'high', 'medium', 'low'
    @($Info.list | Where-Object { $_ -and "$($_.package)" -eq $Package -and (Test-HoleRange "$($_.range)" $Version) } | Sort-Object @{ e = { $i = [array]::IndexOf($rank, "$($_.severity)"); if ($i -lt 0) { 9 } else { $i } } }, @{ e = { "$($_.day)" }; Descending = $true }, @{ e = { "$($_.id)" } })
}
# All of them on this PC: OpenClaw's own, and its plugins'.
function Get-OpenHoles($Info, [string]$Installed) {
    foreach ($p in @([pscustomobject]@{ Package = 'openclaw'; Version = $Installed }) + @(Get-PluginPackages)) {
        $in = "$(if ($p.Package -eq 'openclaw') { 'OpenClaw' } else { $p.Package }) $($p.Version)"
        foreach ($h in @(Get-Holes $Info $p.Version $p.Package)) { $h | Select-Object id, package, severity, title, fixed, day, @{ n = 'in'; e = { $in } } }
    }
}
# "3 known security holes (1 high, 2 medium)"
function Format-Holes($Holes) {
    $h = @($Holes | Where-Object { $_ }); $kinds = @(foreach ($s in 'critical', 'high', 'medium', 'low', 'unrated') { $n = @($h | Where-Object { "$($_.severity)" -eq $s }).Count; if ($n) { [pscustomobject]@{ N = $n; S = $s } } })
    "$($h.Count) known security hole$(if ($h.Count -ne 1) { 's' }) ($(if ($h.Count -eq 1) { $kinds[0].S } else { @($kinds | ForEach-Object { "$($_.N) $($_.S)" }) -join ', ' }))"
}
# Which of OpenClaw's releases this PC goes with: the newest ones, or the line that is some weeks behind and only still
# gets fixes ('extended-stable'). Chosen in this tool's Settings, or else OpenClaw's own setting. Read as text: the
# file holds secrets, and may have comments, which PowerShell's reader refuses.
function Get-ReleaseLine([switch]$OpenClaws) {
    $p = ''; if (-not $OpenClaws) { try { $p = "$(([IO.File]::ReadAllText("$env:USERPROFILE\.openclaw\upgrade-tool-watchdog.json") | ConvertFrom-Json).releases)" } catch {} }
    if (-not $p) { try { if ([IO.File]::ReadAllText("$env:USERPROFILE\.openclaw\openclaw.json") -match '(?m)["'']?\bupdate["'']?\s*:\s*\{(?:[^{}]|\{[^{}]*\})*?["'']?\bchannel["'']?\s*:\s*["'']extended-stable["'']') { $p = 'extended-stable' } } catch {} }
    if ($p -eq 'extended-stable') { $p } else { 'latest' }
}
'@
. ([scriptblock]::Create($securitySrc))

# Which chat channels (Discord, Telegram, ...) are connected, as the gateway itself records it. A gateway
# that answers can still have a dead channel, and an upgrade is when that happens. Reading it changes
# nothing and shows no secrets, but OpenClaw's command takes 5-15 seconds: start it early, read it later.
$channelSrc = @'
function Start-ChannelStatus([int]$Port = 18789, [string]$Ask = 'channels status') {
    $c = New-Object System.Net.Sockets.TcpClient
    try { $a = $c.BeginConnect('127.0.0.1', $Port, $null, $null); if (-not ($a.AsyncWaitHandle.WaitOne(1000) -and $c.Connected)) { return $null } } catch { return $null } finally { $c.Close() }
    $psi = New-Object System.Diagnostics.ProcessStartInfo 'cmd.exe', "/d /c openclaw $Ask --json 2>nul"
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    try { $p = [System.Diagnostics.Process]::Start($psi); [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync() } } catch { $null }
}
# Accounts: the channel accounts that are switched on. $null if the gateway couldn't say (down, starting).
function ConvertFrom-ChannelStatus([string]$Text) {
    try { $j = $Text.Substring($Text.IndexOf('{')) | ConvertFrom-Json } catch { return $null }
    if ($j.gatewayReachable -eq $false -or $j.configOnly -or -not $j.channelAccounts) { return $null }
    $all = @(foreach ($p in $j.channelAccounts.PSObject.Properties) {
        $label = "$($j.channelLabels.($p.Name))"; if (-not $label) { $label = $p.Name }
        $on = @(@($p.Value) | Where-Object { $_ -and $_.enabled -ne $false -and $_.configured -ne $false })
        foreach ($a in $on) {
            $ok = $a.running -eq $true -and $a.connected -ne $false -and "$($a.lifecycle)" -notin 'blocked', 'stopped'
            $why = ConvertTo-ShortReason "$($a.lastError)"
            if (-not $why) { $why = $(if ($a.running -ne $true) { "it isn't running" } else { 'no connection' }) }
            [pscustomobject]@{ Id = "$($p.Name)/$($a.accountId)"; Name = $label + $(if ($on.Count -gt 1) { " ($($a.accountId))" }); Ok = $ok; Busy = $a.busy -eq $true; Why = $(if ($ok) { '' } else { $why }) }
        }
    })
    [pscustomobject]@{ Accounts = $all }
}
function Read-StatusText($Run, [int]$MaxSec = 60) {
    if (-not $Run) { return '' }
    $done = $false; try { $done = $Run.Out.Wait($MaxSec * 1000) } catch {}
    if (-not $done) { try { & taskkill.exe /T /F /PID $Run.P.Id 2>$null | Out-Null } catch {}; return '' }
    $Run.Out.Result
}
function Complete-ChannelStatus($Run, [int]$MaxSec = 60) { ConvertFrom-ChannelStatus (Read-StatusText $Run $MaxSec) }
# What can be shown of an error: an address can hold a bot's token (Telegram's do), and so can any long word.
function ConvertTo-ShortReason([string]$Text) {
    $t = "$(@($Text -split "`r?`n" | Where-Object { $_.Trim() })[0])".Trim() -replace '\w+://\S+', '(address)' -replace '[\w.:~+/=-]{24,}', '(...)'
    if ($t.Length -gt 160) { $t.Substring(0, 157) + '...' } else { $t }
}
# OpenClaw's own scheduled jobs, from 'openclaw cron list --all'. Trouble is '' for a job that's fine, and otherwise
# what to say after its name. Failing once is no trouble: OpenClaw tries again by itself. $null = it couldn't say.
function ConvertFrom-JobList([string]$Text) {
    try { $j = $Text.Substring($Text.IndexOf('{')) | ConvertFrom-Json } catch { return $null }
    if (-not $j.PSObject.Properties['jobs']) { return $null }
    $all = @(foreach ($x in @($j.jobs | Where-Object { $_ })) {
        $s = $x.state; $n = [int]$s.consecutiveErrors; $why = ConvertTo-ShortReason "$($s.lastError)"; $say = ''
        if ($x.enabled -eq $false) {
            if (-not $s.autoDisabled) { continue }   # switched off by the user, or a one-time job that's done
            $say = "was switched off by OpenClaw$(if ("$($s.autoDisabled.reason)" -eq 'schedule-errors') { ", because it can't work out when to run it" } else { ' after too many errors' })"
        } elseif ($x.reauthorizationRequired -eq $true) { $say = 'has to be allowed again before it can run' }
        elseif ($n -ge 2) { $say = "has failed $n times in a row" }
        [pscustomobject]@{ Id = "$($x.id)"; Name = @(@("$($x.displayName)", "$($x.name)", "$($x.id)") | Where-Object { $_ })[0]; Running = "$($x.status)" -eq 'running'
                           Kind = ($say -replace '\d+', '#'); Trouble = $(if ($say) { $say + $(if ($why) { ": $($why.TrimEnd('.'))" }) } else { '' }) }
    })
    [pscustomobject]@{ Jobs = $all }
}
# "Discord", "Discord and Telegram", "Discord, Slack and Telegram"
function Join-Names([string[]]$Names) { $n = @($Names | Where-Object { $_ }); $(if ($n.Count -lt 2) { "$n" } else { "$($n[0..($n.Count - 2)] -join ', ') and $($n[-1])" }) }
# From a job, for the check after it: which channels are connected before anything is stopped.
function Write-ChannelsBefore($Now) {
    if (-not $Now) { return }
    $on = @($Now.Accounts | Where-Object { $_.Ok })
    if ($on) { "Connected now: $(Join-Names $on.Name). Once the gateway has settled afterwards, this is checked again." }
    foreach ($a in @($Now.Accounts | Where-Object { -not $_.Ok })) { "Not connected, already before this run: $($a.Name) ($($a.Why))" }
    "__CHANNELS__:$(ConvertTo-Json -InputObject @($on | Select-Object Id, Name, Ok) -Compress)"
}
# What was connected in $Before and isn't now.
function Get-LostChannels($Before, $Now) { foreach ($b in @($Before | Where-Object { $_.Ok })) { $a = @($Now.Accounts | Where-Object { $_.Id -eq $b.Id })[0]; if (-not $a -or -not $a.Ok) { [pscustomobject]@{ Name = $b.Name; Why = $(if ($a) { $a.Why } else { "OpenClaw doesn't list it any more" }) } } } }
'@
. ([scriptblock]::Create($channelSrc))

# --- Version check on load ---------------------------------------------------------------
# The whole body is wrapped in one try/catch: an exception thrown inside a WinForms event
# handler is NOT caught by the outer try/catch around Application.Run (that only guards
# synchronous code on the same call stack) -- confirmed live, the process vanished entirely
# right after "Shown event fired" with no further log line at all, consistent with an unhandled
# exception in this handler taking down the whole process via .NET's default UI-thread
# unhandled-exception policy. Every event handler in this script needs this same guard; a crash
# here must never again disappear with zero trace.
# Is OpenClaw on this PC? State: 'here' (this tool can work with it), 'elsewhere' (one that it can't look after, Why
# says which) or 'none'. Gone: there are signs of one, but its program files are missing. Data: it has been set up.
# Also brings this program's own PATH up to date: started before Node.js or OpenClaw was installed, it doesn't know
# their folders yet.
$openClawFindSrc = @'
function Update-OwnPath {
    $have = @($env:PATH -split ';' | ForEach-Object { $_.Trim().TrimEnd('\') } | Where-Object { $_ })
    foreach ($scope in 'Machine', 'User') {
        foreach ($d in @("$([Environment]::GetEnvironmentVariable('Path', $scope))" -split ';' | ForEach-Object { $_.Trim().TrimEnd('\') } | Where-Object { $_ })) {
            if ($have -notcontains $d) { $env:PATH = "$($env:PATH.TrimEnd(';'));$d"; $have += $d }
        }
    }
}
function Find-OpenClaw {
    Update-OwnPath
    $r = [pscustomobject]@{ State = 'none'; Version = ''; Path = ''; Why = ''; Gone = $false; Data = $false }
    $oc = Join-Path $env:USERPROFILE '.openclaw'; $npm = Join-Path $env:APPDATA 'npm'
    $ver = { param($Dir) try { "$((Get-Content -LiteralPath "$Dir\package.json" -Raw -ErrorAction Stop | ConvertFrom-Json).version)" } catch { '' } }
    $whole = { param($Dir) (Test-Path -LiteralPath "$Dir\openclaw.mjs") -and (& $ver $Dir) }
    $r.Data = [bool]((Test-Path -LiteralPath "$oc\openclaw.json") -or $env:OPENCLAW_CONFIG_PATH -or $env:OPENCLAW_STATE_DIR)
    $cmd = @(Get-Command openclaw.cmd, openclaw.exe, openclaw.bat -CommandType Application -ErrorAction SilentlyContinue)[0]
    if ($cmd) {
        # npm's launcher (and pnpm's) says where the program is. One that says nothing is taken at its word.
        $at = Split-Path $cmd.Source; $text = ''
        if ($cmd.Source -notlike '*.exe') { try { $text = [IO.File]::ReadAllText($cmd.Source) } catch {} }
        $m = [regex]::Match($text, '(?:%~dp0|%dp0%)\\?([^"\r\n]*?node_modules\\openclaw)\\', 'IgnoreCase')
        $dir = $(if ($m.Success) { [IO.Path]::GetFullPath((Join-Path $at $m.Groups[1].Value)) } else { '' })
        if (-not $dir -or (& $whole $dir) -or (Test-Path -LiteralPath "$dir\.openclaw-launcher")) {
            $r.State = 'here'; $r.Path = $cmd.Source; $r.Version = & $ver $(if ($dir) { $dir } else { "$npm\node_modules\openclaw" }); return $r
        }
        $r.Gone = $true
    } elseif ((& $whole "$npm\node_modules\openclaw") -and (Test-Path -LiteralPath "$npm\openclaw.cmd")) {
        $env:PATH = "$($env:PATH.TrimEnd(';'));$npm"
        $r.State = 'here'; $r.Path = "$npm\openclaw.cmd"; $r.Version = & $ver "$npm\node_modules\openclaw"; return $r
    }
    # Another kind of OpenClaw: a second one next to it would want the same port and the same data.
    $runs = ''
    try { $m = [regex]::Match([IO.File]::ReadAllText("$oc\gateway.cmd"), '([A-Za-z]:\\[^"\r\n]*?\\node_modules\\openclaw)\\', 'IgnoreCase'); if ($m.Success) { $runs = $m.Groups[1].Value } } catch {}
    if ($runs -and (& $whole $runs)) { $r.State = 'elsewhere'; $r.Path = $runs; $r.Why = "OpenClaw's gateway runs from $runs, a copy without an openclaw command. This tool only looks after an OpenClaw that was installed with npm install -g." }
    elseif (Test-Path -LiteralPath "$oc\bin\openclaw.cmd") { $r.State = 'elsewhere'; $r.Path = "$oc\bin\openclaw.cmd"; $r.Why = "OpenClaw's desktop app has put its own OpenClaw on this PC ($oc\bin), and keeps it up to date itself." }
    else {
        $d = @(Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue | ForEach-Object { "$($_.GetValue('DistributionName'))" } | Where-Object { $_ -match 'openclaw' })[0]
        if ($d) { $r.State = 'elsewhere'; $r.Why = "OpenClaw's Windows app has set up a gateway inside WSL (its '$d' Linux), and looks after it itself." }
        elseif (Test-GatewayPort) {
            $p = $null; try { $p = Get-Process -Id (Get-GatewayListener) -ErrorAction Stop } catch {}
            $r.State = 'elsewhere'; $r.Why = $(if ($p.ProcessName -match '^wsl') { "An OpenClaw inside WSL (Linux on Windows) already answers on port 18789." } else { "Something already answers on port 18789, OpenClaw's own$(if ($p) { ": the program $($p.ProcessName)" }). That can be OpenClaw's Windows app, for example." }) + " Two gateways can't share a port."
        } elseif ($runs) { $r.Gone = $true }
    }
    $r
}
'@

# Version checks run off the UI thread: done inline they froze the freshly opened window for
# ~3s on every launch (openclaw --version plus npm view, back to back). Both commands start at
# once here, so the wait is the slower of the two rather than their sum.
$versionScriptText = $openClawProcSrc + $openClawFindSrc + $securitySrc + @'

function Start-Cmd([string]$cmdLine) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c $cmdLine"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $started = Get-Date
    $p.Start() | Out-Null
    [PSCustomObject]@{ P = $p; Started = $started; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
function Finish-Cmd($c, [datetime]$deadline) {
    $ms = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
    if (-not $c.P.WaitForExit($ms)) {
        $null = Stop-ProcessTreeSince $c.P.Id $c.Started
        try { Start-Process taskkill -ArgumentList "/T","/F","/PID",$c.P.Id -NoNewWindow -ErrorAction SilentlyContinue } catch {}
        return ""
    }
    $null = Stop-ProcessTreeSince $c.P.Id $c.Started
    return $c.Out.GetAwaiter().GetResult().Trim()
}
$f = Find-OpenClaw; "__FOUND__:" + (ConvertTo-Json -InputObject $f -Compress)
if ($f.State -ne 'here') {
    "__CUR__:"; $v = ''
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12; $v = "$((Invoke-RestMethod -Uri 'https://registry.npmjs.org/openclaw/latest' -TimeoutSec 20 -UseBasicParsing).version)" } catch {}
    "__LATEST__:$v"; return
}
$deadline = (Get-Date).AddSeconds(20)
$cur = Start-Cmd "openclaw --version"
$line = Get-ReleaseLine; "__LINE__:$line"
$latest = Start-Cmd "npm view openclaw$(if ($line -ne 'latest') { "@$line" }) version"
"__CUR__:" + (Finish-Cmd $cur $deadline)
"__LATEST__:" + (Finish-Cmd $latest $deadline)
'@

$script:versionRun = $null
$script:latestVersion = $null
$versionTimer = New-Object System.Windows.Forms.Timer
$versionTimer.Interval = 200

function Start-VersionCheck {
    if ($script:versionRun) { return }
    $lblCurrent.Text = "Current version: checking..."
    $lblLatest.Text = "Latest on npm: checking..."
    $lblLatest.ForeColor = $colorText
    $linkWhatsNew.Visible = $false
    $script:versionRun = Start-BackgroundScript -ScriptText $versionScriptText -ArgumentList @()
    $script:versionRun | Add-Member Found $false
    $versionTimer.Start()
}

function ConvertTo-PlainVersion([string]$text) {
    if ($text -match '(\d+)\.(\d+)\.(\d+)') { return [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" }
    return $null
}

# The line of releases this PC goes with (Settings): 'latest', or 'extended-stable', which only gets fixes. The second
# is some weeks behind, so whoever changes over to it can have a newer OpenClaw than its newest.
$script:releaseLine = 'latest'; $script:lineVersion = ''
function Get-LineVersion { "$($script:lineVersion)" }   # for a window's own code, which can't see this file's variables
function Get-LineName { $(if ($script:releaseLine -eq 'latest') { 'Latest on npm' } else { 'Extended-stable' }) }
function Get-UpgradeTarget { $(if ($Version -eq 'latest') { $script:releaseLine = Get-ReleaseLine; $script:releaseLine } else { $Version }) }

# Banner: when npm has something newer than what's installed, say so on the Latest line, name the
# version on the Upgrade button, and offer the release notes; otherwise confirm it's current.
function Update-UpdateBanner([string]$curText, [string]$latestText) {
    $curV = ConvertTo-PlainVersion $curText
    $latestV = ConvertTo-PlainVersion $latestText
    $script:latestVersion = $null
    if ($curV -and $latestV -and $latestV -gt $curV) {
        $script:latestVersion = "$latestV"
        $lblLatest.Text = "$(Get-LineName): $latestV  -- update available"
        $lblLatest.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
        $lblLatest.Font = New-Object System.Drawing.Font($lblLatest.Font, [System.Drawing.FontStyle]::Bold)
        $linkWhatsNew.Visible = $true
        if ($Version -eq "latest") { $btnUpgrade.Text = "&Upgrade to $latestV" }
    } elseif ($curV -and $latestV) {
        $lblLatest.Text = "$(Get-LineName): $latestV  $(if ($script:releaseLine -ne 'latest' -and $curV -gt $latestV) { '(yours is newer)' } else { "(you're up to date)" })"
        $lblLatest.ForeColor = [System.Drawing.Color]::Green
        $lblLatest.Font = New-Object System.Drawing.Font($lblLatest.Font, [System.Drawing.FontStyle]::Regular)
        $btnUpgrade.Text = "&Upgrade Now"
    }
}

# Known security holes, looked up in the background once the versions are known (or taken from what the watchdog
# found within the last 20 hours). Shown next to the new version, if that closes them, and at the Security link.
$script:secRun = $null; $script:security = $null
$secTimer = New-Object System.Windows.Forms.Timer
$secTimer.Interval = 300
$secLookupSrc = "param(`$Installed, `$Latest)`r`n" + $securitySrc + @'

$i = Update-SecurityInfo $Installed $Latest; if (-not $i) { return }
$open = @(Get-OpenHoles $i $Installed); $own = @($open | Where-Object { $_.package -eq 'openclaw' })
$still = @(Get-Holes $i $Latest | ForEach-Object { "$($_.id)" })
[pscustomobject]@{ Installed = $Installed; Latest = $Latest; Open = $open; Closes = $(if (Test-NewerVersion $Latest $Installed) { @($own | Where-Object { "$($_.id)" -notin $still }).Count } else { 0 })
                   Says = $(if ($open) { Format-Holes $open } else { '' }); Node = $(if ($i.node) { "$($i.node.fixedIn)" } else { '' }) }
'@
function Start-SecurityLookup([string]$Current, [string]$Latest) {
    $v = { param([string]$t) $(if ($t -match '\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?') { $Matches[0] } else { '' }) }; $have = & $v $Current
    if ($script:secRun -or -not $have) { return }
    $script:secRun = Start-BackgroundScript -ScriptText $secLookupSrc -ArgumentList @($have, (& $v $Latest)); $secTimer.Start()
}
function Update-SecurityLink {
    $s = $script:security; $n = $(if ($s) { @($s.Open).Count + $(if ($s.Node) { 1 } else { 0 }) } else { 0 })
    $linkSecurity.Text = $(if ($n -gt 99) { "Security (99+)" } elseif ($n) { "Security ($n)" } else { 'Security' }); $linkSecurity.Font = $(if ($n) { $fontFooterBold } else { $linkAbout.Font })
    $linkSecurity.LinkColor = $(if ($n) { [System.Drawing.Color]::FromArgb(255, 200, 100, 0) } else { $linkAbout.LinkColor })
    $say = @($(if ($s -and $s.Says) { "OpenClaw here has $($s.Says)." }), $(if ($s -and $s.Node) { "Node.js $($s.Node) closes security holes that yours has." })) | Where-Object { $_ }
    $toolTip.SetToolTip($linkSecurity, $(if ($say) { "$($say -join ' ') Click to see what they are and what to do." } else { "Known security holes, who else can read OpenClaw's data, and what OpenClaw's own security check says." }))
    if ($s -and $s.Closes -and $script:latestVersion -and (ConvertTo-PlainVersion $s.Latest) -eq (ConvertTo-PlainVersion $script:latestVersion)) { $lblLatest.Text = "$(Get-LineName): $($script:latestVersion)  -- fixes $($s.Closes) security hole$(if ($s.Closes -ne 1) { 's' })" }
}
$secTimer.Add_Tick({
  try {
    $r = $script:secRun; if (-not $r) { $secTimer.Stop(); return }; if (-not $r.Async.IsCompleted) { return }
    $secTimer.Stop(); $script:secRun = $null
    try { $r.PS.EndInvoke($r.Async) | Out-Null } catch { Log "SECURITY LOOKUP ERROR: $($_.Exception.Message)" }
    foreach ($e in $r.PS.Streams.Error) { Log "SECURITY LOOKUP ERROR: $e" }
    if ($r.Output.Count) { $script:security = $r.Output[$r.Output.Count - 1]; Log "Security: OpenClaw $($script:security.Installed): $(if ($script:security.Says) { $script:security.Says } else { 'no known holes' })$(if ($script:security.Closes) { ", $($script:security.Closes) closed by $($script:security.Latest)" })$(if ($script:security.Node) { "; Node.js $($script:security.Node) closes some" })" }
    else { Log 'Security: nothing known (offline?)' }
    $r.PS.Dispose(); Update-SecurityLink
  } catch { Log "SECURITY LOOKUP ERROR: $($_.Exception.Message)"; $script:secRun = $null }
})

# No OpenClaw yet, or one that hasn't been set up: the main button leads there instead of to an upgrade.
$script:openClaw = $null; $script:openClawMissing = $false; $script:openClawNew = $false; $script:firstRun = $false
function Set-OpenClawFound($Found) {
    $was = $script:openClawMissing -or $script:openClawNew
    $script:openClaw = $Found; $script:openClawMissing = $Found.State -ne 'here'
    $script:openClawNew = $Found.State -eq 'here' -and -not $Found.Data -and -not $script:gatewayUp
    if ($script:openClawMissing) {
        $lblCurrent.Text = $(if ($Found.State -eq 'elsewhere') { "OpenClaw: not one that this tool can look after" } elseif ($Found.Gone) { "OpenClaw's program files are missing" } else { "OpenClaw isn't installed on this PC" })
    }
    if ($script:openClawMissing -or $script:openClawNew) {
        $btnUpgrade.Text = $(if ($script:openClawMissing) { "&Install OpenClaw..." } else { "Set &Up OpenClaw..." })
        $toolTip.SetToolTip($btnUpgrade, "Node.js if it's needed, OpenClaw from npm, then OpenClaw's own setup. Nothing is changed before you click Install in the window that opens.")
        Log "OpenClaw: $($Found.State)$(if ($Found.Gone) { ', program files missing' })$(if ($script:openClawNew) { ', not set up yet' }) $($Found.Why)"
    } elseif ($was) { $btnUpgrade.Text = "&Upgrade Now"; $toolTip.SetToolTip($btnUpgrade, $upgradeTip) }
    if (-not $script:bgRun) { Enable-ActionButtons }
    if ($script:openClawMissing) { Set-LockRow $false }
    Update-GatewayStatus
    if ($script:firstRun) { Start-FirstRun }
}
# First launch: Quick setup (which offers the tour), or first of all OpenClaw itself.
function Start-FirstRun {
    $script:firstRun = $false
    [void]$form.BeginInvoke([Action]{
        try { if ($script:openClawMissing -or $script:openClawNew) { Show-InstallOpenClaw } else { Show-QuickSetup } } catch { Log "QUICK SETUP ERROR: $($_.Exception.Message)" }
    })
}

$versionTimer.Add_Tick({
  try {
    if (-not $script:versionRun) { return }
    # Where OpenClaw is comes first, long before the two commands have answered.
    if (-not $script:versionRun.Found) {
        # One by one: a pipe from the output of a script that still runs waits until it's done, and the window with it.
        $s = ''; $o = $script:versionRun.Output; for ($i = 0; $i -lt $o.Count -and -not $s; $i++) { if ("$($o[$i])" -like '__FOUND__:*') { $s = "$($o[$i])" } }
        if ($s) { $script:versionRun.Found = $true; Set-OpenClawFound ($s.Substring(10) | ConvertFrom-Json) }
    }
    if (-not $script:versionRun.Async.IsCompleted) { return }
    $versionTimer.Stop()
    try { $script:versionRun.PS.EndInvoke($script:versionRun.Async) | Out-Null } catch {}
    $cur = ""; $latest = ""
    foreach ($o in $script:versionRun.Output) {
        $s = "$o"
        if ($s -like "__CUR__:*") { $cur = $s.Substring(8) }
        elseif ($s -like "__LATEST__:*") { $latest = $s.Substring(11) }
        elseif ($s -like "__LINE__:*") { $script:releaseLine = $s.Substring(9) }
    }
    $script:versionRun.PS.Dispose()
    $script:versionRun = $null
    Log "STEP: version check returned: current=[$cur] latest=[$latest]"
    # A command that didn't answer in time (a busy PC): the program's own files say which version it is.
    if (-not $cur -and $script:openClaw -and $script:openClaw.State -eq 'here' -and $script:openClaw.Version) { $cur = "OpenClaw $($script:openClaw.Version)" }
    if (-not $script:openClawMissing) { $lblCurrent.Text = $(if ($cur) { "Current version: $cur" } else { "Current version: (could not detect -- is openclaw on PATH?)" }) }
    $script:lineVersion = $latest
    $lblLatest.Text = $(if ($latest) { "$(Get-LineName): $latest" } else { "$(Get-LineName): (could not check -- offline?)" })
    if (-not $script:openClawMissing -and -not $script:openClawNew) { Update-UpdateBanner $cur $latest; Start-SecurityLookup $cur $latest }
    if ($script:firstRun) { Start-FirstRun }
    if ($script:latestVersion) { Send-UpdateNotice 'openclaw' $script:latestVersion (ConvertTo-PlainVersion $cur) }
  } catch {
    Log "VERSION CHECK ERROR: $($_.Exception.Message)"
    $script:versionRun = $null
  }
})

# --- Tray icon -------------------------------------------------------------------------------
# In tray mode (default) the icon is always there: the app icon with a status dot (green up, red
# down, orange blocked / watchdog off), a right-click menu of quick actions, and closing the
# window just hides it. While the window is hidden or in the background, a notification says when
# the gateway goes down, gets blocked, or comes back. With tray mode off, the icon only appears
# briefly for "job finished" notifications, as before.
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$notifyIcon.Text = "Unofficial Upgrade Tool for OpenClaw"
$baseIcon = $(if ($form.Icon) { $form.Icon } else { [System.Drawing.SystemIcons]::Application })
$notifyIcon.Icon = $baseIcon
$script:trayIcons = @{}
$script:trayState = $null
$script:trayHintShown = [bool]$script:trayHintShown

# app.ico's frames are all PNG-compressed, which .NET Framework's Icon class can't decode -- it
# renders them as random noise (Windows' own drawing, e.g. the title bar, is fine). So read the
# frame straight out of the .ico file: the smallest one at least $size px, loaded as an image.
function Get-IconFrameBitmap([string]$path, [int]$size) {
    try {
        $b = [System.IO.File]::ReadAllBytes($path)
        $count = [BitConverter]::ToUInt16($b, 4)
        $best = $null
        for ($i = 0; $i -lt $count; $i++) {
            $e = 6 + 16 * $i
            $w = $(if ($b[$e] -eq 0) { 256 } else { [int]$b[$e] })
            $len = [BitConverter]::ToInt32($b, $e + 8); $off = [BitConverter]::ToInt32($b, $e + 12)
            $isPng = ($b[$off] -eq 0x89 -and $b[$off + 1] -eq 0x50)
            if ($isPng -and $w -ge $size -and (-not $best -or $w -lt $best.W)) { $best = @{ W = $w; Off = $off; Len = $len } }
        }
        if ($best) {
            # Copied into a standalone Bitmap: one read from a stream needs that stream kept alive.
            $ms = New-Object System.IO.MemoryStream($b, $best.Off, $best.Len)
            $img = [System.Drawing.Image]::FromStream($ms)
            $copy = New-Object System.Drawing.Bitmap($img)
            $img.Dispose(); $ms.Dispose()
            return $copy
        }
    } catch { Log "ICON FRAME ERROR: $($_.Exception.Message)" }
    $null
}
$script:trayBaseBitmap = $(if (Test-Path "$PSScriptRoot\app.ico") { Get-IconFrameBitmap "$PSScriptRoot\app.ico" 32 })

# The app icon with a colored dot in the corner, built once per color (GetHicon handles aren't
# freed by Icon.FromHandle, so they're cached rather than rebuilt every 10s).
function Get-TrayIcon([string]$state) {
    if ($script:trayIcons.ContainsKey($state)) { return $script:trayIcons[$state] }
    $color = switch ($state) {
        'up'      { [System.Drawing.Color]::FromArgb(255, 34, 160, 70) }
        'down'    { [System.Drawing.Color]::FromArgb(255, 210, 40, 40) }
        default   { [System.Drawing.Color]::FromArgb(255, 235, 140, 0) }
    }
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.InterpolationMode = 'HighQualityBicubic'
    if ($script:trayBaseBitmap) { $g.DrawImage($script:trayBaseBitmap, 0, 0, 32, 32) }
    else { $g.DrawIcon((New-Object System.Drawing.Icon($baseIcon, 32, 32)), (New-Object System.Drawing.Rectangle(0, 0, 32, 32))) }
    $g.FillEllipse([System.Drawing.Brushes]::White, 15, 15, 17, 17)
    $brush = New-Object System.Drawing.SolidBrush($color)
    $g.FillEllipse($brush, 17, 17, 13, 13)
    $brush.Dispose(); $g.Dispose()
    $icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    $script:trayIcons[$state] = $icon
    $icon
}

function Test-WindowInFront { $form.Visible -and [System.Windows.Forms.Form]::ActiveForm -eq $form }

function Show-TrayBalloon([string]$title, [string]$text, [System.Windows.Forms.ToolTipIcon]$icon) {
    try {
        $script:balloonAction = $null
        $notifyIcon.Visible = $true
        $notifyIcon.ShowBalloonTip(8000, $title, $text, $icon)
    } catch { Log "NOTIFY ERROR: $($_.Exception.Message)" }
}

# --- New-version notifications ----------------------------------------------------------------
# The version checks run at startup and then every few hours while the tool sits in the tray.
# Each new OpenClaw or tool release is announced once. The watchdog also announces new OpenClaw
# releases (as a Windows toast, every 12 hours), so both share watchdog-state.json's
# lastNotifiedVersion: whichever notices first tells you, and the other stays quiet.
$watchdogStateFile = Join-Path $env:USERPROFILE '.openclaw\watchdog-state.json'
$script:balloonAction = $null

function Get-WatchdogNotifiedVersion {
    try {
        if (-not (Test-Path $watchdogStateFile)) { return '' }
        $s = Get-Content $watchdogStateFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($s.PSObject.Properties['lastNotifiedVersion']) { return "$($s.lastNotifiedVersion)" }
    } catch {}
    return ''
}

# Takes the watchdog's own mutex so a watchdog run can't read and rewrite the file in between.
function Set-WatchdogNotifiedVersion([string]$ver) {
    if (-not (Test-Path $watchdogStateFile)) { return }
    $m = $null; $owned = $false
    try {
        $m = New-Object System.Threading.Mutex($false, 'Global\OpenClawGatewayWatchdog')
        try { $owned = $m.WaitOne(3000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { Log "Update notice: watchdog busy, its state not updated"; return }
        $s = Get-Content $watchdogStateFile -Raw -ErrorAction Stop | ConvertFrom-Json
        $s | Add-Member -NotePropertyName 'lastNotifiedVersion' -NotePropertyValue $ver -Force
        $s | ConvertTo-Json -Depth 5 | Set-Content -Path $watchdogStateFile
    } catch { Log "Update notice: could not update watchdog state: $($_.Exception.Message)" }
    finally { if ($owned) { try { $m.ReleaseMutex() } catch {} }; if ($m) { $m.Dispose() } }
}

# $kind: 'openclaw' or 'tool'. Called whenever a check finds a newer version than installed.
function Send-UpdateNotice([string]$kind, [string]$latest, [string]$installed) {
    try {
        $seen = $(if ($kind -eq 'openclaw') { $script:notifiedOpenClaw } else { $script:notifiedTool })
        if ($seen -eq $latest) { return }
        $already = ($kind -eq 'openclaw' -and (Get-WatchdogNotifiedVersion) -eq $latest)
        if ($already) {
            Log "Update notice: OpenClaw $latest already announced by the watchdog"
        } elseif (Test-WindowInFront) {
            # The window's own banner / orange link is already showing it.
            Log "Update notice: $kind $latest shown in the open window"
        } elseif ($script:updateNotify) {
            if ($kind -eq 'openclaw') {
                Show-TrayBalloon "OpenClaw $latest is out" "You have $installed. Click to open the upgrade tool, check what's new and upgrade." ([System.Windows.Forms.ToolTipIcon]::Info)
                $script:balloonAction = 'openclaw-update'
            } else {
                Show-TrayBalloon "Upgrade Tool for OpenClaw v$latest is out" "You have v$installed. Click to download and install it." ([System.Windows.Forms.ToolTipIcon]::Info)
                $script:balloonAction = 'tool-update'
            }
            Log "Update notice: notified about $kind $latest"
        } else {
            return   # notifications off: leave it unannounced in case they're turned back on
        }
        if ($kind -eq 'openclaw') {
            $script:notifiedOpenClaw = $latest
            if (-not $already) { Set-WatchdogNotifiedVersion $latest }
        } else { $script:notifiedTool = $latest }
        Save-Prefs
    } catch { Log "UPDATE NOTICE ERROR: $($_.Exception.Message)" }
}

# Re-check every 3 hours while running (window hidden or not); skipped while a job is running.
$updatePollTimer = New-Object System.Windows.Forms.Timer
$updatePollTimer.Interval = 3 * 60 * 60 * 1000
$updatePollTimer.Add_Tick({
    try {
        if ($script:bgRun) { Log "Update poll: skipped, a job is running"; return }
        Log "Update poll: checking for new versions"
        Start-VersionCheck
        Start-ToolUpdateCheck 'poll'
    } catch { Log "UPDATE POLL ERROR: $($_.Exception.Message)" }
})

# Called from Update-GatewayStatus and Show-LockHolder. States: up, down, blocked, watchdog-off.
function Update-TrayStatus {
    try {
        $h = $script:lockHolder
        $state = $(if ($script:gatewayUp) { $(if ($script:watchdogDisabled) { 'watchdog-off' } elseif ($script:struggling) { 'struggling' } else { 'up' }) }
                   elseif ($h -and $h.State -eq 'blocker') { 'blocked' } else { 'down' })
        $tip = switch ($state) {
            'up'           { "OpenClaw gateway: up" }
            'watchdog-off' { "OpenClaw gateway: up (watchdog OFF)" }
            'struggling'   { "OpenClaw gateway: up but struggling ($($script:struggling.Sec)s frozen/10 min)" }
            'blocked'      { "OpenClaw gateway: BLOCKED by openclaw $($h.Kind)" }
            default        { $(if ($script:openClawMissing -or $script:openClawNew) { "OpenClaw isn't $(if ($script:openClawNew) { 'set up' } else { 'installed' }) yet" } else { "OpenClaw gateway: DOWN" }) }
        }
        if ($script:bgRun) { $tip = "OpenClaw: job running -- $($lblStatus.Text)" }
        $notifyIcon.Text = $(if ($tip.Length -gt 63) { $tip.Substring(0, 60) + "..." } else { $tip })
        $notifyIcon.Icon = Get-TrayIcon $state
        $prev = $script:trayState
        $script:trayState = $state
        if ($script:trayMode) { $notifyIcon.Visible = $true }
        # Only on a real change, never on the first reading, never while a job is running (jobs
        # take the gateway down on purpose), and only when the window isn't what you're looking at.
        if ($prev -and $prev -ne $state -and -not $script:bgRun -and -not (Test-WindowInFront)) {
            $warn = [System.Windows.Forms.ToolTipIcon]::Warning
            switch ($state) {
                'down'    { if ($prev -in 'up', 'watchdog-off', 'struggling') { Show-TrayBalloon "OpenClaw gateway is down" "It stopped answering on port 18789. The watchdog restarts it after 8 minutes; click to open the tool." $warn } }
                'blocked' { Show-TrayBalloon "OpenClaw gateway is blocked" "openclaw $($h.Kind) (PID $($h.Pid))$(if ($h.Launcher) { " from $($h.Launcher)" }) holds the gateway lock. Click to open the tool and stop it." $warn }
                'up'      { if ($prev -in 'down', 'blocked') { Show-TrayBalloon "OpenClaw gateway is back up" "Listening on port 18789 again." ([System.Windows.Forms.ToolTipIcon]::Info) } }
            }
        }
    } catch { Log "TRAY STATUS ERROR: $($_.Exception.Message)" }
}

function Show-MainWindow {
    if (-not $form.ShowInTaskbar) { $form.ShowInTaskbar = $true }
    if ($form.Opacity -lt 1) { $form.Opacity = 1 }
    if (-not $form.Visible) { $form.Show() }
    if ($form.WindowState -eq "Minimized") { $form.WindowState = "Normal" }
    $form.Activate()
}

function Exit-Tool {
    if ($script:bgRun) {
        $a = [System.Windows.Forms.MessageBox]::Show(
            "A job is still running ($($lblStatus.Text)).`n`nIt runs inside this tool, so exiting now stops it partway -- for an upgrade that can leave OpenClaw half-installed or the gateway stopped.`n`nExit anyway?",
            "Exit Upgrade Tool for OpenClaw?", "YesNo", "Warning")
        if ($a -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    $script:reallyExit = $true
    $form.Close()
}

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $trayMenu.Items.Add("Open Upgrade Tool for OpenClaw")
$miOpen.Font = New-Object System.Drawing.Font($miOpen.Font, [System.Drawing.FontStyle]::Bold)
$miOpen.Add_Click({ Show-MainWindow })
[void]$trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miPortal = $trayMenu.Items.Add("Open Portal")
$miPortal.Add_Click({ try { $btnOpenPortal.PerformClick() } catch { Log "TRAY PORTAL ERROR: $($_.Exception.Message)" } })
$miRestart = $trayMenu.Items.Add("Restart Gateway")
$miRestart.Add_Click({ try { Show-MainWindow; $btnRestartGateway.PerformClick() } catch { Log "TRAY RESTART ERROR: $($_.Exception.Message)" } })
$miUnblock = $trayMenu.Items.Add("Stop lock holder and start gateway...")
$miUnblock.Add_Click({ try { $btnStopLockHolder.PerformClick() } catch { Log "TRAY UNBLOCK ERROR: $($_.Exception.Message)" } })
$miUptime = $trayMenu.Items.Add("Uptime history")
$miUptime.Add_Click({ try { Show-UptimeHistory; Update-UptimeLink } catch { Log "TRAY UPTIME ERROR: $($_.Exception.Message)" } })
$miCheckUpdates = $trayMenu.Items.Add("Check for updates now")
$miCheckUpdates.Add_Click({
    try {
        Show-MainWindow
        if ($script:bgRun) { return }
        Start-VersionCheck
        Start-ToolUpdateCheck 'manual'
    } catch { Log "TRAY UPDATE CHECK ERROR: $($_.Exception.Message)" }
})
[void]$trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miUpdateNotify = New-Object System.Windows.Forms.ToolStripMenuItem("Notify me about new versions")
$miUpdateNotify.CheckOnClick = $true
$miUpdateNotify.Add_Click({ $script:updateNotify = $miUpdateNotify.Checked; Save-Prefs })
[void]$trayMenu.Items.Add($miUpdateNotify)
$miTrayMode = New-Object System.Windows.Forms.ToolStripMenuItem("Keep running in the tray when closed")
$miTrayMode.CheckOnClick = $true
$miTrayMode.Add_Click({ $script:trayMode = $miTrayMode.Checked; if (-not $script:trayMode -and $form.Visible) { $notifyIcon.Visible = $false } })
[void]$trayMenu.Items.Add($miTrayMode)
$miExit = $trayMenu.Items.Add("Exit")
$miExit.Add_Click({ Exit-Tool })
$trayMenu.Add_Opening({
    $miTrayMode.Checked = $script:trayMode
    $miUpdateNotify.Checked = $script:updateNotify
    $miCheckUpdates.Enabled = -not $script:bgRun
    $miPortal.Enabled = $btnOpenPortal.Enabled
    $miRestart.Enabled = $btnRestartGateway.Enabled
    $miUnblock.Visible = ($script:lockHolder -and $script:lockHolder.State -eq 'blocker' -and -not $script:gatewayUp)
})
$notifyIcon.ContextMenuStrip = $trayMenu
$notifyIcon.Add_MouseDoubleClick({ Show-MainWindow })
$notifyIcon.Add_BalloonTipClicked({
    try {
        $action = $script:balloonAction
        $script:balloonAction = $null
        if ("$action" -like 'open:*') { Start-Process $action.Substring(5); return }
        Show-MainWindow
        if ($action -eq 'tool-restart' -and $script:newCopy) { Request-ToolRestart; return }
        if ($action -eq 'tool-update' -and $script:toolRelease -and (Test-NewerToolVersion $script:toolRelease.Tag)) { Request-ToolUpdateInstall }
    } catch { Log "BALLOON CLICK ERROR: $($_.Exception.Message)" }
})
$notifyIcon.Add_BalloonTipClosed({ if (-not $script:trayMode) { $notifyIcon.Visible = $false } })

# Closing the window: hide to the tray in tray mode; otherwise (or via Exit) really close, asking
# first if a job is running. A shutdown is held up for a job only (Set-Busy gave Windows the reason, and
# whoever sits there can still choose to shut down anyway). Windows only listens to a program with a visible
# window: from the tray, nothing holds it up, and the watchdog notices afterwards that the job was cut off.
$form.Add_FormClosing({
    param($sender, $e)
    try {
        if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::WindowsShutDown -and $script:bgRun) {
            if ($form.Visible) { $e.Cancel = $true; Log 'Windows wants to shut down: asked it to wait for the running job'; return }
            Log 'Windows shuts down in the middle of a job. The watchdog will say so when it is back.'
        }
        if ($e.CloseReason -ne [System.Windows.Forms.CloseReason]::UserClosing) { return }
        if ($script:trayMode -and -not $script:reallyExit) {
            $e.Cancel = $true
            $form.Hide()
            $notifyIcon.Visible = $true
            if (-not $script:trayHintShown) {
                $script:trayHintShown = $true
                Show-TrayBalloon "Still running in the tray" "The upgrade tool keeps watching the gateway. Right-click the icon for quick actions or Exit; untick 'Keep running in the tray' there to close normally." ([System.Windows.Forms.ToolTipIcon]::Info)
            }
            return
        }
        if ($script:bgRun -and -not $script:reallyExit) {
            $a = [System.Windows.Forms.MessageBox]::Show(
                "A job is still running ($($lblStatus.Text)).`n`nIt runs inside this tool, so closing now stops it partway -- for an upgrade that can leave OpenClaw half-installed or the gateway stopped.`n`nClose anyway?",
                "Close Upgrade Tool for OpenClaw?", "YesNo", "Warning")
            if ($a -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true }
        }
    } catch { Log "FORM CLOSING ERROR: $($_.Exception.Message)" }
})
$form.Add_FormClosed({ $notifyIcon.Visible = $false; $notifyIcon.Dispose() })

# A second launch (shortcut, launcher exe, vbs) sets the show event instead of starting a copy.
$instanceTimer = New-Object System.Windows.Forms.Timer
$instanceTimer.Interval = 400
$instanceTimer.Add_Tick({
    try {
        if ($script:showEvent -and $script:showEvent.WaitOne(0)) {
            Show-MainWindow
            # Opening the tool to get at a version that was just installed: say why it isn't there.
            Test-NewToolCopy
            if ($script:newCopy -and -not @([System.Windows.Forms.Application]::OpenForms | Where-Object { $_.Modal }).Count) { Request-ToolRestart }
        }
    } catch { Log "SHOW EVENT ERROR: $($_.Exception.Message)" }
})
$instanceTimer.Start()

# --- A newer copy of this tool on disk (v1.16.0) -------------------------------------------------
# The tool stays in the tray for days, and opening it only brings the running copy forward. So after
# its file is replaced (an installer run by hand, a copied script) the old version keeps running
# unnoticed: on this PC v1.14.0 did for two days after v1.15.0 was installed. The file is checked
# once a minute, and when the tool is opened; a changed one is offered as a restart. It's never
# loaded without a click: this process is elevated, and the file is one any program could replace.
$script:newCopy = $null          # @{ Hash; Version } once the file on disk isn't what's running
$script:newCopyStamp = ''        # time and size of the file as last looked at
$script:newCopyNoticed = ''      # hash a notification was already shown for
$script:restartAsking = $false
function Test-NewToolCopy {
    try {
        if (-not $script:ownHash) { return }
        $fi = Get-Item -LiteralPath $PSCommandPath -ErrorAction Stop
        $stamp = "$($fi.LastWriteTimeUtc.Ticks)|$($fi.Length)"
        if ($stamp -eq $script:newCopyStamp) { return }
        $hash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -eq $script:ownHash) {
            $script:newCopyStamp = $stamp
            if ($script:newCopy) { $script:newCopy = $null; $miNewCopy.Visible = $false; Set-UpdateLinkIdle }
            return
        }
        # Half-copied or broken: look again in a minute.
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$null, [ref]$errs)
        $m = Select-String -LiteralPath $PSCommandPath -Pattern '^\$toolVersion = "([\d.]+)"' | Select-Object -First 1
        if (@($errs).Count -or -not $m) { Log "New tool copy: the file on disk isn't complete yet"; return }
        $script:newCopyStamp = $stamp
        $script:newCopy = [pscustomobject]@{ Hash = $hash; Version = $m.Matches[0].Groups[1].Value }
        Log "New tool copy: v$($script:newCopy.Version) is on disk, running v$toolVersion"
        $miNewCopy.Text = "Restart to load v$($script:newCopy.Version)..."
        $miNewCopy.Visible = $true
        if (-not $script:toolUpdateRun) { Set-UpdateLinkIdle }
        if ($script:newCopyNoticed -ne $hash) {
            $script:newCopyNoticed = $hash
            if ($script:updateNotify -and -not (Test-WindowInFront)) {
                Show-TrayBalloon "Upgrade Tool for OpenClaw v$($script:newCopy.Version) is installed" "The copy in the tray is still v$toolVersion. Click to restart it." ([System.Windows.Forms.ToolTipIcon]::Info)
                $script:balloonAction = 'tool-restart'
            }
        }
    } catch { Log "NEW COPY CHECK ERROR: $($_.Exception.Message)" }
}
# Starts the tool again once this process is gone. The new one is started the way the launcher exe
# does it, so its window shows; it's elevated already, like this one, so there's no UAC prompt.
function Restart-Tool {
    $q = { param($t) "'" + ("$t" -replace "'", "''") + "'" }
    $toolArgs = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Version `"$Version`" -TaskName `"$TaskName`""
    $cmd = "Wait-Process -Id $PID -Timeout 60 -ErrorAction SilentlyContinue; if (Get-Process -Id $PID -ErrorAction SilentlyContinue) { exit 1 }; " +
           "`$i = New-Object System.Diagnostics.ProcessStartInfo 'powershell.exe', $(& $q $toolArgs); `$i.UseShellExecute = `$false; `$i.CreateNoWindow = `$true; " +
           "`$i.WorkingDirectory = $(& $q $PSScriptRoot); [void][System.Diagnostics.Process]::Start(`$i)"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmd))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    [void][System.Diagnostics.Process]::Start($psi)
    Log "Restarting to load v$($script:newCopy.Version)"
    $script:reallyExit = $true
    $form.Close()
}
function Request-ToolRestart {
    if ($script:restartAsking -or -not $script:newCopy) { return }
    $script:restartAsking = $true
    try {
        $v = $script:newCopy.Version
        $busy = $(if ($script:bgRun) { "A job is still running" } elseif ($script:health) { "The health check after the last upgrade is still running" } elseif ($script:autoRun) { "The overnight upgrade check is still running" })
        if ($busy) {
            [void][System.Windows.Forms.MessageBox]::Show("v$v of this tool is installed, but this window is still running v$toolVersion.`n`n$busy, so restart it after that: the orange link at the bottom right.", "Restart Upgrade Tool for OpenClaw", "OK", "Information")
            return
        }
        $a = [System.Windows.Forms.MessageBox]::Show("v$v of this tool is installed, but this window is still running v$toolVersion.`n`nRestart the tool now? The gateway isn't touched.", "Restart Upgrade Tool for OpenClaw", "YesNo", "Question")
        if ($a -eq [System.Windows.Forms.DialogResult]::Yes) { Restart-Tool }
    } finally { $script:restartAsking = $false }
}
$miNewCopy = New-Object System.Windows.Forms.ToolStripMenuItem("Restart to load the new version...")
$miNewCopy.Visible = $false
$miNewCopy.Add_Click({ try { Request-ToolRestart } catch { Log "TRAY NEW COPY ERROR: $($_.Exception.Message)" } })
$trayMenu.Items.Insert(1, $miNewCopy)
$newCopyTimer = New-Object System.Windows.Forms.Timer
$newCopyTimer.Interval = 60000
$newCopyTimer.Add_Tick({ Test-NewToolCopy })
$newCopyTimer.Start()

function Show-JobFinishedNotice([string]$verb, [string]$statusText, [bool]$ok) {
    if (Test-WindowInFront) { return }
    $tipIcon = $(if ($ok) { [System.Windows.Forms.ToolTipIcon]::Info } else { [System.Windows.Forms.ToolTipIcon]::Warning })
    Show-TrayBalloon "OpenClaw: $verb finished" $statusText $tipIcon
}

# =============================================================================================
# --- Phone alerts (Discord webhook) ------------------------------------------------------------
# Set up in Settings. The webhook URL is stored DPAPI-encrypted for this Windows user
# (ConvertFrom-SecureString) in ~\.openclaw\upgrade-tool-alerts.json, where the watchdog reads it
# too, so alerts work whether or not this tool is running. The URL is never logged or shown.
# The watchdog has its own copy of the sender (it must run on its own) -- keep the two in step.
$alertSrc = @'
$alertConfigFile = Join-Path $env:USERPROFILE '.openclaw\upgrade-tool-alerts.json'
function Get-AlertConfig {
    $c = $null
    try { if (Test-Path $alertConfigFile) { $c = Get-Content $alertConfigFile -Raw -ErrorAction Stop | ConvertFrom-Json } } catch {}
    $events = [ordered]@{ down = $true; recovered = $true; autofix = $true; struggling = $false; slowstart = $true; upgrades = $true; impact = $true; report = $true; issues = $true; backup = $true; disk = $true; channels = $true }
    if ($c -and $c.events) { foreach ($k in @($events.Keys)) { if ($c.events.PSObject.Properties[$k]) { $events[$k] = [bool]$c.events.$k } } }
    [pscustomobject]@{ Webhook = $(if ($c -and $c.webhook) { "$($c.webhook)" } else { '' }); Events = $events }
}
function Save-AlertConfig([string]$ProtectedWebhook, $Events) {
    [pscustomobject]@{ webhook = $ProtectedWebhook; events = [pscustomobject]$Events } | ConvertTo-Json -Depth 3 | Set-Content -Path $alertConfigFile -Encoding utf8
}
function Protect-Webhook([string]$url) { ConvertTo-SecureString $url -AsPlainText -Force | ConvertFrom-SecureString }
function Unprotect-Webhook([string]$enc) { (New-Object System.Net.NetworkCredential('', (ConvertTo-SecureString $enc))).Password }
# Returns 'sent', 'off' (no webhook, or that kind of alert is turned off) or 'failed: <reason>'.
# $Url overrides the saved webhook (Settings' Send test, before saving).
function Send-AlertNow([string]$Event, [string]$Title, [string]$Text, [string]$Url) {
    try {
        if (-not $Url) {
            $cfg = Get-AlertConfig
            if (-not $cfg.Webhook) { return 'off' }
            if ($Event -and $cfg.Events.Contains($Event) -and -not $cfg.Events[$Event]) { return 'off' }
            $Url = Unprotect-Webhook $cfg.Webhook
        }
        if ($Text.Length -gt 1800) { $Text = $Text.Substring(0, 1800) + ' ...' }
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $body = @{ username = 'Upgrade Tool for OpenClaw (unofficial)'; content = "**$Title** ($env:COMPUTERNAME)`n$Text" } | ConvertTo-Json -Compress
        $null = Invoke-RestMethod -Uri $Url -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 10
        'sent'
    } catch { "failed: $($_.Exception.Message)" }
}
'@
. ([scriptblock]::Create($alertSrc))

# Fire-and-forget from the UI: each send runs in a Runspace; finished ones are cleaned up (and
# their result logged) by the instance timer.
$script:alertRuns = New-Object System.Collections.ArrayList
function Send-Alert([string]$Event, [string]$Title, [string]$Text) {
    try {
        $r = Start-BackgroundScript -ScriptText ("param(`$e, `$t, `$x)`r`n" + $alertSrc + "`r`nSend-AlertNow `$e `$t `$x ''") -ArgumentList @($Event, $Title, $Text)
        $r | Add-Member -NotePropertyName Label -NotePropertyValue "${Event}: $Title"
        [void]$script:alertRuns.Add($r)
    } catch { Log "ALERT ERROR: $($_.Exception.Message)" }
}
function Complete-AlertRuns {
    foreach ($r in @($script:alertRuns)) {
        if (-not $r.Async.IsCompleted) { continue }
        $res = "$(@($r.Output) | Select-Object -Last 1)"
        try { $r.PS.EndInvoke($r.Async) | Out-Null } catch {}
        $r.PS.Dispose()
        [void]$script:alertRuns.Remove($r)
        if ($res -ne 'off') { Log "Alert ($($r.Label)): $res" }
    }
}
$instanceTimer.Add_Tick({ try { if ($script:alertRuns.Count) { Complete-AlertRuns } } catch {} })

# --- Health check after an upgrade or rollback -----------------------------------------------
# Real incident (2026-12-15): the upgrade to 2026.12.12 finished "OK" -- the gateway was listening
# -- then hung in "starting" ten minutes later. So a finished upgrade is followed by watching the
# gateway: it has to answer every probe for 10 minutes straight. Not answering for 6 minutes in a
# row (once 5 minutes have passed), or never managing 10 good minutes within 25, means it failed,
# and the tool offers to roll back -- or, overnight, rolls back by itself if that's switched on.
# Not answering while it's still starting is normal, though: after the upgrade to 2026.12.17 it was
# silent for 5.6 of its 17 minutes of start-up. So the clock runs from OpenClaw's own "ready" line in
# its log; until then only 15 silent minutes in a row count (the watchdog's limit for a stuck
# gateway), or a start-up well beyond this PC's slowest recent one. If the log shows no start-up
# phases at all (another OpenClaw version), the times count from the start, as before v1.18.0.
$healthyAfterMin = 10
$healthFailDownMin = 6
$healthFailDownStartMin = 15
$healthGiveUpMin = 25
$script:health = $null
$script:healthProbe = $null
$healthTimer = New-Object System.Windows.Forms.Timer
$healthTimer.Interval = 20000

function Update-HealthLabel {
    $h = $script:health
    if (-not $h) { return }
    $mins = ((Get-Date) - $h.Started).TotalMinutes
    $state = $(if ($h.Phases -and -not $h.Ready) { "still starting, which can take up to $($h.StartLimitMin) min here" }
               elseif ($h.UpSince) { "answering for $([int]((Get-Date) - $h.UpSince).TotalMinutes) of $healthyAfterMin min needed" }
               elseif ($h.DownSince) { "NOT answering for $([int]((Get-Date) - $h.DownSince).TotalMinutes) min" }
               else { "starting" })
    $lblStatus.Text = "Checking OpenClaw $($h.To) after the $($h.Kind): gateway $state ($([int]$mins) min in)."
    $lblStatus.ForeColor = $(if ($h.DownSince -and ($h.Ready -or -not $h.Phases)) { [System.Drawing.Color]::DarkOrange } else { $colorText })
}

# How long a start-up may take: half as long again as the slowest of the last 10, 25 to 60 minutes.
function Get-StartLimitMin([string]$File = (Join-Path $env:USERPROFILE '.openclaw\logs\startup-history.csv')) {
    $max = 0.0
    try { foreach ($l in @([IO.File]::ReadAllLines($File) | Select-Object -Skip 1 | Select-Object -Last 10)) { $s = [double]::Parse(($l -split ',')[1], [Globalization.CultureInfo]::InvariantCulture); if ($s -gt $max) { $max = $s } } } catch {}
    [int][math]::Min(60, [math]::Max(25, [math]::Ceiling($max * 1.5 / 60)))
}
function New-HealthState([string]$Kind, [string]$From, [string]$To, [bool]$Auto, [datetime]$Now, [int]$StartLimitMin) {
    [pscustomobject]@{ Kind = $Kind; From = $From; To = $To; Auto = $Auto; Started = $Now; UpSince = $null; DownSince = $null
                       GatewaySince = ''; Restarts = 0; Phases = $false; Ready = $false; ReadyAt = $null; StartLimitMin = $StartLimitMin; Paused = $false }
}
# After a job of this tool that restarted the gateway (Update Plugins, say): that was no failure, and
# the gateway is starting again.
function Reset-HealthState($h, [datetime]$Now) {
    $h.Started = $Now; $h.UpSince = $null; $h.DownSince = $null; $h.GatewaySince = ''; $h.Restarts = 0; $h.Ready = $false; $h.ReadyAt = $null; $h.Paused = $false
}
# One probe: $p.Ok (it answered), .GatewaySince (its process's start, '' if none), .Phases (its log
# shows start-up phases), .Ready (and the last one). Returns '', 'healthy', or why it isn't.
function Step-HealthState($h, $p, [datetime]$Now) {
    if ("$($p.GatewaySince)" -and "$($p.GatewaySince)" -ne $h.GatewaySince) {
        if ($h.GatewaySince) { $h.Restarts++ }
        $h.GatewaySince = "$($p.GatewaySince)"; $h.Ready = $false; $h.ReadyAt = $null; $h.UpSince = $null; $h.DownSince = $null
    }
    if ($p.Phases) { $h.Phases = $true }
    if ($p.Ready -and -not $h.Ready) { $h.Ready = $true; $h.ReadyAt = $Now; $h.UpSince = $null; $h.DownSince = $null }
    $starting = $h.Phases -and -not $h.Ready -and "$($p.GatewaySince)"
    $elapsed = ($Now - $h.Started).TotalMinutes
    if ($p.Ok) {
        $h.DownSince = $null
        if (-not $h.UpSince) { $h.UpSince = $Now }
        if (-not $starting -and ($Now - $h.UpSince).TotalMinutes -ge $healthyAfterMin) { return 'healthy' }
    } else {
        $h.UpSince = $null
        if (-not $h.DownSince) { $h.DownSince = $Now }
        $downFor = ($Now - $h.DownSince).TotalMinutes
        if ($downFor -ge $(if ($starting) { $healthFailDownStartMin } else { $healthFailDownMin }) -and $elapsed -ge 5) { return ("$(if ($starting) { "didn't answer" } else { 'stopped answering' }) for {0:N0} minutes" -f $downFor) }
    }
    if ($h.Restarts -ge 3) { return "restarted $($h.Restarts) times by itself" }
    if ($starting) { if (($Now - [datetime]$h.GatewaySince).TotalMinutes -ge $h.StartLimitMin) { return "still hadn't finished starting after $($h.StartLimitMin) minutes" } }
    elseif (($Now - $(if ($h.ReadyAt) { $h.ReadyAt } else { $h.Started })).TotalMinutes -ge $healthGiveUpMin) { return "didn't stay up for $healthyAfterMin minutes in a row within $healthGiveUpMin minutes" }
    ''
}
# Reads only the end of the log: it grows by megabytes during a start-up.
$healthProbeSrc = @'
param($Port, $LogDir)
$ok = $false; $since = $null; $phases = $false; $ready = $false
try { $ok = (Invoke-WebRequest -Uri "http://127.0.0.1:$Port/" -UseBasicParsing -TimeoutSec 10).StatusCode -eq 200 } catch {}
$g = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)" -match 'index\.js"?\s+gateway' } | Sort-Object CreationDate)[0]
if ($g) {
    $since = $g.CreationDate
    foreach ($f in @(Get-ChildItem -LiteralPath $LogDir -Filter 'openclaw-*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since } | Sort-Object LastWriteTime -Descending | Select-Object -First 2)) {
        try {
            $s = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
            try { [void]$s.Seek([math]::Max(0, $s.Length - 6MB), 'Begin'); $text = (New-Object IO.StreamReader $s).ReadToEnd() } finally { $s.Dispose() }
            foreach ($m in [regex]::Matches($text, '(?m)^.*"1":"startup phase: (ready )?.*$')) {
                if ($m.Value -notmatch '"date":"([^"]+)"') { continue }
                if ([datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal').ToLocalTime() -lt $since) { continue }
                $phases = $true; if ($m.Groups[1].Success) { $ready = $true }
            }
        } catch {}
    }
}
[pscustomobject]@{ Ok = $ok; GatewaySince = $(if ($since) { $since.ToString('s') } else { '' }); Phases = $phases; Ready = $ready }
'@

function Start-HealthWatch([string]$Kind, [string]$From, [string]$To, [bool]$Auto) {
    $script:health = New-HealthState $Kind $From $To $Auto (Get-Date) (Get-StartLimitMin)
    Log "Health check: watching OpenClaw $To after the $Kind (was $From, automatic=$Auto)"
    Write-RunMarker "---- Health check: once it has started, the gateway must answer for $healthyAfterMin min straight (a start-up may take $($script:health.StartLimitMin) min here) ----"
    Update-HealthLabel
    $healthTimer.Start()
}

function Stop-HealthWatch([string]$Why) {
    if (-not $script:health) { return }
    Log "Health check stopped: $Why"
    $script:health = $null
    $healthTimer.Stop()
}

# After a passed health check: are the channels that were connected before the run connected again?
# One that isn't gets a few minutes more: some services make a bot wait before it may reconnect.
$channelCheckSrc = "param(`$Before, `$GapSec)`r`n" + $channelSrc + @'
$list = $Before | ConvertFrom-Json; $lost = $null
for ($i = 1; $i -le 4; $i++) {
    $now = Complete-ChannelStatus (Start-ChannelStatus) 90
    if ($now) { $lost = @(Get-LostChannels @($list | ForEach-Object { $_ }) $now); if (-not $lost.Count) { break } }
    if ($i -lt 4) { Start-Sleep -Seconds $GapSec }
}
if ($null -eq $lost) { '?' } else { ConvertTo-Json -InputObject @($lost) -Compress }
'@
$script:chanRun = $null; $script:chanGapSec = 60
$chanTimer = New-Object System.Windows.Forms.Timer; $chanTimer.Interval = 1000
function Start-ChannelCheck([string]$Version, [string]$Kind) {
    if ($script:chanRun -or -not $script:jobChannels -or $script:jobChannels -eq '[]') { return }
    $script:chanRun = @{ Run = (Start-BackgroundScript -ScriptText $channelCheckSrc -ArgumentList @($script:jobChannels, $script:chanGapSec)); Version = $Version; Kind = $Kind; Names = (Join-Names @(($script:jobChannels | ConvertFrom-Json) | ForEach-Object { $_.Name })) }
    $chanTimer.Start()
}
$chanTimer.Add_Tick({
    $c = $script:chanRun; if (-not $c) { $chanTimer.Stop(); return }
    if (-not $c.Run.Async.IsCompleted) { return }
    $chanTimer.Stop(); $script:chanRun = $null
    try {
        $o = "$(@($c.Run.Output)[-1])"; try { $c.Run.PS.EndInvoke($c.Run.Async) | Out-Null } catch {}; $c.Run.PS.Dispose()
        if (-not $o -or $o -eq '?') { Log 'Channel check: the gateway could not say'; Write-RunMarker "---- Channels: couldn't check whether $($c.Names) came back ----"; return }
        $lost = @($o | ConvertFrom-Json | ForEach-Object { $_ })
        $mine = -not $script:bgRun -and -not $script:health -and $lblStatus.Text -like "OpenClaw $($c.Version) is healthy*"
        if (-not $lost.Count) {
            Log "Channel check: $($c.Names) connected after the $($c.Kind)"; Write-RunMarker "---- Channels: connected again: $($c.Names) ----"
            if ($mine) { $lblStatus.Text = "OpenClaw $($c.Version) is healthy$(if ($script:jobOffline) { " (offline for $($script:jobOffline))" }). Connected: $($c.Names)." }
            return
        }
        $names = Join-Names @($lost | ForEach-Object { $_.Name }); $why = @($lost | ForEach-Object { "$($_.Name): $($_.Why)" }) -join '; '
        Log "Channel check: NOT connected after the $($c.Kind): $names"; Write-RunMarker "---- Channels: NOT connected since the $($c.Kind): $why ----"
        $is = $(if ($lost.Count -gt 1) { "aren't" } else { "isn't" })
        if ($mine) { $lblStatus.Text = "OpenClaw $($c.Version) runs, but $names $is connected. Diagnose && Fix says why."; $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0) }
        Show-TrayBalloon "$names $is connected" "It was before the $($c.Kind) to OpenClaw $($c.Version). $why" ([System.Windows.Forms.ToolTipIcon]::Warning)
        Send-Alert 'upgrades' "$names $is connected since the $($c.Kind) to OpenClaw $($c.Version)" "The gateway itself runs. Diagnose & Fix in the upgrade tool says more."
    } catch { Log "CHANNEL CHECK ERROR: $($_.Exception.Message)" }
})

function Complete-HealthWatch([bool]$Healthy, [string]$Why) {
    $h = $script:health
    $script:health = $null
    $healthTimer.Stop()
    if (-not $h) { return }
    if ($Healthy) {
        $off = $(if ($script:jobOffline) { "offline for $($script:jobOffline)" })
        $msg = "The gateway has answered steadily for $healthyAfterMin minutes since the $($h.Kind)$(if ($h.From -and $h.From -ne $h.To) { " from $($h.From)" })$(if ($off) { ". It was $off for it" })."
        Log "Health check: OpenClaw $($h.To) healthy"
        Write-RunMarker "---- Health check passed: OpenClaw $($h.To) healthy ----"
        $lblStatus.Text = "OpenClaw $($h.To) is healthy after the $($h.Kind)$(if ($off) { " ($off)" })."
        $lblStatus.ForeColor = [System.Drawing.Color]::Green
        if (-not (Test-WindowInFront)) { Show-TrayBalloon "OpenClaw $($h.To) looks healthy" $msg ([System.Windows.Forms.ToolTipIcon]::Info) }
        Send-Alert 'upgrades' "OpenClaw $($h.To) is running well" $msg
        Start-ChannelCheck "$($h.To)" "$($h.Kind)"
        return
    }
    $msg = "After the $($h.Kind) to $($h.To), the gateway $Why."
    Log "Health check FAILED: $msg"
    Write-RunMarker "---- Health check FAILED: $msg ----"
    $lblStatus.Text = "OpenClaw $($h.To) is NOT healthy -- the gateway $Why."
    $lblStatus.ForeColor = [System.Drawing.Color]::Red
    $canRollBack = ($h.Kind -eq 'upgrade' -and $h.From -and $h.From -ne $h.To)
    if (-not $canRollBack) {
        Show-TrayBalloon "OpenClaw $($h.To) isn't healthy" "$msg Open the tool to check." ([System.Windows.Forms.ToolTipIcon]::Warning)
        Send-Alert 'upgrades' "OpenClaw $($h.To) is NOT healthy" $msg
        return
    }
    $back = Get-RollbackPlan $h.From; $cant = ($back.Needed -eq 'yes' -and -not $back.Backup); $from = $(if ($back.Needed -eq 'yes') { $back.Backup } else { '' })
    if ($cant) { $msg += " OpenClaw $($h.From) can't be put back: it can't read today's data ($($back.Why)), and there's no backup from before." }
    if ($h.Auto) {
        if ($cant) {
            Send-Alert 'upgrades' "OpenClaw $($h.To) is NOT healthy, and can't be rolled back" $msg
            Show-TrayBalloon "OpenClaw $($h.To) isn't healthy" "$msg Open the tool to check." ([System.Windows.Forms.ToolTipIcon]::Warning)
        } elseif ($script:cfg.autoRollback -and -not $script:bgRun) {
            Send-Alert 'upgrades' "OpenClaw $($h.To) is NOT healthy -- rolling back" "$msg Rolling back to $($h.From) automatically$(if ($from) { ", with its data from just before the upgrade ($($back.At.ToString('MMM d, h:mm tt')))" })."
            Show-TrayBalloon "Rolling back to OpenClaw $($h.From)" "$msg Rolling back automatically." ([System.Windows.Forms.ToolTipIcon]::Warning)
            Start-OpenClawJob 'rollback' $h.From ([bool]$script:cfg.autoCloseOthers) $true $from
        } else {
            Send-Alert 'upgrades' "OpenClaw $($h.To) is NOT healthy" "$msg Automatic rollback is off -- open the tool to roll back to $($h.From)."
            Show-TrayBalloon "OpenClaw $($h.To) isn't healthy" "$msg Click to open the tool and roll back." ([System.Windows.Forms.ToolTipIcon]::Warning)
        }
        return
    }
    if ($cant) {
        Send-Alert 'upgrades' "OpenClaw $($h.To) is NOT healthy" $msg
        Show-MainWindow
        [System.Windows.Forms.MessageBox]::Show("$msg`n`nThe watchdog keeps trying to restart the gateway.", "Upgrade health check failed", "OK", "Warning") | Out-Null
        return
    }
    Send-Alert 'upgrades' "OpenClaw $($h.To) is NOT healthy" "$msg The tool is offering to roll back to $($h.From)."
    Show-MainWindow
    $a = [System.Windows.Forms.MessageBox]::Show(
        "OpenClaw $($h.To) doesn't look healthy: the gateway $Why.`n`nRoll back to $($h.From) now? $(if ($from) { "It can't read the data as it is now ($($back.Why)), so OpenClaw's data from just before the upgrade ($($back.At.ToString('MMM d, h:mm tt'))) comes back with it. Chats since then are set aside in a folder." } else { "It runs the same sequence as an upgrade (backup, stop, put $($h.From) in place, doctor --fix, restart)." }) Then the health is checked again.`n`nNo = leave $($h.To) installed (the watchdog keeps trying to restart the gateway).",
        "Upgrade health check failed", "YesNo", "Warning")
    if ($a -eq [System.Windows.Forms.DialogResult]::Yes) {
        if ($script:bgRun) { [System.Windows.Forms.MessageBox]::Show("Another job is running -- use Rollback when it finishes.", "Rollback", "OK", "Information") | Out-Null; return }
        Start-OpenClawJob 'rollback' $h.From $false $false $from
    }
}

function Step-HealthWatch($Probe) {
    $r = Step-HealthState $script:health $Probe (Get-Date)
    if ($r -eq 'healthy') { Complete-HealthWatch $true '' } elseif ($r) { Complete-HealthWatch $false $r } else { Update-HealthLabel }
}

$healthTimer.Add_Tick({
  try {
    if (-not $script:health) { $healthTimer.Stop(); return }
    # Another job, like Update Plugins or Restart Gateway: wait for it, then start over.
    if ($script:bgRun) { $script:health.Paused = $true; return }
    if ($script:health.Paused) { Reset-HealthState $script:health (Get-Date); $script:healthProbe = $null; Log 'Health check: starting over after another job' }
    if ($script:healthProbe) {
        if (-not $script:healthProbe.Async.IsCompleted) { return }
        $p = $script:healthProbe; $script:healthProbe = $null
        try { $p.PS.EndInvoke($p.Async) | Out-Null } catch {}
        $probe = @(@($p.Output) | Where-Object { $_ -and $_.PSObject.Properties['GatewaySince'] })[-1]
        $p.PS.Dispose()
        if ($probe) { Step-HealthWatch $probe }
        if (-not $script:health) { return }
    }
    $script:healthProbe = Start-BackgroundScript -ScriptText $healthProbeSrc -ArgumentList @(18789, (Join-Path $env:USERPROFILE '.openclaw\tmp\openclaw'))
  } catch { Log "HEALTH CHECK ERROR: $($_.Exception.Message)" }
})

# Called by the job timer when an upgrade or rollback finishes.
function Complete-OpenClawJob {
    $kind = $script:jobKind; $res = $script:jobResult; $auto = $script:jobAuto
    $verb = $(if ($kind -eq 'rollback') { 'rollback' } else { 'upgrade' })
    if ($res -in 'OK', 'TIMEOUT') {
        Start-HealthWatch $kind $script:jobFrom $script:jobTarget $auto
        return
    }
    $why = $(if ($res -ne 'FAIL') { "the job ended unexpectedly" } elseif ($script:jobWhy) { "$($script:jobWhy)".TrimEnd('.') } else { "npm couldn't install openclaw@$($script:jobTarget)" })
    Log "Job result: $verb to $($script:jobTarget) failed: $why"
    if ($auto -or -not (Test-WindowInFront)) {
        Send-Alert 'upgrades' "Automatic $verb to OpenClaw $($script:jobTarget) failed" "$why.$(if ($why -notmatch 'Nothing was changed') { ' If the gateway is stopped, the watchdog restarts it within about 10 minutes.' }) Details: the tool's run log."
    }
}

# --- Start with Windows --------------------------------------------------------------------------
# A logon task that starts this script hidden in the tray, elevated (RunLevel Highest) so there's
# no UAC prompt at every logon -- the tool needs admin to stop and start the gateway task.
$startupTaskName = 'OpenClaw Upgrade Tool (tray)'
function Get-StartupTaskEnabled {
    $t = Get-TaskQuick $startupTaskName
    [bool]($t -and $t.State -ne 'Disabled')
}
function Set-StartupTask([bool]$On) {
    if (-not $On) {
        try { Unregister-ScheduledTask -TaskName $startupTaskName -Confirm:$false -ErrorAction Stop } catch {}
        Log "Start with Windows: off"
        return
    }
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $PSScriptRoot `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Tray"
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $trigger.Delay = 'PT30S'
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $startupTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $set `
        -Description 'Starts the Unofficial Upgrade Tool for OpenClaw hidden in the tray at logon: gateway status, update notices, overnight upgrades, weekly report.' -Force | Out-Null
    Log "Start with Windows: on ($PSCommandPath)"
}

# --- Overnight upgrades --------------------------------------------------------------------------
# Once a night, in the chosen hour (or up to 2 hours after, if the PC was asleep), runs the same
# pre-flight check as the Upgrade button. It upgrades only when there's a newer release that has
# been out long enough and the pre-flight found nothing wrong -- other OpenClaw programs being open
# don't count (closed first only if that's switched on). Then the health check above takes over.
# An agent that is just answering someone isn't cut off: it tries again every 10 minutes, for an hour. The same
# while other programs overload the PC, but after that hour it goes ahead.
$script:autoRun = $null; $script:autoTries = 0; $script:autoAsked = $false
$autoTimer = New-Object System.Windows.Forms.Timer
$autoTimer.Interval = 1000
$autoAgain = New-Object System.Windows.Forms.Timer; $autoAgain.Interval = 600000
$autoAgain.Add_Tick({ $autoAgain.Stop(); try { if ($script:cfg.autoUpgrade -or $script:autoAsked) { Start-AutoUpgrade $false $true } else { Log 'Overnight upgrade: switched off meanwhile' } } catch { Log "OVERNIGHT UPGRADE ERROR: $($_.Exception.Message)" } })

# What the pre-flight check found, for a run that nobody watches. WarnLines: only what should stop it. Wait: why it
# should be tried again later instead.
function Read-PreflightRun([string[]]$Lines) {
    $r = @{ Resolved = $null; Installed = $null; Strays = 0; Warn = -1; Published = $null; WarnLines = @(); Busy = ''; Jam = $false }
    foreach ($l in $Lines) {
        if ($l -like '__TARGET__:*') { $p = $l.Substring(11) -split '\|', 2; $r.Resolved = $p[0]; $r.Installed = $p[1] }
        elseif ($l -like '__STRAYS__:*') { $r.Strays = [int]$l.Substring(11) }
        elseif ($l -like '__WARN__:*') { $r.Warn = [int]$l.Substring(9) }
        elseif ($l -like '__PUBLISHED__:*') { try { $r.Published = [datetime]$l.Substring(14) } catch {} }
        elseif ($l -like '__JAM__:*') { $r.Jam = $true }
        elseif ($l -like '__BUSY__:*') { $r.Busy = $(if ($r.Busy) { "$($r.Busy); " }) + $l.Substring(9) }
        elseif ($l -like '  ! *' -and $l -notmatch 'other OpenClaw program|an agent is answering in|scheduled jobs? running right now|this PC is overloaded right now') { $r.WarnLines += $l.Substring(4) }
    }
    $r.Wait = $(if ($r.Busy) { "OpenClaw is at work ($($r.Busy))" } elseif ($r.Jam) { 'this PC is overloaded right now, so the gateway would be offline for longer' } else { '' })
    [pscustomobject]$r
}

function Start-AutoUpgrade([bool]$Manual, [bool]$Again = $false) {
    $autoAgain.Stop(); if (-not $Again) { $script:autoTries = 0; $script:autoAsked = $Manual }
    if ($script:bgRun -or $script:health -or $script:autoRun) { Log "Overnight upgrade: skipped -- a job or health check is running"; return }
    if (-not $script:gatewayUp) {
        Log "Overnight upgrade: skipped -- the gateway is down"
        Send-Alert 'upgrades' 'Overnight upgrade skipped' 'The gateway was down at the time, so nothing was changed.'
        return
    }
    Log "Overnight upgrade: running the pre-flight check$(if ($Manual) { ' (Run now)' })"
    $script:autoRun = [pscustomobject]@{ Run = (Start-BackgroundScript -ScriptText $preflightScriptText -ArgumentList @((Get-UpgradeTarget), $backupDir, $TaskName)); Manual = $Manual }
    $autoTimer.Start()
}

$autoTimer.Add_Tick({
  try {
    $a = $script:autoRun
    if (-not $a) { $autoTimer.Stop(); return }
    if (-not $a.Run.Async.IsCompleted) { return }
    $autoTimer.Stop()
    $script:autoRun = $null
    try { $a.Run.PS.EndInvoke($a.Run.Async) | Out-Null } catch {}
    $pre = Read-PreflightRun @($a.Run.Output | ForEach-Object { "$_" })
    $resolved = $pre.Resolved; $installed = $pre.Installed; $strays = $pre.Strays; $warn = $pre.Warn; $published = $pre.Published; $warnLines = @($pre.WarnLines); $busy = $pre.Busy
    $a.Run.PS.Dispose()
    $tv = ConvertTo-PlainVersion $resolved; $iv = ConvertTo-PlainVersion $installed
    $say = { param($m) Log "Overnight upgrade: $m"; if ($a.Manual) { [System.Windows.Forms.MessageBox]::Show($m, "Overnight upgrade", "OK", "Information") | Out-Null } }
    if (-not $tv -or -not $iv -or $warn -lt 0) {
        & $say "couldn't finish the pre-flight check (npm unreachable?) -- nothing changed."
        Send-Alert 'upgrades' 'Overnight upgrade skipped' "The pre-flight check couldn't finish (installed: $installed, latest: $resolved)."
        return
    }
    if ($tv -le $iv) { & $say $(if ($tv -lt $iv -and $script:releaseLine -ne 'latest') { "OpenClaw $installed is newer than the newest $($script:releaseLine) release ($resolved) -- nothing to do." } else { "OpenClaw $installed is the newest release -- nothing to do." }); return }
    $minAge = [double]$script:cfg.autoUpgradeMinAgeHours
    if ($published -and $minAge -gt 0) {
        $age = ((Get-Date).ToUniversalTime() - $published.ToUniversalTime()).TotalHours
        if ($age -lt $minAge) { & $say ("OpenClaw $resolved came out {0:N0} h ago; waiting until it has been out {1:N0} h." -f $age, $minAge); return }
    }
    if ($warnLines.Count -gt 0) {
        & $say ("not upgrading to $resolved -- the pre-flight check found: " + ($warnLines -join '; '))
        Send-Alert 'upgrades' "Overnight upgrade to OpenClaw $resolved skipped" ("The pre-flight check found:`n- " + ($warnLines -join "`n- ") + "`nUpgrade by hand from the tool once that's sorted.")
        if (-not $a.Manual) { Show-TrayBalloon "Overnight upgrade skipped" "The pre-flight check for OpenClaw $resolved found a problem. Click to open the tool." ([System.Windows.Forms.ToolTipIcon]::Warning) }
        return
    }
    if ($pre.Wait -and $script:autoTries -lt 6) { $script:autoTries++; $autoAgain.Start(); & $say "$($pre.Wait). Trying again in 10 minutes."; return }
    if ($pre.Jam) { Log "Overnight upgrade: this PC is still overloaded, an hour later." }
    if ($busy) {
        & $say "OpenClaw has been at work for an hour ($busy) -- nothing changed."
        Send-Alert 'upgrades' "Overnight upgrade to OpenClaw $resolved skipped" "OpenClaw was at work every time the tool looked, for an hour ($busy). The next try is tomorrow night."
        return
    }
    $closeOthers = ($strays -gt 0 -and [bool]$script:cfg.autoCloseOthers)
    Log "Overnight upgrade: $installed -> $resolved (other OpenClaw programs: $strays, closing them: $closeOthers)"
    Send-Alert 'upgrades' "Overnight upgrade: OpenClaw $installed -> $resolved" "Pre-flight passed. Backing up, installing, then checking the gateway's health for up to $healthGiveUpMin min$(if ($script:cfg.autoRollback) { ' (rolls back automatically if it fails)' })."
    Start-OpenClawJob 'upgrade' $resolved $closeOthers $true
  } catch {
    Log "OVERNIGHT UPGRADE ERROR: $($_.Exception.Message)"
    $script:autoRun = $null
  }
})

# --- Weekly report ---------------------------------------------------------------------------------
# Built in a Runspace from the watchdog logs (same parser as Uptime history) and this tool's run
# log. Saved as Markdown under ~\.openclaw\logs\reports (plus a copy in a folder of your choice,
# e.g. an Obsidian vault), announced with a notification, and sent to Discord as a summary.
$reportSrc = "param(`$RunsLog)`r`n" + $uptimeSrc + "`r`n" + $freezeSrc + "`r`n" + $securitySrc + "`r`n" + @'
$culture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
$now = Get-Date
$from = $now.AddDays(-7)
$hist = Get-OutageHistory
function Get-WindowStats($a, $b) {
    $start = $(if ($hist.Since -and $hist.Since -gt $a) { $hist.Since } else { $a })
    $span = ($b - $start).TotalMinutes
    $down = 0.0; $list = @()
    foreach ($o in $hist.Outages) {
        $end = $(if ($o.End) { $o.End } else { $now })
        if ($end -le $start -or $o.Start -ge $b) { continue }
        $s = $(if ($o.Start -lt $start) { $start } else { $o.Start }); $e = $(if ($end -gt $b) { $b } else { $end })
        $full = ($end - $o.Start).TotalMinutes
        $part = ($e - $s).TotalMinutes
        if ($full -gt 0) { $part *= $o.Minutes / $full }
        $down += $part; $list += $o
    }
    [pscustomobject]@{ Percent = $(if ($span -gt 0) { [math]::Max(0.0, 100 * (1 - $down / $span)) } else { $null }); Down = $down; Outages = $list }
}
$week = Get-WindowStats $from $now
$prev = Get-WindowStats $from.AddDays(-7) $from

# Watchdog events in the window.
$ev = @{ restarts = 0; unblocks = 0; stuck = 0; struggling = 0; preempt = 0 }
$versions = New-Object System.Collections.Generic.List[string]
$releases = New-Object System.Collections.Generic.List[string]
$cut = New-Object System.Collections.Generic.List[string]
$jobs = [ordered]@{}   # OpenClaw's scheduled jobs that were in trouble -> works again
$gone = [ordered]@{}   # channel -> how often and how long it wasn't connected while the gateway ran
foreach ($f in @(Get-ChildItem "$env:USERPROFILE\.openclaw\logs" -Filter 'watchdog-*.log' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 2)) {
    foreach ($line in [System.IO.File]::ReadAllLines($f.FullName)) {
        if ($line -notmatch '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] (.*)$') { continue }
        $t = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $culture); $m = $Matches[2]
        if ($t -lt $from) { continue }
        if ($m -like 'Attempting automatic restart*') { $ev.restarts++ }
        elseif ($m -like 'UNBLOCK: stopped*') { $ev.unblocks++ }
        elseif ($m -like 'STUCK: stopped*') { $ev.stuck++ }
        elseif ($m -like 'PREEMPT: stopped*') { $ev.preempt++ }
        elseif ($m -like 'STRUGGLING: *') { $ev.struggling++ }
        elseif ($m -match '^VERSION: OpenClaw (\S+) -> (\S+)') { $versions.Add("$($t.ToString('ddd MMM d h:mm tt')): $($Matches[1]) -> $($Matches[2])") }
        elseif ($m -match '^NODE: Node (\S+) -> (\S+)') { $versions.Add("$($t.ToString('ddd MMM d h:mm tt')): Node $($Matches[1]) -> $($Matches[2])") }
        elseif ($m -match '^SPEED: gateway (\S+) -> (\S+)') { $versions.Add("$($t.ToString('ddd MMM d h:mm tt')): gateway speed $($Matches[1]) -> $($Matches[2])") }
        elseif ($m -match "^CHANNEL: (.+?) isn't connected: ") {
            if (-not $gone.Contains($Matches[1])) { $gone[$Matches[1]] = [pscustomobject]@{ N = 0; Min = 0.0; Since = $null } }
            $gone[$Matches[1]].N++; $gone[$Matches[1]].Since = $t
        }
        elseif ($m -match '^CHANNEL: (.+) is connected again\.') { $c = $gone[$Matches[1]]; if ($c -and $c.Since) { $c.Min += ($t - $c.Since).TotalMinutes; $c.Since = $null } }
        elseif ($m -match "^JOB: '(.+?)' (works again\.$)?") { $jobs[$Matches[1]] = [bool]$Matches[2] }
        elseif ($m -match "^CUT OFF: (.+?)( from .*)? didn't finish") { $cut.Add("$($t.ToString('ddd MMM d h:mm tt')): $($Matches[1])") }
        elseif ($m -match '^UPDATE: OpenClaw (\S+) is available' -and -not ($releases | Where-Object { $_ -like "$($Matches[1]) *" })) { $releases.Add("$($Matches[1]) (noticed $($t.ToString('ddd MMM d')))") }
    }
}
$runs = New-Object System.Collections.Generic.List[string]
if ($RunsLog -and (Test-Path $RunsLog)) {
    foreach ($line in [System.IO.File]::ReadAllLines($RunsLog)) {
        if ($line -notmatch '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})  (====|----) (.*?) (====|----)$') { continue }
        $t = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $culture)
        if ($t -lt $from) { continue }
        $m = $Matches[3]
        if ($m -match '^(Upgrade Now started|Rollback to|Upgrade finished|Rollback finished|Health check (passed|FAILED))') { $runs.Add("$($t.ToString('ddd MMM d h:mm tt')): $m") }
    }
}
$installedNow = ''
try { $installedNow = "$((Get-Content "$env:APPDATA\npm\node_modules\openclaw\package.json" -Raw | ConvertFrom-Json).version)" } catch {}

$pct = { param($p) if ($null -eq $p) { 'n/a' } else { '{0:N2}%' -f $p } }
$n = $week.Outages.Count
$summary = "Uptime {0} ({1} outage{2}, {3} down)" -f (& $pct $week.Percent), $n, $(if ($n -ne 1) { 's' } else { '' }), (Format-Minutes $week.Down)
if ($null -ne $prev.Percent) { $summary += "; the week before: $(& $pct $prev.Percent)" }
$fixes = $ev.restarts + $ev.unblocks + $ev.stuck + $ev.preempt
$md = New-Object System.Collections.Generic.List[string]
$md.Add("# OpenClaw weekly report: $($from.ToString('MMM d')) - $($now.ToString('MMM d, yyyy'))")
$md.Add("")
$md.Add("- **Uptime:** $(& $pct $week.Percent) -- $n outage$(if ($n -ne 1) { 's' }), $(Format-Minutes $week.Down) down$(if ($null -ne $prev.Percent) { " (the week before: $(& $pct $prev.Percent), $($prev.Outages.Count) outages)" })")
if ($n) {
    $longest = $week.Outages | Sort-Object Minutes -Descending | Select-Object -First 1
    $md.Add("- **Longest outage:** $(Format-Minutes $longest.Minutes), $($longest.Start.ToString('ddd MMM d h:mm tt')) -- $($longest.Cause)")
}
$md.Add("- **Watchdog fixes:** $($ev.restarts) restart attempt$(if ($ev.restarts -ne 1) { 's' }), $($ev.stuck) stuck-gateway restart$(if ($ev.stuck -ne 1) { 's' }), $($ev.unblocks) lock-holder unblock$(if ($ev.unblocks -ne 1) { 's' }), $($ev.preempt) early restart$(if ($ev.preempt -ne 1) { 's' }) of a struggling gateway")
$md.Add("- **Struggling episodes** (gateway up but frozen much of the time): $($ev.struggling)")
$lost = @(foreach ($k in $gone.Keys) { $c = $gone[$k]; "$k $(if ($c.N -eq 1) { 'once' } else { "$($c.N) times" }), $(Format-Minutes ($c.Min + $(if ($c.Since) { ($now - $c.Since).TotalMinutes } else { 0 })))$(if ($c.Since) { ' and still gone' })" }) -join '; '
if ($lost) { $md.Add("- **Lost channels** (the gateway ran, but they weren't connected): $lost") }
if ($jobs.Count) { $md.Add("- **Scheduled jobs in trouble:** $(@($jobs.Keys | ForEach-Object { "$_$(if ($jobs[$_]) { ' (works again)' })" }) -join '; ')") }
# Heaviest hours of the day for main-thread stalls, from the watchdog's stall history.
try {
    $byHour = @{}; $stallTotal = 0.0; $stallRuns = 0; $prevTotal = 0.0; $prevRuns = 0
    foreach ($line in [System.IO.File]::ReadAllLines("$env:USERPROFILE\.openclaw\logs\stall-history.csv")) {
        if ($line -notmatch '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}),(\d+)') { continue }
        $t = [datetime]::ParseExact($Matches[1], 'yyyy-MM-ddTHH:mm', $culture)
        if ($t -lt $from) { if ($t -ge $from.AddDays(-7)) { $prevTotal += [double]$Matches[2]; $prevRuns++ }; continue }
        $h = $t.AddMinutes(-1).Hour; $byHour[$h] = [double]$byHour[$h] + [double]$Matches[2]; $stallTotal += [double]$Matches[2]; $stallRuns++
    }
    if ($stallTotal -gt 0) {
        $top = @($byHour.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { "{0:00}:00 ({1})" -f $_.Key, (Format-Minutes ($_.Value / 60)) })
        # Compared per hour the gateway was up and checked (a run is 5 min), since the PC isn't on
        # for the same hours every week. Needs a day's worth of history in the week before.
        $vs = ''
        if ($prevRuns -ge 288) {
            $perNow = $stallTotal / ($stallRuns / 12.0); $perPrev = $prevTotal / ($prevRuns / 12.0)
            $chg = $(if ($perPrev -gt 0) { [math]::Round(100 * ($perNow - $perPrev) / $perPrev) } else { $null })
            $vs = " (about {0:N0} s per hour; the week before: {1:N0} s{2})" -f $perNow, $perPrev, $(if ($null -ne $chg) { ", {0}{1}%" -f $(if ($chg -gt 0) { '+' } else { '' }), $chg } else { '' })
        }
        $md.Add("- **Main thread frozen:** $(Format-Minutes ($stallTotal / 60)) in all$vs; heaviest hours $($top -join ', ')")
    }
} catch {}
# Why, for the stretches that were bad enough to look into.
try {
    $fz = Get-FreezeHistory 7 $now
    if ($fz.Sec -gt 0) {
        $md.Add("- **What froze it** ($($fz.Episodes.Count) stretch$(if ($fz.Episodes.Count -ne 1) { 'es' }) with 45+ seconds of freezes in 5 minutes): " + (@($fz.Reasons | ForEach-Object { "$($_.Name.Substring(0, 1).ToLower() + $_.Name.Substring(1) -creplace '^openClaw', 'OpenClaw') $(Format-Minutes ($_.Sec / 60))$(if ($_.Who) { " ($($_.Who -join ', '))" })" }) -join '; '))
    }
} catch {}
# Start-ups, freeze causes and errors, from the watchdog's daily digests of OpenClaw's log.
try {
    $su = @(); $suPrev = @()
    $sf = "$env:USERPROFILE\.openclaw\logs\startup-history.csv"
    if (Test-Path $sf) {
        foreach ($line in [System.IO.File]::ReadAllLines($sf)) {
            $c = $line -split ','
            if ($c[0] -notmatch '^\d{4}-') { continue }
            $t = [datetime]::ParseExact($c[0], 'yyyy-MM-ddTHH:mm:ss', $culture)
            if ($t -ge $from) { $su += [pscustomobject]@{ T = $t; Sec = [int]$c[1]; Plugins = "$($c[2])" -replace '\+', ', ' } }
            elseif ($t -ge $from.AddDays(-7)) { $suPrev += [int]$c[1] }
        }
    }
    if ($su) {
        $fm = { param($s) "{0}m {1:00}s" -f [math]::Floor($s / 60), ($s % 60) }
        $sorted = @($su | Sort-Object Sec)
        $slowest = $sorted[-1]
        $prevMed = ''
        if ($suPrev) { $sp = @($suPrev | Sort-Object); $prevMed = " (the week before: $(& $fm $sp[[math]::Floor(($sp.Count - 1) / 2)]) over $($sp.Count))" }
        $md.Add("- **Start-ups:** $($su.Count), median $(& $fm $sorted[[math]::Floor(($sorted.Count - 1) / 2)].Sec)$prevMed, slowest $(& $fm $slowest.Sec) ($($slowest.T.ToString('ddd MMM d h:mm tt'))$(if ($slowest.Plugins) { "; held up by $($slowest.Plugins)" }))")
    }
    $hot = @{}; $errs = @{}; $errCount = 0; $hotSum = 0.0
    foreach ($f in @(Get-ChildItem "$env:USERPROFILE\.openclaw\logs\daily" -Filter 'openclaw-*.json' -ErrorAction SilentlyContinue)) {
        if ($f.BaseName -notmatch '(\d{4}-\d{2}-\d{2})$') { continue }
        if ([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd', $culture) -lt $from.Date) { continue }
        $d = Get-Content $f.FullName -Raw | ConvertFrom-Json
        foreach ($h in @($d.hotSpots)) { if ($h.frame) { $hot[$h.frame] = [double]$hot[$h.frame] + [double]$h.sec } }
        # Share of ALL profiled stall time (the digest keeps only the top 10 causes).
        $hotSum += $(if ($d.hotTotalSec) { [double]$d.hotTotalSec } else { [double](@($d.hotSpots) | Measure-Object sec -Sum).Sum })
        $errCount += [int]$d.errors.count
        foreach ($e in @($d.errors.top)) { if ($e.msg) { $errs[$e.msg] = [int]$errs[$e.msg] + [int]$e.count } }
    }
    if ($hot.Count -and $hotSum -gt 0) {
        # "[native] in writeConsoleLine@openclaw:dist/subsystem.mjs:3" -> "writeConsoleLine (subsystem.mjs)"
        $nice = { param($fr) $x = $fr -replace '^\[native\] in ', '' -replace '@:\d+$', '' -creplace '-(?=[A-Za-z0-9_-]{0,7}[A-Z0-9])[A-Za-z0-9_-]{8}\.mjs', '.mjs'; if ($x -match '^(.*?)@(?:openclaw:)?(?:dist/)?([^:]+)') { "$($Matches[1]) ($([IO.Path]::GetFileName($Matches[2])))" } else { $x } }
        $topHot = @($hot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { "{0} {1:N0}%" -f (& $nice $_.Key), (100 * $_.Value / $hotSum) })
        $md.Add("- **Top freeze causes** (OpenClaw's stall profiler): $($topHot -join '; ')")
    }
    if ($errCount) {
        $topErr = $errs.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1
        $msg = "$($topErr.Key)"; if ($msg.Length -gt 90) { $msg = $msg.Substring(0, 90) + '...' }
        $md.Add("- **OpenClaw errors logged:** $errCount; most common ($($topErr.Value)x): ``$msg``")
    }
} catch {}
$md.Add("- **OpenClaw now:** $(if ($installedNow) { $installedNow } else { 'unknown' })")
# From the watchdog's last look, which is a day old at most while it runs.
$holes = ''
try {
    $sec = Read-SecurityInfo
    if ($sec -and $installedNow -and @($sec.asked) -contains "openclaw@$installedNow") {
        $open = @(Get-OpenHoles $sec $installedNow); $nd = $(if ($sec.node -and $sec.node.fixedIn) { "Node.js $($sec.node.fixedIn) closes security holes that $($sec.node.version) has" })
        $holes = @($(if ($open) { "$(Format-Holes $open), the worst: $($open[0].title) ($($open[0].in)$(if ($open[0].fixed) { ", fixed in $($open[0].fixed)" }))" }), $nd | Where-Object { $_ }) -join '; '
        $md.Add("- **Security:** $(if ($holes) { $holes } else { "no known holes in OpenClaw$(if ($sec.node) { ', its plugins and Node.js' } else { ' and its plugins' })" }) (as of $(([datetime]$sec.at).ToString('ddd MMM d')))")
    }
} catch {}
if ($n) {
    $md.Add(""); $md.Add("## Causes"); $md.Add("")
    $md.Add("| Cause | Outages | Down |"); $md.Add("|---|---|---|")
    $groups = $week.Outages | Group-Object { ($_.Cause -replace ':.*$', '' -replace ' from .*$', '' -replace '^blocked by openclaw \S+', 'blocked by an OpenClaw command') }
    foreach ($g in ($groups | Sort-Object { ($_.Group | Measure-Object Minutes -Sum).Sum } -Descending)) {
        $md.Add("| $($g.Name) | $($g.Count) | $(Format-Minutes (($g.Group | Measure-Object Minutes -Sum).Sum)) |")
    }
    $md.Add(""); $md.Add("## Outages"); $md.Add("")
    $md.Add("| Started | Down | Cause |"); $md.Add("|---|---|---|")
    foreach ($o in ($week.Outages | Sort-Object Start)) { $md.Add("| $($o.Start.ToString('ddd MMM d h:mm tt')) | $(Format-Minutes $o.Minutes) | $($o.Cause) |") }
}
if ($versions.Count -or $runs.Count -or $releases.Count -or $cut.Count) {
    $md.Add(""); $md.Add("## Upgrades and versions"); $md.Add("")
    foreach ($v in $versions) { $md.Add("- Installed: $v") }
    foreach ($r in $runs) { $md.Add("- $r") }
    foreach ($r in $cut) { $md.Add("- Cut off in the middle, noticed $r") }
    foreach ($r in $releases) { $md.Add("- New release: $r") }
}
$md.Add("")
$md.Add("*From the watchdog's 5-minute checks (times +-5 min); time the PC was off or asleep isn't counted. Generated $($now.ToString('yyyy-MM-dd HH:mm')) by the Unofficial Upgrade Tool for OpenClaw.*")
$discord = "$summary`nWatchdog fixes: $fixes ($($ev.stuck) stuck restarts, $($ev.unblocks) unblocks). Struggling episodes: $($ev.struggling).$(if ($lost) { "`nLost channels: $lost." })$(if ($jobs.Count) { "`nScheduled jobs in trouble: $(@($jobs.Keys | ForEach-Object { "$_$(if ($jobs[$_]) { ' (works again)' })" }) -join '; ')." })$(if ($cut.Count) { "`nCut off in the middle: $($cut -join '; ')." })$(if ($holes) { "`nSecurity: $holes." })$(if ($versions.Count) { "`nVersion changes: " + ($versions -join '; ') })"
[pscustomobject]@{ Markdown = ($md -join "`r`n"); Summary = $summary; Discord = $discord; Percent = $week.Percent }
'@

$script:reportRun = $null
$reportTimer = New-Object System.Windows.Forms.Timer
$reportTimer.Interval = 500
function Start-WeeklyReport([bool]$Open) {
    if ($script:reportRun) { return }
    Log "Weekly report: building"
    $script:reportRun = [pscustomobject]@{ Run = (Start-BackgroundScript -ScriptText $reportSrc -ArgumentList @($runLogFile)); Open = $Open }
    $reportTimer.Start()
}
$reportTimer.Add_Tick({
  try {
    $r = $script:reportRun
    if (-not $r) { $reportTimer.Stop(); return }
    if (-not $r.Run.Async.IsCompleted) { return }
    $reportTimer.Stop(); $script:reportRun = $null
    try { $r.Run.PS.EndInvoke($r.Run.Async) | Out-Null } catch { Log "WEEKLY REPORT ERROR: $($_.Exception.Message)" }
    $rep = @($r.Run.Output) | Where-Object { $_ -isnot [string] -and $_.PSObject.Properties['Markdown'] } | Select-Object -Last 1
    foreach ($e in $r.Run.PS.Streams.Error) { Log "WEEKLY REPORT ERROR: $e" }
    $r.Run.PS.Dispose()
    if (-not $rep) { Log "Weekly report: nothing produced"; return }
    $dir = Join-Path $env:USERPROFILE '.openclaw\logs\reports'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $name = "OpenClaw weekly report $(Get-Date -Format 'yyyy-MM-dd').md"
    $path = Join-Path $dir $name
    [System.IO.File]::WriteAllText($path, $rep.Markdown, (New-Object System.Text.UTF8Encoding($false)))
    $extra = "$($script:cfg.reportFolder)"
    if ($extra) {
        try { [System.IO.File]::WriteAllText((Join-Path $extra $name), $rep.Markdown, (New-Object System.Text.UTF8Encoding($false))) }
        catch { Log "Weekly report: couldn't copy to $extra -- $($_.Exception.Message)" }
    }
    Log "Weekly report: $path -- $($rep.Summary)"
    Send-Alert 'report' 'OpenClaw weekly report' $rep.Discord
    if ($r.Open) { Start-Process $path }
    else {
        Show-TrayBalloon "OpenClaw weekly report" "$($rep.Summary). Click to open it." ([System.Windows.Forms.ToolTipIcon]::Info)
        $script:balloonAction = "open:$path"
    }
  } catch { Log "WEEKLY REPORT ERROR: $($_.Exception.Message)"; $script:reportRun = $null }
})

# --- Scheduler: overnight upgrade + weekly report, checked once a minute --------------------------
$scheduleTimer = New-Object System.Windows.Forms.Timer
$scheduleTimer.Interval = 60000
$scheduleTimer.Add_Tick({
  try {
    $now = Get-Date
    if ($script:cfg.autoUpgrade) {
        $last = $null; try { if ($script:cfg.lastAutoUpgradeDay) { $last = [datetime]$script:cfg.lastAutoUpgradeDay } } catch {}
        $inWindow = ((($now.Hour - [int]$script:cfg.autoUpgradeHour) + 24) % 24) -lt 3
        if ($inWindow -and (-not $last -or ($now - $last).TotalHours -ge 20) -and -not $script:bgRun -and -not $script:health -and -not $script:autoRun) {
            $script:cfg.lastAutoUpgradeDay = $now.ToString('o'); Save-Prefs
            Start-AutoUpgrade $false
        }
    }
    if ($script:cfg.weeklyReport -and $now.Hour -ge [int]$script:cfg.reportHour) {
        $lastRep = $null; try { if ($script:cfg.lastWeeklyReport) { $lastRep = [datetime]$script:cfg.lastWeeklyReport } } catch {}
        $due = $(if ($lastRep -and $lastRep.Date -eq $now.Date) { $false }
                 elseif ("$($now.DayOfWeek)" -eq "$($script:cfg.reportDay)") { $true }
                 else { $lastRep -and ($now - $lastRep).TotalDays -ge 8 })   # missed its day (PC off)
        if ($due) {
            $script:cfg.lastWeeklyReport = $now.ToString('o'); Save-Prefs
            Start-WeeklyReport $false
        }
    }
  } catch { Log "SCHEDULER ERROR: $($_.Exception.Message)" }
})

# --- Settings window -------------------------------------------------------------------------------
# Watchdog options the tool sets (the watchdog reads this file each run; -PreemptAfterMin on its
# task command line overrides it).
$watchdogPrefsFile = Join-Path $env:USERPROFILE '.openclaw\upgrade-tool-watchdog.json'
function Get-WatchdogPrefs {
    $p = [ordered]@{ preemptRestart = $false; preemptAfterMin = 20; lowDiskGB = 10; fullSpeed = $false; checkChannels = $true; releases = '' }
    try { $j = Get-Content $watchdogPrefsFile -Raw -ErrorAction Stop | ConvertFrom-Json; if ($null -ne $j.preemptRestart) { $p.preemptRestart = [bool]$j.preemptRestart }; if ($j.preemptAfterMin) { $p.preemptAfterMin = [int]$j.preemptAfterMin }; if ($null -ne $j.checkChannels) { $p.checkChannels = [bool]$j.checkChannels }; if ($null -ne $j.lowDiskGB) { $p.lowDiskGB = [int]$j.lowDiskGB }; if ($null -ne $j.fullSpeed) { $p.fullSpeed = [bool]$j.fullSpeed }; if ("$($j.releases)" -in 'latest', 'extended-stable') { $p.releases = "$($j.releases)" } } catch {}
    $p
}
function Save-WatchdogPrefs($p) { ($p | ConvertTo-Json) | Set-Content -Path $watchdogPrefsFile -Encoding ASCII }

function Show-SettingsDialog {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Upgrade Tool for OpenClaw - Settings"
    $dlg.Size = New-Object System.Drawing.Size(600, 840)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }
    $gray = [System.Drawing.Color]::DimGray
    $small = New-Object System.Drawing.Font("Segoe UI", 8)
    $mk = {
        param($type, $parent, $x, $y, $w, $h, $text)
        $c = New-Object "System.Windows.Forms.$type"
        $c.Location = New-Object System.Drawing.Point($x, $y)
        $c.Size = New-Object System.Drawing.Size($w, $h)
        if ($null -ne $text) { $c.Text = $text }
        $parent.Controls.Add($c)
        $c
    }

    # General
    $g1 = & $mk GroupBox $dlg 12 8 560 100 "General"
    $chkStartup = & $mk CheckBox $g1 12 22 530 22 "Start with Windows, hidden in the tray (no UAC prompt at logon)"
    $chkTray = & $mk CheckBox $g1 12 46 530 22 "Keep running in the tray when the window is closed"
    $chkNotify = & $mk CheckBox $g1 12 70 215 22 "Notify me about new versions"
    $lblLine = & $mk Label $g1 236 73 122 18 "OpenClaw's releases:"
    $cmbLine = & $mk ComboBox $g1 360 69 188 22 $null
    $cmbLine.DropDownStyle = "DropDownList"
    [void]$cmbLine.Items.Add('The newest'); [void]$cmbLine.Items.Add('Extended-stable, only fixes')
    $lineWas = Get-ReleaseLine; $cmbLine.SelectedIndex = $(if ($lineWas -eq 'latest') { 0 } else { 1 })
    $tipLine = New-Object System.Windows.Forms.ToolTip; $tipLine.AutoPopDelay = 30000
    $tipLine.SetToolTip($cmbLine, "Which releases of OpenClaw this tool and the watchdog go with.`nThe newest: everything new, several times a month.`nExtended-stable: OpenClaw's calmer line. It stays with an earlier month's release and only gets fixes for it.`nIf your OpenClaw is newer than that, nothing happens until extended-stable has passed it.")
    $chkStartup.Checked = (Get-StartupTaskEnabled)
    $chkTray.Checked = $script:trayMode
    $chkNotify.Checked = $script:updateNotify

    # Overnight upgrades
    $g2 = & $mk GroupBox $dlg 12 114 560 170 "Overnight upgrades"
    $chkAuto = & $mk CheckBox $g2 12 22 250 22 "Install new OpenClaw releases at"
    $cmbHour = & $mk ComboBox $g2 265 21 90 22 $null
    $cmbHour.DropDownStyle = "DropDownList"
    for ($i = 0; $i -lt 24; $i++) { [void]$cmbHour.Items.Add((Get-Date -Hour $i -Minute 0).ToString('h tt')) }
    $cmbHour.SelectedIndex = [int]$script:cfg.autoUpgradeHour
    $lblAge1 = & $mk Label $g2 30 50 230 20 "only once a release has been out for"
    $numAge = & $mk NumericUpDown $g2 265 48 60 22 $null
    $numAge.Minimum = 0; $numAge.Maximum = 168; $numAge.Value = [int]$script:cfg.autoUpgradeMinAgeHours
    $lblAge2 = & $mk Label $g2 330 50 60 20 "hours"
    $chkRollback = & $mk CheckBox $g2 30 74 520 22 "Roll back automatically if the gateway isn't healthy afterwards"
    $chkClose = & $mk CheckBox $g2 30 98 520 22 "Close other OpenClaw programs (TUI sessions etc.) first"
    $lblAutoNote = & $mk Label $g2 12 126 405 40 "Needs the tool running (Start with Windows). Uses the same pre-flight check as Upgrade Now and skips the night if it finds a problem."
    $lblAutoNote.ForeColor = $gray; $lblAutoNote.Font = $small
    $btnAutoNow = & $mk Button $g2 425 128 120 26 "Run check now"
    Set-FlatButtonStyle $btnAutoNow
    $chkAuto.Checked = [bool]$script:cfg.autoUpgrade
    $chkRollback.Checked = [bool]$script:cfg.autoRollback
    $chkClose.Checked = [bool]$script:cfg.autoCloseOthers

    # Phone alerts
    $alertCfg = Get-AlertConfig
    $g3 = & $mk GroupBox $dlg 12 290 560 224 "Phone alerts (Discord webhook)"
    $lblHook = & $mk Label $g3 12 24 95 20 "Webhook URL:"
    $txtHook = & $mk TextBox $g3 110 21 340 22 $null
    $txtHook.UseSystemPasswordChar = $true
    $lnkHelp = & $mk LinkLabel $g3 458 24 95 20 "How to get one"
    $lblHookState = & $mk Label $g3 110 46 440 18 $(if ($alertCfg.Webhook) { "A webhook is saved (encrypted for your Windows account). Paste a new one to replace it." } else { "Not set up. Discord: Server Settings > Integrations > Webhooks > New > Copy URL." })
    $lblHookState.ForeColor = $gray; $lblHookState.Font = $small
    $evDefs = @(@('down', 'Gateway down'), @('recovered', 'Back up'), @('autofix', 'Watchdog fixes'), @('struggling', 'Struggling'),
                @('slowstart', 'Slow start-ups'), @('upgrades', 'Versions, security'), @('impact', 'Upgrade results'), @('report', 'Weekly report'),
                @('issues', 'Watched issues'), @('backup', 'Backup trouble'), @('disk', 'Low disk space'), @('channels', 'Channels and jobs'))
    $evChecks = @{}
    for ($i = 0; $i -lt $evDefs.Count; $i++) {
        $x = 12 + ($i % 4) * 137; $y = 72 + [math]::Floor($i / 4) * 24
        $c = & $mk CheckBox $g3 $x $y 135 22 $evDefs[$i][1]
        $c.Checked = [bool]$alertCfg.Events[$evDefs[$i][0]]
        $evChecks[$evDefs[$i][0]] = $c
    }
    $btnTest = & $mk Button $g3 12 152 120 26 "Send test"
    $btnRemove = & $mk Button $g3 138 152 120 26 "Remove webhook"
    Set-FlatButtonStyle $btnTest; Set-FlatButtonStyle $btnRemove
    $btnRemove.Enabled = [bool]$alertCfg.Webhook
    $lblTest = & $mk Label $g3 265 157 285 20 ""
    $lblTest.Font = $small
    $lblAlertNote = & $mk Label $g3 12 184 540 34 "The watchdog sends these too, so they arrive even when this tool isn't running. Alerts include this PC's name; the webhook URL is never logged."
    $lblAlertNote.ForeColor = $gray; $lblAlertNote.Font = $small

    # Weekly report
    $g4 = & $mk GroupBox $dlg 12 520 560 120 "Weekly report"
    $chkReport = & $mk CheckBox $g4 12 22 160 22 "Weekly health report on"
    $cmbDay = & $mk ComboBox $g4 175 21 105 22 $null
    $cmbDay.DropDownStyle = "DropDownList"
    foreach ($d in 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday') { [void]$cmbDay.Items.Add($d) }
    $cmbDay.SelectedItem = "$($script:cfg.reportDay)"
    if ($cmbDay.SelectedIndex -lt 0) { $cmbDay.SelectedIndex = 0 }
    $lblAt = & $mk Label $g4 287 24 20 20 "at"
    $cmbRepHour = & $mk ComboBox $g4 310 21 90 22 $null
    $cmbRepHour.DropDownStyle = "DropDownList"
    for ($i = 0; $i -lt 24; $i++) { [void]$cmbRepHour.Items.Add((Get-Date -Hour $i -Minute 0).ToString('h tt')) }
    $cmbRepHour.SelectedIndex = [int]$script:cfg.reportHour
    $btnRepNow = & $mk Button $g4 425 20 120 26 "Create one now"
    Set-FlatButtonStyle $btnRepNow
    $lblCopy = & $mk Label $g4 12 54 150 20 "Also save a copy in:"
    $txtFolder = & $mk TextBox $g4 165 51 290 22 "$($script:cfg.reportFolder)"
    $btnBrowse = & $mk Button $g4 462 50 83 25 "Browse..."
    Set-FlatButtonStyle $btnBrowse
    $lblRepNote = & $mk Label $g4 12 80 540 34 "Saved in ~\.openclaw\logs\reports as Markdown (Obsidian-friendly), with a notification and a Discord summary. Covers uptime, outages and causes, watchdog fixes and version changes."
    $lblRepNote.ForeColor = $gray; $lblRepNote.Font = $small
    $chkReport.Checked = [bool]$script:cfg.weeklyReport

    # Gateway watchdog
    $wdPrefs = Get-WatchdogPrefs
    $g5 = & $mk GroupBox $dlg 12 646 560 110 "Gateway watchdog"
    $chkPreempt = & $mk CheckBox $g5 12 22 352 22 "Restart the gateway early when it has been struggling for"
    $numPreempt = & $mk NumericUpDown $g5 366 22 50 22 $null
    $numPreempt.Minimum = 10; $numPreempt.Maximum = 120; $numPreempt.Increment = 5; $numPreempt.Value = [int]$wdPrefs.preemptAfterMin
    $lblPreMin = & $mk Label $g5 421 24 60 20 "minutes"
    $lblPreNote = & $mk Label $g5 12 46 540 15 "Struggling = frozen 4+ minutes out of 10. At most once every 6 hours; it's offline while it starts again."
    $lblPreNote.ForeColor = $gray; $lblPreNote.Font = $small
    $lblDisk1 = & $mk Label $g5 12 64 218 20 "Warn me when drive $env:SystemDrive has less than"
    $numDisk = & $mk NumericUpDown $g5 232 61 50 22 $null
    $numDisk.Minimum = 0; $numDisk.Maximum = 500; $numDisk.Value = [math]::Min(500, [math]::Max(0, [int]$wdPrefs.lowDiskGB))
    $lblDisk2 = & $mk Label $g5 288 64 200 20 "GB free (0 = never)"
    $chkChannels = & $mk CheckBox $g5 12 84 540 22 "Check Discord and the other channels every half hour, and scheduled jobs every 2 hours"
    $chkChannels.Checked = [bool]$wdPrefs.checkChannels
    $chkPreempt.Checked = [bool]$wdPrefs.preemptRestart
    $syncPre = { foreach ($c in @($numPreempt, $lblPreMin)) { $c.Enabled = $chkPreempt.Checked } }.GetNewClosure()
    $chkPreempt.Add_CheckedChanged($syncPre); & $syncPre

    $btnSave = & $mk Button $dlg 372 764 95 28 "Save"
    $btnCancel = & $mk Button $dlg 477 764 95 28 "Cancel"
    Set-FlatButtonStyle $btnSave $true; Set-FlatButtonStyle $btnCancel
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnCancel

    $syncAuto = { foreach ($c in @($cmbHour, $numAge, $chkRollback, $chkClose, $lblAge1, $lblAge2)) { $c.Enabled = $chkAuto.Checked } }.GetNewClosure()
    $chkAuto.Add_CheckedChanged($syncAuto); & $syncAuto
    $syncRep = { foreach ($c in @($cmbDay, $cmbRepHour, $txtFolder, $btnBrowse, $lblAt, $lblCopy)) { $c.Enabled = $chkReport.Checked } }.GetNewClosure()
    $chkReport.Add_CheckedChanged($syncRep); & $syncRep

    $lnkHelp.Add_Click({ Start-Process 'https://support.discord.com/hc/en-us/articles/228383668-Intro-to-Webhooks' })
    $btnBrowse.Add_Click({
        $fb = New-Object System.Windows.Forms.FolderBrowserDialog
        $fb.Description = "Folder for a copy of each weekly report (e.g. a folder in your Obsidian vault)"
        if ($txtFolder.Text -and (Test-Path $txtFolder.Text)) { $fb.SelectedPath = $txtFolder.Text }
        if ($fb.ShowDialog($dlg) -eq [System.Windows.Forms.DialogResult]::OK) { $txtFolder.Text = $fb.SelectedPath }
        $fb.Dispose()
    }.GetNewClosure())
    $btnTest.Add_Click({
        try {
            $url = $txtHook.Text.Trim()
            if ($url -and $url -notmatch '^https://(ptb\.|canary\.)?discord(app)?\.com/api/webhooks/\d+/[\w-]+') {
                $lblTest.ForeColor = [System.Drawing.Color]::DarkRed; $lblTest.Text = "That isn't a Discord webhook URL."; return
            }
            if (-not $url -and -not (Get-AlertConfig).Webhook) { $lblTest.ForeColor = [System.Drawing.Color]::DarkRed; $lblTest.Text = "Paste a webhook URL first."; return }
            $lblTest.ForeColor = $colorText; $lblTest.Text = "Sending..."; $dlg.Cursor = 'WaitCursor'; $dlg.Refresh()
            $res = Send-AlertNow '' 'Test from the Unofficial Upgrade Tool for OpenClaw' 'Phone alerts are set up. Gateway down / back up / auto-fix messages will arrive here.' $url
            $dlg.Cursor = 'Default'
            if ($res -eq 'sent') { $lblTest.ForeColor = [System.Drawing.Color]::Green; $lblTest.Text = "Sent -- check Discord." }
            else { $lblTest.ForeColor = [System.Drawing.Color]::DarkRed; $lblTest.Text = $res }
        } catch { $dlg.Cursor = 'Default'; $lblTest.Text = "failed: $($_.Exception.Message)" }
    }.GetNewClosure())
    $btnRemove.Add_Click({
        $txtHook.Text = ''
        $btnRemove.Tag = 'remove'
        $lblHookState.Text = "Will be removed when you click Save."
    }.GetNewClosure())
    $btnAutoNow.Add_Click({
        $a = [System.Windows.Forms.MessageBox]::Show("Run the overnight upgrade check now?`n`nIf a release is waiting and passes the same checks, OpenClaw is upgraded right away (backup, stop, install, doctor --fix, restart, then the health check).", "Run check now", "YesNo", "Question")
        if ($a -eq [System.Windows.Forms.DialogResult]::Yes) { $dlg.Tag = 'run-auto'; $btnSave.PerformClick() }
    }.GetNewClosure())
    $btnRepNow.Add_Click({ $dlg.Tag = 'report-now'; $btnSave.PerformClick() }.GetNewClosure())

    $btnSave.Add_Click({
        $url = $txtHook.Text.Trim()
        if ($url -and $url -notmatch '^https://(ptb\.|canary\.)?discord(app)?\.com/api/webhooks/\d+/[\w-]+') {
            [System.Windows.Forms.MessageBox]::Show("That doesn't look like a Discord webhook URL (https://discord.com/api/webhooks/...).", "Settings", "OK", "Warning") | Out-Null
            return
        }
        if ($txtFolder.Text.Trim() -and -not (Test-Path $txtFolder.Text.Trim() -PathType Container)) {
            [System.Windows.Forms.MessageBox]::Show("The report copy folder doesn't exist.", "Settings", "OK", "Warning") | Out-Null
            return
        }
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
    }.GetNewClosure())

    Limit-ToScreen $dlg
    $result = $dlg.ShowDialog($form)
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $script:trayMode = $chkTray.Checked -or $chkStartup.Checked
            $script:updateNotify = $chkNotify.Checked
            $script:cfg.autoUpgrade = $chkAuto.Checked
            $script:cfg.autoUpgradeHour = $cmbHour.SelectedIndex
            $script:cfg.autoUpgradeMinAgeHours = [int]$numAge.Value
            $script:cfg.autoRollback = $chkRollback.Checked
            $script:cfg.autoCloseOthers = $chkClose.Checked
            $script:cfg.weeklyReport = $chkReport.Checked
            $script:cfg.reportDay = "$($cmbDay.SelectedItem)"
            $script:cfg.reportHour = $cmbRepHour.SelectedIndex
            $script:cfg.reportFolder = $txtFolder.Text.Trim()
            Save-Prefs
            $events = [ordered]@{}
            foreach ($d in $evDefs) { $events[$d[0]] = $evChecks[$d[0]].Checked }
            $hook = $(if ($txtHook.Text.Trim()) { Protect-Webhook $txtHook.Text.Trim() } elseif ($btnRemove.Tag -eq 'remove') { '' } else { $alertCfg.Webhook })
            Save-AlertConfig $hook $events
            if ($chkStartup.Checked -ne (Get-StartupTaskEnabled)) { Set-StartupTask $chkStartup.Checked }
            # The same as in OpenClaw's own settings: then it goes on following those.
            $line = $(if ($cmbLine.SelectedIndex -eq 1) { 'extended-stable' } else { 'latest' })
            Save-WatchdogPrefs ([ordered]@{ preemptRestart = $chkPreempt.Checked; preemptAfterMin = [int]$numPreempt.Value; lowDiskGB = [int]$numDisk.Value; fullSpeed = (Get-WatchdogPrefs).fullSpeed; checkChannels = $chkChannels.Checked; releases = $(if ($line -eq (Get-ReleaseLine -OpenClaws)) { '' } else { $line }) })
            if ($script:trayMode) { $notifyIcon.Visible = $true }
            Log "Settings saved (overnight=$($script:cfg.autoUpgrade) at $($script:cfg.autoUpgradeHour), report=$($script:cfg.weeklyReport) $($script:cfg.reportDay) $($script:cfg.reportHour), webhook=$([bool]$hook), early restart=$($chkPreempt.Checked) after $([int]$numPreempt.Value) min, low disk under $([int]$numDisk.Value) GB, releases=$line)"
            if ($line -ne $lineWas) { Start-VersionCheck }
        } catch {
            Log "SETTINGS SAVE ERROR: $($_.Exception.Message)"
            [System.Windows.Forms.MessageBox]::Show("Couldn't save every setting:`n`n$($_.Exception.Message)", "Settings", "OK", "Warning") | Out-Null
        }
        if ($dlg.Tag -eq 'run-auto') { Start-AutoUpgrade $true }
        elseif ($dlg.Tag -eq 'report-now') { Start-WeeklyReport $true }
    }
    $dlg.Dispose()
}

$linkSettings.Add_Click({ try { Show-SettingsDialog } catch { Log "SETTINGS ERROR: $($_.Exception.Message)" } })
$miSettings = New-Object System.Windows.Forms.ToolStripMenuItem("Settings...")
$miSettings.Add_Click({ try { Show-MainWindow; Show-SettingsDialog } catch { Log "SETTINGS ERROR: $($_.Exception.Message)" } })
$trayMenu.Items.Insert($trayMenu.Items.IndexOf($miCheckUpdates) + 1, $miSettings)

$linkWhatsNew.Add_Click({
    if ($script:latestVersion) { Start-Process "https://github.com/openclaw/openclaw/releases/tag/v$($script:latestVersion)" }
})

$form.Add_Shown({
    try {
        Log "Shown event fired -- window should now be visible"
        if ($Tray -and -not $script:trayStartDone) {
            # Started by the logon task: straight to the tray, no window.
            $script:trayStartDone = $true
            $script:trayMode = $true
            $form.Hide()
            $form.Opacity = 1
            $notifyIcon.Visible = $true
            Log "Started hidden in the tray (-Tray)"
        } else {
            $form.Activate()
            $form.BringToFront()
        }
        Log "STEP: calling Update-GatewayStatus"
        Update-GatewayStatus
        Log "STEP: Update-GatewayStatus returned"
        Log "STEP: calling Update-BackupStats"
        Update-BackupStats
        Log "STEP: Update-BackupStats returned"
        Update-UptimeLink
        Update-WatchdogButton
        if ($script:watchdogDisabled -and $Tray -and -not $form.Visible) {
            Show-TrayBalloon "Watchdog is off" "If the gateway goes down, nothing will bring it back up. Click to open the tool and turn it on." ([System.Windows.Forms.ToolTipIcon]::Warning)
        } elseif ($script:watchdogDisabled) {
            # The exact scenario that caused a real 144-minute outage: the watchdog got manually
            # disabled, forgotten, and nothing was left trying to recover the gateway. The
            # orange gateway-label warning is persistent, but a popup right on launch is the one
            # thing hard enough to miss that it's worth interrupting for.
            [System.Windows.Forms.MessageBox]::Show(
                "The OpenClaw Gateway Watchdog is currently disabled.`n`nIf the gateway goes down, nothing will automatically bring it back up.`n`nClick 'Watchdog: OFF' to turn it back on, unless you're leaving it off on purpose.",
                "Watchdog is off", "OK", "Warning") | Out-Null
        }
        Start-VersionCheck
        try { Start-NodeCheck } catch { Log "NODE CHECK START ERROR: $($_.Exception.Message)" }
        try { Start-ToolUpdateCheck 'startup' } catch { Log "TOOL UPDATE CHECK START ERROR: $($_.Exception.Message)" }
        $updatePollTimer.Start()
        $scheduleTimer.Start()
        $btnUpgrade.Enabled = $true
        $btnUpdatePlugins.Enabled = $true
        $btnRunDoctor.Enabled = $true
        $btnRestartGateway.Enabled = $true
        $btnRollback.Enabled = $true
        $btnOpenPortal.Enabled = $true
        $btnClearCache.Enabled = $true
        $btnDiagnose.Enabled = $true
        $btnPluginTimes.Enabled = $true
        $btnToggleWatchdog.Enabled = $true
        Update-WatchdogTaskAction
        try { Initialize-WatchedIssues; Update-IssuesLink } catch { Log "WATCHED ISSUES START ERROR: $($_.Exception.Message)" }
        # First launch: opens once the version check has said whether there's an OpenClaw at all.
        if (-not $script:tourShownBefore -and $form.Visible) { $script:firstRun = $true }
        Log "Shown handler completed"
    } catch {
        Log "SHOWN HANDLER ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
        Log "$($_.ScriptStackTrace)"
        $lblStatus.Text = "Startup check failed -- see upgrade-gui.log. Buttons enabled anyway."
        $lblStatus.ForeColor = [System.Drawing.Color]::Red
        $btnUpgrade.Enabled = $true
        $btnUpdatePlugins.Enabled = $true
        $btnRunDoctor.Enabled = $true
        $btnRestartGateway.Enabled = $true
        $btnRollback.Enabled = $true
        $btnOpenPortal.Enabled = $true
        $btnClearCache.Enabled = $true
        $btnDiagnose.Enabled = $true
        $btnPluginTimes.Enabled = $true
        $btnToggleWatchdog.Enabled = $true
    }
})

# Background work runs in an in-process Runspace (PowerShell SDK), not Start-Job: confirmed
# live that Start-Job's child process hangs the instant it tries to spawn cmd.exe itself (even
# a harmless --dry-run never returned), something specific to that job/process boundary. A
# Runspace stays in this already-elevated, already-console-hidden process and doesn't have
# that problem. It's off the UI thread, so the window
# stays responsive and we can poll its output live.
function Start-BackgroundScript([string]$ScriptText, [object[]]$ArgumentList) {
    $ps = [powershell]::Create()
    $ps.AddScript($ScriptText) | Out-Null
    foreach ($a in $ArgumentList) { $ps.AddArgument($a) | Out-Null }
    # BeginInvoke needs a typed, completed (empty) input collection here -- passing $null for
    # input is ambiguous between its overloads and throws "Cannot find an overload".
    $inputCollection = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $inputCollection.Complete()
    $outputCollection = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $asyncResult = $ps.BeginInvoke($inputCollection, $outputCollection)
    try { [OCTool.Keeper]::Watch($asyncResult) } catch {}   # full speed for the programs it starts
    [PSCustomObject]@{ PS = $ps; Async = $asyncResult; Output = $outputCollection; NextIndex = 0 }
}


# `openclaw ...` has a known bug all session: it prints its real output fine, then a node
# grandchild keeps stdout open so the process never exits on its own, hanging a plain
# `& openclaw ...` call. This runs it with CreateNoWindow + a hard timeout+taskkill instead,
# and the caller gets a real exit code. Embedded as literal text (single-quoted here-string)
# in each script below so the Runspace -- a separate script, not a closure -- has its own copy.
$invokeOpenClawCommandSrc = @'
function Invoke-OpenClawCommand([string]$argsLine, [int]$timeoutSec = 300) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c openclaw $argsLine"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $started = Get-Date
    $p.Start() | Out-Null
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($timeoutSec * 1000)) {
        $null = Stop-ProcessTreeSince $p.Id $started
        # Fire-and-forget, not -Wait: waiting for taskkill itself to finish can reintroduce an
        # unbounded block if the target is stuck in a kernel-level I/O wait. That once froze the GUI for minutes;
        # here it would just make a background job's own timeout take much longer than advertised.
        try { Start-Process taskkill -ArgumentList "/T","/F","/PID",$p.Id -NoNewWindow -ErrorAction SilentlyContinue } catch {}
        return [PSCustomObject]@{ Success = $false; Output = "TIMED OUT after ${timeoutSec}s (process tree killed)"; ExitCode = -1 }
    }
    # Before reading output: a leftover child still holding stdout would block ReadToEnd forever.
    $null = Stop-ProcessTreeSince $p.Id $started
    $out = $outTask.GetAwaiter().GetResult()
    $err = $errTask.GetAwaiter().GetResult()
    return [PSCustomObject]@{ Success = ($p.ExitCode -eq 0); Output = ($out + $err); ExitCode = $p.ExitCode }
}

# The external "OpenClaw Gateway Watchdog" task polls every 5 min and auto-restarts the gateway
# if it looks down for 8+ min -- it has no way to know a long operation like this one is taking
# it down on purpose, and this install's own history (see the parent vault note) documents the
# watchdog actively interrupting an in-progress repair/migration more than once. Every job that
# takes the gateway down for a meaningful stretch pauses it first and restores it in a `finally`
# block, so it comes back even if the job fails partway through -- never left disabled by an
# aborted run.
# The gateway goes down and up on purpose in a run. The watchdog of v1.21.0 and later waits by itself meanwhile:
# the file says what is going on, and Windows drops the mutex when this program ends, however it ends. So after
# a restart of the PC in the middle of an upgrade the watchdog takes over again. An older one is switched off.
function Suspend-GatewayWatchdog([string]$What = 'a run of the upgrade tool') {
    try {
        $t = Get-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop
        if ($t.State -eq "Disabled") { return $false }
        $name = 'Global\OpenClawUpgradeToolAtWork'
        try {
            if (Select-String -LiteralPath "$env:USERPROFILE\.openclaw\gateway-watchdog.ps1" -Pattern $name -SimpleMatch -Quiet -ErrorAction Stop) {
                $m = New-Object System.Threading.Mutex($false, $name)
                [IO.File]::WriteAllText("$env:USERPROFILE\.openclaw\upgrade-tool-at-work.json", (ConvertTo-Json -InputObject @{ what = $What; at = (Get-Date).ToString('s') } -Compress))
                [AppDomain]::CurrentDomain.SetData('OpenClawUpgradeToolAtWork', $m)   # not this runspace's: that can end first
                return $true
            }
        } catch {}
        Disable-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop | Out-Null
        return $true
    } catch {}
    return $false
}
function Resume-GatewayWatchdog {
    $m = [AppDomain]::CurrentDomain.GetData('OpenClawUpgradeToolAtWork')
    if ($m) {
        try { [IO.File]::Delete("$env:USERPROFILE\.openclaw\upgrade-tool-at-work.json") } catch {}
        [AppDomain]::CurrentDomain.SetData('OpenClawUpgradeToolAtWork', $null); $m.Dispose(); return
    }
    try { Enable-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop | Out-Null } catch {}
}
'@ + $openClawProcSrc + @'

# When the gateway began to listen again. Doctor can start it long before doctor itself is done.
$script:PortUpAt = $null
function Update-PortClock { if (-not (Test-GatewayPort)) { $script:PortUpAt = $null } elseif (-not $script:PortUpAt) { $script:PortUpAt = Get-Date } }
# CPU seconds and MB read and written so far by a command and everything it started, by process.
function Get-TreeUse([int]$RootId, [datetime]$Since) {
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CreationDate -ge $Since.AddSeconds(-2) }); $use = @{}
    $ids = New-Object System.Collections.Generic.List[int]; $ids.Add($RootId)
    for ($i = 0; $i -lt $ids.Count; $i++) {
        foreach ($p in $all) {
            if ([int]$p.ParentProcessId -eq $ids[$i] -and -not $ids.Contains([int]$p.ProcessId)) { $ids.Add([int]$p.ProcessId) }
            if ([int]$p.ProcessId -eq $ids[$i]) { $use[$ids[$i]] = @((($p.KernelModeTime + $p.UserModeTime) / 1e7), (($p.ReadTransferCount + $p.WriteTransferCount) / 1MB)) }
        }
    }
    $use
}
# What it did between two of those: is it working, or waiting for something?
function Format-TreeUse($Before, $After, [double]$Sec) {
    $cpu = 0.0; $mb = 0.0
    foreach ($k in $After.Keys) { $o = $(if ($Before.ContainsKey($k)) { $Before[$k] } else { @(0, 0) }); $cpu += [math]::Max(0, $After[$k][0] - $o[0]); $mb += [math]::Max(0, $After[$k][1] - $o[1]) }
    $cores = $cpu / [math]::Max(1, $Sec)
    if ($cores -ge 0.2) { "working: {0:N1} processor cores and {1:N0} MB of disk use since the last line like this" -f $cores, $mb }
    elseif ($mb -ge 20) { "working on the disk: {0:N0} MB since the last line like this" -f $mb }
    else { "mostly waiting: hardly any processor or disk use since the last line like this" }
}

# Like Invoke-OpenClawCommand, but for steps that can legitimately run a long database migration
# (doctor --fix). Real incident: doctor was force-killed at a fixed 20 min while it held OpenClaw's
# offline-maintenance lock, leaving the migration half done; the gateway then had to redo it and
# took another ~28 min. Past $softSec this keeps waiting (with a note every minute) instead of
# killing it, up to $hardSec. With $StopOthers it also closes, every 15s, any other OpenClaw CLI/TUI
# process that starts up -- an auto-relaunching agent seat grabbing the database is exactly what
# stalled that migration in the first place. Its output goes to the output stream line by line, as it
# comes (it used to be shown at the end, after minutes of nothing), so call it on its own line (not
# `$x = ...`) and read the result from $script:PatientResult; don't print its Output again.
# doctor's own steps ("Doctor: Config repairs") and how long each took, longest first. Plain words for the ones
# whose work is known; the others keep OpenClaw's name for them.
function Get-LongSteps($Steps, [int]$MinSec = 10, [int]$Top = 4) {
    $plain = @{ 'Config repairs' = 'settings and plugin updates'; 'maintenance finish' = 'starting the gateway again'; 'maintenance begin' = 'making sure nothing else uses the data'; 'Chat history' = 'checking the chat history'; 'Database engines' = 'checking the databases' }
    foreach ($k in @($Steps.Keys | Sort-Object { -$Steps[$_] } | Where-Object { $Steps[$_] -ge $MinSec } | Select-Object -First $Top)) { [pscustomobject]@{ name = $(if ($plain[$k]) { $plain[$k] } else { "'$k'" }); sec = [math]::Round($Steps[$k]) } }
}
function Invoke-OpenClawCommandPatient([string]$argsLine, [int]$softSec, [int]$hardSec, [bool]$StopOthers) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "cmd.exe"
    $psi.Arguments = "/c openclaw $argsLine"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $start = Get-Date
    $p.Start() | Out-Null
    $rd = @($p.StandardOutput, $p.StandardError); $next = @($rd[0].ReadLineAsync(), $rd[1].ReadLineAsync())
    $text = New-Object System.Text.StringBuilder; $quiet = New-Object System.Collections.ArrayList
    $lastLine = $start; $lastNote = $start; $lastSweep = $start; $drain = $null; $use = @{}; $used = @{}; $steps = @{}; $step = ''; $stepAt = $start
    while ($true) {
        $got = $false
        foreach ($i in 0, 1) {
            while ($next[$i] -and $next[$i].IsCompleted) {
                $x = $(try { $next[$i].Result } catch { $null })
                if ($null -eq $x) { $next[$i] = $null; break }
                $next[$i] = $rd[$i].ReadLineAsync(); $got = $true; [void]$text.AppendLine($x)
                if (-not $x.Trim()) { continue }
                $now = Get-Date
                $label = ($x -replace '[^\w\s.,:()''"/@&%-]', ' ' -replace '-{3,}', ' ' -replace '\s+', ' ').Trim()
                if ($label) {
                    if (($now - $lastLine).TotalSeconds -ge 10) { [void]$quiet.Add([pscustomobject]@{ Sec = ($now - $lastLine).TotalSeconds; Label = $(if ($label.Length -gt 60) { $label.Substring(0, 57) + '...' } else { $label }) }) }
                    $lastLine = $now
                }
                # "Doctor: Config repairs", and every 10 seconds "Doctor: Config repairs (20s elapsed)", also for the step around it.
                if ($x -match '^\s*Doctor: (.+?)\s*$' -and $Matches[1] -notmatch '\(\d+s elapsed\)$') { if ($step) { $steps[$step] += ($now - $stepAt).TotalSeconds }; $step = $Matches[1]; $stepAt = $now }
                Write-Output "  $x"
            }
        }
        $now = Get-Date; $el = ($now - $start).TotalSeconds
        if ($p.HasExited) {
            # A child it left behind can hold its output open forever: closed, then a last look at what's there.
            if (-not $drain) { $null = Stop-ProcessTreeSince $p.Id $start; $drain = $now.AddSeconds(5) }
            if ((-not $next[0] -and -not $next[1]) -or $now -ge $drain) { break }
            Start-Sleep -Milliseconds 50; continue
        }
        if ($el -ge $hardSec) {
            $null = Stop-ProcessTreeSince $p.Id $start
            try { Start-Process taskkill -ArgumentList "/T","/F","/PID",$p.Id -NoNewWindow -ErrorAction SilentlyContinue } catch {}
            Write-Output "  TIMED OUT after $([int]($hardSec/60)) min (process tree killed)"
            $script:PatientResult = [PSCustomObject]@{ Success = $false; Output = "$text"; ExitCode = -1 }
            return
        }
        if (($now - $lastSweep).TotalSeconds -ge 15) {
            $lastSweep = $now
            if ($StopOthers) { foreach ($s in @(Stop-OpenClawCliProcesses)) { Write-Output "  Closed OpenClaw $s -- it would block the database migration." } }
        }
        if (($now - $lastNote).TotalSeconds -ge 60) {
            $sec = ($now - $lastNote).TotalSeconds; $lastNote = $now
            $msg = "  ...still running ($([int]($el/60)) min)"
            try { $used = Get-TreeUse $p.Id $start; $msg += ", $(Format-TreeUse $use $used $sec)"; $use = $used } catch {}
            if ($el -ge $softSec) { $msg += " -- longer than usual; OpenClaw is most likely still migrating its database, so this keeps waiting (up to $([int]($hardSec/60)) min) rather than interrupting it" }
            Write-Output $msg
        }
        Update-PortClock
        if (-not $got) { Start-Sleep -Milliseconds 300 }
    }
    $end = Get-Date
    if (($end - $lastLine).TotalSeconds -ge 10) { [void]$quiet.Add([pscustomobject]@{ Sec = ($end - $lastLine).TotalSeconds; Label = '' }) }
    $top = @($quiet | Sort-Object Sec -Descending | Select-Object -First 3 | ForEach-Object { (Format-Took $_.Sec) + $(if ($_.Label) { " before '$($_.Label)'" } else { ' at the end' }) })
    if ($step) { $steps[$step] += ($end - $stepAt).TotalSeconds }
    $long = @(Get-LongSteps $steps)
    if ($long) { Write-Output "  openclaw $argsLine took $(Format-Took ($end - $start).TotalSeconds). The longest steps: $(@($long | ForEach-Object { "$($_.name) $(Format-Took $_.sec)" }) -join ', ')." }
    elseif ($top) { Write-Output "  openclaw $argsLine took $(Format-Took ($end - $start).TotalSeconds). Longest without a word: $($top -join '; ')." }
    $script:PatientResult = [PSCustomObject]@{ Success = ($p.ExitCode -eq 0); Output = "$text"; ExitCode = $p.ExitCode; Steps = $long }
}

# Starts the gateway's task, unless doctor --fix has the gateway running again already ($Since: when it was
# stopped). A second one would only find the first and stop again. Windows doesn't prevent that when the task runs
# a script that returns at once.
function Start-GatewayTask([string]$TaskName, [datetime]$Since) {
    if ((Test-GatewayPort) -or (Test-GatewayProcessAlive $Since)) { Write-Output "Doctor has already started the gateway again."; return }
    Write-Output "Starting scheduled task '$TaskName'..."
    try { Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop } catch { Write-Output "  Start-ScheduledTask reported: $($_.Exception.Message)" }
}

# Polls for the gateway port. Up to $softSec it behaves like the old fixed 5-minute wait; past that
# it keeps waiting as long as a gateway process is actually alive (it's almost always finishing an
# offline database migration -- confirmed live: ~28 min after an interrupted doctor run) up to
# $hardSec, and only gives up early if no gateway process exists at all. Result in $script:GatewayUp.
function Wait-GatewayPort([int]$softSec, [int]$hardSec, [bool]$StopOthers) {
    $start = Get-Date
    $lastNote = $start; $lastSweep = $start.AddMinutes(-1)
    $script:GatewayUp = $false
    while ($true) {
        Update-PortClock
        if ($script:PortUpAt) { $script:GatewayUp = $true; return }
        $el = ((Get-Date) - $start).TotalSeconds
        if ($el -ge $hardSec) { return }
        if ($StopOthers -and ((Get-Date) - $lastSweep).TotalSeconds -ge 5) {
            $lastSweep = Get-Date
            foreach ($s in @(Stop-OpenClawCliProcesses)) { Write-Output "  Closed OpenClaw $s -- it would block the gateway's startup migration." }
        }
        if ($el -ge $softSec) {
            if (-not (Test-GatewayProcessAlive)) { Write-Output "  No gateway process is running any more -- giving up."; return }
            if (((Get-Date) - $lastNote).TotalSeconds -ge 60) {
                $lastNote = Get-Date
                Write-Output "  ...gateway process is running but not listening yet ($([int]($el/60)) min) -- most likely finishing a database migration; still waiting (up to $([int]($hardSec/60)) min)"
            }
            Start-Sleep -Seconds 10
        } else {
            Start-Sleep -Seconds 1
            if (((Get-Date) - $lastNote).TotalSeconds -ge 15) { $lastNote = Get-Date; Write-Output "  ...still waiting ($([int]((Get-Date) - $start).TotalSeconds)s elapsed)" }
        }
    }
}
'@

# --- What an upgrade did, for going back ------------------------------------------------------------
# An upgrade can change OpenClaw's databases so that an older OpenClaw refuses them. Each database says
# from which format on it can be read (its "reader floor": docs, reference/database-schemas/versioning),
# and each release which formats it knows (package.json, openclaw.schemaVersions; npm shows it too). So
# whether an older version can take over the data as it is, is known before anything is stopped. If it
# can't, the backup made right before that upgrade goes back with it.
# One line of JSON per upgrade or roll-back in ~\.openclaw\logs\upgrade-history.jsonl.
$upgradeHistorySrc = @'
function Invoke-NodeScript([string]$Js, [string[]]$NodeArgs) {
    $ErrorActionPreference = 'Continue'
    $f = Join-Path ([IO.Path]::GetTempPath()) "openclaw-tool-$([guid]::NewGuid().ToString('N')).js"
    try { [IO.File]::WriteAllText($f, $Js); "$(& node.exe --no-warnings $f @NodeArgs 2>$null)" } catch { '' } finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}
# @{ state = 42; agent = 43 }: the format an OpenClaw must know to read the databases in $Dir. Safe while the
# gateway runs: it never opens a database in a way that touches it or the files next to it.
function Get-DatabaseFloors([string]$Dir = (Join-Path $env:USERPROFILE '.openclaw')) {
    $r = @{}
    $o = Invoke-NodeScript @"
const { DatabaseSync } = require('node:sqlite'), { pathToFileURL } = require('url'), fs = require('fs'), path = require('path'), os = require('os');
const dir = process.argv[2], r = {};
const size = f => { try { return fs.statSync(f).size; } catch { return 0; } };
function copy(from, to) {
  const a = fs.openSync(from, 'r'), b = fs.openSync(to, 'w'), buf = Buffer.alloc(1 << 22);
  try { for (let n; (n = fs.readSync(a, buf)); ) fs.writeSync(b, buf, 0, n); } finally { fs.closeSync(a); fs.closeSync(b); }
}
function read(name, options, floor, content) {
  const d = new DatabaseSync(name, options), one = q => { try { return q && d.prepare(q).get(); } catch {} };
  try {
    let v = d.prepare('pragma user_version').get().user_version; const f = one(floor), c = one(content);
    if (c && Number(c.v) > v) v = Number(c.v);
    return f && f.v != null ? Number(f.v) : v;
  } finally { d.close(); }
}
function look(key, file, ...queries) {
  if (!size(file)) return;
  let v, tmp;
  // What a gateway that was ended had not yet moved from the journal into the database counts too. The
  // journal is only read together with a copy: opening the original would change the files next to it.
  if (size(file + '-wal') > 32 && size(file) + size(file + '-wal') < 1e9) try {
    tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'openclaw-tool-')); const t = path.join(tmp, 'copy');
    copy(file, t); copy(file + '-wal', t + '-wal'); v = read(t, {}, ...queries);
  } catch {} finally { if (tmp) try { fs.rmSync(tmp, { recursive: true, force: true, maxRetries: 5 }); } catch {} }
  if (!(v > 0)) try { const u = pathToFileURL(file); u.search = '?immutable=1'; v = read(u, { readOnly: true }, ...queries); } catch {}
  if (v > 0 && !(r[key] >= v)) r[key] = v;
}
look('state', path.join(dir, 'state', 'openclaw.sqlite'), "select min_reader v from config_machine_state where state_key='state.schema.contentVersion'", "select value_json v from config_machine_state where state_key='state.schema.contentVersion'");
let agents = []; try { agents = fs.readdirSync(path.join(dir, 'agents')); } catch {}
for (const a of agents) look('agent', path.join(dir, 'agents', a, 'agent', 'openclaw-agent.sqlite'), "select min_reader v from schema_meta where meta_key='primary'");
console.log(JSON.stringify(r));
"@ @($Dir)
    try { $j = $o | ConvertFrom-Json; foreach ($k in 'state', 'agent') { if ($j.$k) { $r[$k] = [int]$j.$k } } } catch {}
    $r
}
# The formats the OpenClaw in $Dir knows; $null for one from before they were declared.
function Get-SchemaSupport([string]$Dir) { try { $s = (Get-Content -LiteralPath "$Dir\package.json" -Raw -ErrorAction Stop | ConvertFrom-Json).openclaw.schemaVersions; if ($s.state -or $s.agent) { return $s } } catch {}; $null }
# Why an OpenClaw that knows $Support can't read databases with $Floors; '' if it can (or nothing says it can't).
function Get-UnreadableReason($Support, $Floors) {
    if (-not $Support -or -not $Floors) { return '' }
    (@(foreach ($k in 'state', 'agent') { if ($Floors.$k -and $Support.$k -and [int]$Floors.$k -gt [int]$Support.$k) { "$(if ($k -eq 'agent') { "the agents' databases need" } else { 'the main database needs' }) format $($Floors.$k) now, and it knows up to $($Support.$k)" } }) -join '; ')
}
function Get-UpgradeHistoryFile { Join-Path $env:USERPROFILE '.openclaw\logs\upgrade-history.jsonl' }
# Oldest first. A run writes its line twice: right after the switch, and complete at the end.
function Read-UpgradeHistory {
    $all = [ordered]@{}
    try { foreach ($l in [IO.File]::ReadAllLines((Get-UpgradeHistoryFile))) { try { $e = $l | ConvertFrom-Json; if ($e.id) { $all["$($e.id)"] = $e } } catch {} } } catch {}
    @($all.Values)
}
function Write-UpgradeHistory([hashtable]$Entry) {
    try {
        $f = Get-UpgradeHistoryFile; $d = Split-Path $f; if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
        [IO.File]::AppendAllText($f, (ConvertTo-Json -InputObject $Entry -Depth 4 -Compress) + "`r`n")
    } catch {}
}
# Before each change of its databases' format, OpenClaw saves a full copy next to them, and those stay. On the
# PC this was written on they were 211 of the 320 MB in a backup. Its manual says to leave them out if there's
# a separate backup from before each upgrade, and there is. Older versions don't know the option.
function Get-BackupOptions { try { if (Select-String -LiteralPath "$env:APPDATA\npm\node_modules\openclaw\docs\cli\backup.md" -Pattern '--exclude-migration-backups' -SimpleMatch -Quiet -ErrorAction Stop) { return ' --exclude-migration-backups' } } catch {}; '' }
# Which OpenClaw made a backup: in the list at its very end, so this unpacks all of it (a second or two).
function Get-BackupVersion([string]$File) {
    Invoke-NodeScript @"
const fs = require('fs'), zlib = require('zlib'); let head = Buffer.alloc(0), skip = 0, size = 0, got = null;
const s = fs.createReadStream(process.argv[2]).pipe(zlib.createGunzip());
s.on('error', () => process.exit(1)).on('data', d => {
  while (d.length) {
    if (skip) { const n = Math.min(skip, d.length); if (got) got.push(d.subarray(0, n)); skip -= n; d = d.subarray(n);
      if (!skip && got) { console.log(JSON.parse(Buffer.concat(got).toString('utf8', 0, size)).runtimeVersion || ''); process.exit(0); } continue; }
    const n = Math.min(512 - head.length, d.length); head = Buffer.concat([head, d.subarray(0, n)]); d = d.subarray(n);
    if (head.length < 512) continue;
    const name = head.toString('latin1', 0, 100).replace(/\0.*/s, '');
    size = head[124] & 0x80 ? Number(head.readBigUInt64BE(128)) : parseInt(head.toString('latin1', 124, 136).replace(/\0.*/s, '').trim() || '0', 8);
    skip = Math.ceil(size / 512) * 512; got = /^[^/]+\/manifest\.json`$/.test(name) && size ? [] : null; head = Buffer.alloc(0);
  }
});
"@ @($File)
}
function ConvertTo-Release([string]$s) { if ($s -match '(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" } }
# What going back to $To takes. Needed: 'no' (it can read the data as it is), 'yes' (it can't: $Why), or
# 'unknown' (it doesn't say). Backup: from before the upgrade, or the newest that version or an older one made.
function Get-RollbackPlan([string]$To, $Support = $null, [string]$BackupDir = (Join-Path $env:USERPROFILE 'OpenClawBackups')) {
    $p = [pscustomobject]@{ To = $To; Needed = 'unknown'; Why = ''; Backup = ''; At = $null }
    $e = @(Read-UpgradeHistory | Where-Object { "$($_.from)" -eq $To -and "$($_.to)" -ne $To })
    $old = "$env:APPDATA\npm\.openclaw-previous\node_modules\openclaw"
    try { if (-not $Support -and "$((Get-Content -LiteralPath "$old\package.json" -Raw -ErrorAction Stop | ConvertFrom-Json).version)" -eq $To) { $Support = Get-SchemaSupport $old } } catch {}
    if (-not $Support -and $e) { $Support = $e[-1].support }
    $f = Get-DatabaseFloors
    if ($Support -and $f.Count) { $p.Why = Get-UnreadableReason $Support $f; $p.Needed = $(if ($p.Why) { 'yes' } else { 'no' }) }
    if ($p.Needed -eq 'no') { return $p }
    $p.Backup = "$(@($e | ForEach-Object { "$($_.backup)" } | Where-Object { $_ -and (Test-Path -LiteralPath $_) })[-1])"
    if (-not $p.Backup) {
        foreach ($b in @(Get-ChildItem -LiteralPath $BackupDir -Filter '*-openclaw-backup.tar.gz' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 8)) {
            $v = ConvertTo-Release (Get-BackupVersion $b.FullName)
            if ($v -and $v -le (ConvertTo-Release $To)) { $p.Backup = $b.FullName; break }
        }
    }
    if ($p.Backup) { $p.At = (Get-Item -LiteralPath $p.Backup).LastWriteTime }
    $p
}
# What restores and roll-backs set aside: folders next to .openclaw, each with a note of what it is (_about.json).
# Needs: the OpenClaw version its data needs, if the installed one can't read it; Data: $false with only workspace files left.
function Get-SetAside([string]$Name = '.openclaw-before-restore-*') {
    foreach ($d in @(Get-ChildItem -LiteralPath $env:USERPROFILE -Directory -Force -Filter $Name -ErrorAction SilentlyContinue)) {
        if ($d.Name -notmatch '^\.openclaw-before-restore-(\d{4}-\d\d-\d\d)_(\d\d)(\d\d)(\d\d)$') { continue }
        $at = [datetime]"$($Matches[1])T$($Matches[2]):$($Matches[3]):$($Matches[4])"; $a = $null
        try { $a = Get-Content -LiteralPath "$($d.FullName)\_about.json" -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
        [pscustomobject]@{ Kind = 'aside'; Name = $d.Name; Path = $d.FullName; At = $at; Bytes = [double]$a.bytes; Version = "$($a.version)"; By = "$($a.by)"
                           Workspace = @($a.workspace | Where-Object { $_ }); Added = @($a.added | Where-Object { $_ }); Data = (Test-Path -LiteralPath "$($d.FullName)\openclaw.json") -or (Test-Path -LiteralPath "$($d.FullName)\state") }
    }
}
function Get-SetAsideNeeds($Aside, [string]$PackageDir = (Join-Path $env:APPDATA 'npm\node_modules\openclaw')) {
    $why = Get-UnreadableReason (Get-SchemaSupport $PackageDir) (Get-DatabaseFloors $Aside.Path)
    [pscustomobject]@{ Why = $why; Version = $(if ($why) { $Aside.Version } else { '' }) }
}
# How long the gateway was offline for the last upgrades; $null without any.
function Get-UsualOffline([int]$Last = 5) {
    $all = @(Read-UpgradeHistory | Where-Object { "$($_.kind)" -eq 'upgrade' -and [double]$_.offlineSec -gt 0 } | Select-Object -Last $Last | ForEach-Object { [double]$_.offlineSec })
    if (-not $all) { return $null }
    $s = @($all | Sort-Object)
    [pscustomobject]@{ Count = $all.Count; Sec = $s[[int][math]::Floor(($s.Count - 1) / 2)]; Min = $s[0]; Max = $s[-1]; Last = $all[-1] }
}
'@
. ([scriptblock]::Create($upgradeHistorySrc))

# --- A new OpenClaw next to the current one ---------------------------------------------------------
# npm install -g needs the gateway stopped and takes a minute and a half here (45,000 files). So npm
# installs the new version into a folder of its own next to the current one while the gateway keeps
# running; with the gateway stopped, the two folders only change places (0.3 seconds). The replaced
# version is kept: going back to it needs no download. OpenClaw's own updater works in the same way.
# <npm's global folder>\.openclaw-next          being installed (node_modules\openclaw, and npm's launchers)
#                      \.openclaw-previous      the version it replaced, with kept.json
#                      \.openclaw-previous-old  the one before that, until the new one is in place
$packageSwapSrc = @'
function Remove-Folder([string]$Path) { if ($Path -and (Test-Path -LiteralPath $Path)) { & cmd.exe /d /c rd /s /q "\\?\$Path" 2>$null | Out-Null } }
# '' unless a whole OpenClaw is there.
function Get-PackageVersion([string]$Dir) {
    try { if (Test-Path -LiteralPath "$Dir\openclaw.mjs") { return "$((Get-Content -LiteralPath "$Dir\package.json" -Raw -ErrorAction Stop | ConvertFrom-Json).version)" } } catch {}
    ''
}
# Where npm keeps the global OpenClaw. $null if it isn't an ordinary npm install (a linked source
# folder, another package manager): that one is left to npm.
function Get-OpenClawPackage {
    $prefix = "$(& cmd.exe /d /c 'npm prefix -g 2>nul' | Select-Object -Last 1)".Trim()
    if (-not $prefix -or -not (Test-Path -LiteralPath $prefix -PathType Container)) { return $null }
    $dir = Join-Path $prefix 'node_modules\openclaw'
    $i = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    if (-not $i -or ($i.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $null }
    $v = Get-PackageVersion $dir
    if (-not $v) { return $null }
    [pscustomobject]@{ Prefix = $prefix; Dir = $dir; Version = $v; Next = "$prefix\.openclaw-next"; Previous = "$prefix\.openclaw-previous"; Older = "$prefix\.openclaw-previous-old" }
}
function Get-NodeMajor { "$(& node.exe --version 2>$null)" -replace '^v?(\d+).*$', '$1' }
# Is $Version the one that was kept, whole, and from the same major Node.js (its compiled parts depend on that)?
function Test-KeptPackage($Pkg, [string]$Version) {
    try { $k = Get-Content -LiteralPath "$($Pkg.Previous)\kept.json" -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return $false }
    "$($k.version)" -eq $Version -and "$($k.node)" -eq (Get-NodeMajor) -and (Get-PackageVersion "$($Pkg.Previous)\node_modules\openclaw") -eq $Version
}
function Start-PackageInstall($Pkg, [string]$Version) {
    if ($Version -notmatch '^[\w.+-]+$') { throw "'$Version' isn't a version" }
    Remove-Folder $Pkg.Next
    New-Item -ItemType Directory -Force -Path $Pkg.Next | Out-Null
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'cmd.exe'
    $psi.Arguments = "/d /s /c `"npm install -g --prefix `"$($Pkg.Next)`" --allow-scripts=openclaw `"openclaw@$Version`" 2>&1`""
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    [pscustomobject]@{ P = $p; Started = (Get-Date); Out = $p.StandardOutput.ReadToEndAsync() }
}
# Waits for it, and starts the new version once: what can't run here is found out before anything is stopped.
function Complete-PackageInstall($Pkg, $Install, [string]$Version, [int]$MaxMin = 30) {
    $r = [pscustomobject]@{ Error = ''; Output = ''; Version = ''; Sec = 0 }
    $left = [int][math]::Max(1000, ($Install.Started.AddMinutes($MaxMin) - (Get-Date)).TotalMilliseconds)
    if (-not $Install.P.WaitForExit($left)) { $null = Stop-ProcessTreeSince $Install.P.Id $Install.Started; $r.Error = "npm wasn't done after $MaxMin minutes"; return $r }
    $null = Stop-ProcessTreeSince $Install.P.Id $Install.Started
    if ($Install.Out.Wait(5000)) { $r.Output = $Install.Out.Result }
    $r.Sec = ($Install.P.ExitTime - $Install.Started).TotalSeconds
    if ($Install.P.ExitCode -ne 0) { $r.Error = "npm couldn't download or install openclaw@$Version (exit $($Install.P.ExitCode))"; return $r }
    $dir = "$($Pkg.Next)\node_modules\openclaw"; $r.Version = Get-PackageVersion $dir
    if (-not $r.Version -or ($Version -match '^\d' -and $r.Version -ne $Version)) { $r.Error = "npm reported success, but openclaw@$Version isn't there"; return $r }
    $said = "$(& node.exe "$dir\openclaw.mjs" --version 2>&1 | Out-String)".Trim()
    if (-not $said.Contains($r.Version)) { $r.Error = "OpenClaw $($r.Version) doesn't start here: $(($said -split "`r?`n" | Select-Object -Last 3) -join ' ')" }
    $r
}
# A folder can't be moved while a program uses something in it, or a virus scanner has just opened it.
function Move-Folder([string]$From, [string]$To, [int]$Sec = 30) {
    for ($end = (Get-Date).AddSeconds($Sec); ; ) {
        try { [IO.Directory]::Move($From, $To); return }
        catch { if ((Get-Date) -ge $end) { throw "$From can't be moved, something is using it ($($_.Exception.InnerException.Message.Trim()))" }; Start-Sleep -Milliseconds 500 }
    }
}
function Copy-Launchers([string]$From, [string]$To) {
    foreach ($f in @(Get-ChildItem -LiteralPath $From -File -Force | Where-Object { $_.BaseName -eq 'openclaw' -and $_.Extension -in '', '.cmd', '.ps1' })) { Copy-Item -LiteralPath $f.FullName -Destination "$To\$($f.Name)" -Force -ErrorAction Stop }
}
# Puts what's in Next in place of the current version, which goes to Previous. Returns '' or what went
# wrong, and then everything is where it was.
function Switch-Package($Pkg, [int]$Sec = 30) {
    $did = New-Object System.Collections.Generic.Stack[string]
    try {
        if (Test-Path -LiteralPath $Pkg.Previous) { Remove-Folder $Pkg.Older; Move-Folder $Pkg.Previous $Pkg.Older $Sec; $did.Push('older') }
        New-Item -ItemType Directory -Force -Path "$($Pkg.Previous)\node_modules" | Out-Null; $did.Push('made')
        Copy-Launchers $Pkg.Prefix $Pkg.Previous
        Move-Folder $Pkg.Dir "$($Pkg.Previous)\node_modules\openclaw" $Sec; $did.Push('out')
        Move-Folder "$($Pkg.Next)\node_modules\openclaw" $Pkg.Dir $Sec; $did.Push('in')
        Copy-Launchers $Pkg.Next $Pkg.Prefix
        ConvertTo-Json @{ version = $Pkg.Version; node = (Get-NodeMajor); at = (Get-Date).ToString('s') } | Set-Content -LiteralPath "$($Pkg.Previous)\kept.json" -Encoding ASCII
        ''
    } catch { $why = $_.Exception.Message; $bad = Undo-Switch $Pkg $did $Sec; "$why$(if ($bad) { ". Putting it back failed too: $bad" })" }
}
function Undo-Switch($Pkg, $Did, [int]$Sec = 30) {
    try {
        while ($Did.Count) {
            switch ($Did.Pop()) {
                'in'    { Move-Folder $Pkg.Dir "$($Pkg.Next)\node_modules\openclaw" $Sec }
                'out'   { Move-Folder "$($Pkg.Previous)\node_modules\openclaw" $Pkg.Dir $Sec; Copy-Launchers $Pkg.Previous $Pkg.Prefix }
                'made'  { Remove-Folder $Pkg.Previous }
                'older' { Move-Folder $Pkg.Older $Pkg.Previous $Sec }
            }
        }
        ''
    } catch { $_.Exception.Message }
}
# After a switch that worked but shouldn't stay.
function Undo-WholeSwitch($Pkg) {
    $d = New-Object System.Collections.Generic.Stack[string]
    foreach ($x in $(if (Test-Path -LiteralPath $Pkg.Older) { 'older' }), 'made', 'out', 'in') { if ($x) { $d.Push($x) } }
    Undo-Switch $Pkg $d
}
# The kept version is asked for again: what's needed of it goes where npm would have put it.
function Restore-KeptPackage($Pkg) { Remove-Folder $Pkg.Next; Move-Folder $Pkg.Previous $Pkg.Next }
# With the new version running: the one before the kept one goes, and on a nearly full drive the kept one too.
function Clear-PackageLeftovers($Pkg, [double]$MinFreeGB = 3) {
    Remove-Folder $Pkg.Next
    # A reinstall of the same version replaced it with itself; the one kept before is worth more.
    if ((Get-PackageVersion $Pkg.Dir) -eq (Get-PackageVersion "$($Pkg.Previous)\node_modules\openclaw") -and (Test-Path -LiteralPath $Pkg.Older)) { Remove-Folder $Pkg.Previous; Move-Folder $Pkg.Older $Pkg.Previous }
    Remove-Folder $Pkg.Older
    $free = (New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot($Pkg.Prefix))).AvailableFreeSpace / 1GB
    if ($free -lt $MinFreeGB) { Remove-Folder $Pkg.Previous; return "OpenClaw $($Pkg.Version) isn't kept for a quick roll-back: only $('{0:N1}' -f $free) GB is free." }
    $v = Get-PackageVersion "$($Pkg.Previous)\node_modules\openclaw"
    if ($v) { "OpenClaw $v is kept, so rolling back to it needs no download (0.6 GB; Clear Cache removes it)." }
}
'@

# --- The actual upgrade script (runs in its own Runspace) ------------------------------------
# param(...) must be the very first statement in the script for PowerShell to treat it as the
# script's parameter block -- prepending the Invoke-OpenClawCommand function text before it (as
# a prior version of this file did) makes PowerShell parse `param` as a literal command instead,
# silently leaving every parameter unbound (confirmed live: ran with $TaskName empty).
$upgradeScriptText = @'
param($Version, $TaskName, $BackupDir, $StopOthers)
'@ + $invokeOpenClawCommandSrc + $packageSwapSrc + $upgradeHistorySrc + $channelSrc + $pluginFitSrc + @'
$StopOthers = [bool]$StopOthers

function Out($m) { Write-Output $m }
# Where the time went, for the summary at the end.
$took = New-Object System.Collections.ArrayList; $script:stepAt = Get-Date; $begun = Get-Date
function Complete-Step([string]$Name) { $n = Get-Date; [void]$took.Add([pscustomobject]@{ Name = $Name; Sec = ($n - $script:stepAt).TotalSeconds }); $script:stepAt = $n }
function Get-StepSec([string]$Name) { $s = 0; foreach ($t in $took) { if ($t.Name -eq $Name) { $s += $t.Sec } }; [math]::Round($s) }
# The install didn't work out: the version that was there before runs again.
function Start-OldGateway {
    Out "Starting the gateway again..."
    try { if ((Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop).State -eq 'Disabled') { Enable-ScheduledTask -TaskName $TaskName | Out-Null }; Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop } catch { Out "  Start-ScheduledTask reported: $($_.Exception.Message)" }
    Wait-GatewayPort 300 2700 $StopOthers
    Out $(if ($script:GatewayUp) { "  It's running again." } else { "  It didn't come up. The watchdog keeps trying." })
}

Out "Pausing the gateway watchdog task so it can't interrupt this run..."
$weDisabledWatchdog = Suspend-GatewayWatchdog "the switch to $(if ($Version -match '^\d') { "OpenClaw $Version" } else { 'the latest OpenClaw' })"
Out $(if ($weDisabledWatchdog) { "  paused." } else { "  already off, or couldn't be reached -- leaving as-is." })

try {

# What can be done while the gateway still runs: the download and install (into a folder of its own),
# and at the same time the backup.
$pkg = Get-OpenClawPackage; $install = $null; $how = 'npm'
if (-not $pkg) { Out "OpenClaw wasn't installed here in the usual way (npm install -g), so npm replaces it in place, with the gateway stopped." }
elseif (Test-KeptPackage $pkg $Version) { $how = 'kept'; Out "OpenClaw $Version is still on this PC from before: nothing to download." }
else {
    $free = (New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot($pkg.Prefix))).AvailableFreeSpace / 1GB
    if ($free -lt 2) { Out ("Only {0:N1} GB free, so npm replaces OpenClaw in place, with the gateway stopped." -f $free) }
    else { $how = 'beside'; Out "Installing openclaw@$Version next to the current $($pkg.Version) with npm. The gateway keeps running meanwhile..."; $install = Start-PackageInstall $pkg $Version }
}

$chan = Start-ChannelStatus
Out "Creating a full backup (config, credentials, sessions, workspaces)..."
# If something non-directory is sitting at $BackupDir (confirmed to happen in practice: an
# early manual `backup create --output <path>` run wrote a plain file there when the directory
# didn't exist yet, and every GUI launch afterward hung for minutes trying to enumerate it as a
# folder), remove it first so a real directory can take its place instead of New-Item silently
# failing or leaving the corrupt state in place.
if ((Test-Path $BackupDir) -and -not (Test-Path $BackupDir -PathType Container)) {
    Out "  WARNING: $BackupDir exists but is a file, not a folder -- removing it first."
    Remove-Item $BackupDir -Force
}
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
$r = Invoke-OpenClawCommand "backup create --output `"$BackupDir`" --verify$(Get-BackupOptions)" 600
$r.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
if (-not $r.Success) {
    Out "WARNING: backup create did not report success (exit $($r.ExitCode)) -- continuing anyway, see above"
} else {
    Out "  Backup OK -> $BackupDir"
}
# For the history: going back to this version may take the data from now.
$archive = "$(@(Get-ChildItem -LiteralPath $BackupDir -Filter '*-openclaw-backup.tar.gz' -File -ErrorAction SilentlyContinue | Where-Object { $r.Success -and $_.LastWriteTime -ge $begun } | Sort-Object LastWriteTime | ForEach-Object { $_.FullName })[-1])"

Out "Also snapshotting openclaw.json directly (belt and suspenders)..."
$configPath = "$env:USERPROFILE\.openclaw\openclaw.json"
if (Test-Path $configPath) {
    $backupPath = "$configPath.pre-upgrade-$(Get-Date -Format yyyy-MM-dd_HHmmss)"
    Copy-Item $configPath $backupPath -Force
    Out "  -> $backupPath"
}
Write-ChannelsBefore (Complete-ChannelStatus $chan 30)
Complete-Step 'backup'

if ($install) {
    if (-not $install.P.HasExited) { Out "Waiting for npm to finish..." }
    $ready = Complete-PackageInstall $pkg $install $Version
    $ready.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
    if ($ready.Error) {
        Out "FAILED: $($ready.Error). Nothing was changed; the gateway wasn't touched."
        Remove-Folder $pkg.Next
        Out "__RESULT__:FAIL"
        return
    }
    Out "  OpenClaw $($ready.Version) is ready ($(Format-Took $ready.Sec)), and it starts on this PC."
    Complete-Step 'rest of the download and install'
}
# Can that version read the databases as they are now? If not, nothing is stopped for it.
if ($how -ne 'npm') {
    $why = Get-UnreadableReason (Get-SchemaSupport "$(if ($how -eq 'kept') { $pkg.Previous } else { $pkg.Next })\node_modules\openclaw") (Get-DatabaseFloors)
    if ($why) {
        Out "FAILED: OpenClaw $Version can't read today's data: $why. Rollback can bring back the data from before the upgrade together with it. Nothing was changed; the gateway wasn't touched."
        if ($how -eq 'beside') { Remove-Folder $pkg.Next }
        Out "__RESULT__:FAIL"
        return
    }
}

# Stop-ScheduledTask kills the process but doesn't go through OpenClaw's own graceful shutdown,
# so its internal "state ownership" lease can stay marked held by the now-dead PID (confirmed
# live: a later `plugins update` refused with "requires exclusive offline state ownership"
# after a Stop-ScheduledTask-only stop). `gateway stop --force` is the real graceful stop.
$gwPid = Get-GatewayListener
$offlineFrom = Get-Date
Out "Stopping the gateway (openclaw gateway stop --force)..."
$stopR = Invoke-OpenClawCommand "gateway stop --force" 60
$stopR.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
if (-not $stopR.Success) {
    Out "  (gateway stop --force reported exit $($stopR.ExitCode) -- falling back to Stop-ScheduledTask)"
    try { Stop-ScheduledTask -TaskName $TaskName; Out "  stopped." }
    catch { Out "  (stop reported: $($_.Exception.Message) -- continuing)" }
}

Out "Waiting for port 18789 to go quiet and the gateway's process to end..."
Wait-GatewayStopped $gwPid
Out "  proceeding."

# Old-version CLI/TUI processes keep their native modules loaded (npm then can't replace them:
# "EPERM ... fs-safe-native.node") and keep the database open for the migration below.
if ($StopOthers) {
    foreach ($s in @(Stop-OpenClawCliProcesses)) { Out "  Closed OpenClaw $s so the install and migration aren't blocked." }
} else {
    $others = @(Get-OpenClawCliProcesses)
    if ($others.Count) { Out "  NOTE: $($others.Count) other OpenClaw process(es) still running ($(($others | ForEach-Object { "'$($_.Kind)' PID $($_.Id)" }) -join ', ')) -- they can stall the migration." }
}
Complete-Step 'stopping the gateway'
$wasDir = $(if ($pkg) { $pkg.Dir } else { "$env:APPDATA\npm\node_modules\openclaw" }); $wasVersion = Get-PackageVersion $wasDir; $wasSupport = Get-SchemaSupport $wasDir

if ($how -eq 'npm') {
    Out "Installing openclaw@$Version (npm, this can take a minute or two)..."
    $npmOut = & npm install -g --allow-scripts=openclaw "openclaw@$Version" 2>&1
    $npmOut | ForEach-Object { Out "  $_" }
    if ($LASTEXITCODE -ne 0) {
        Out "FAILED: npm install exited $LASTEXITCODE"
        Out "Gateway was left stopped. Start it manually: Start-ScheduledTask -TaskName `"$TaskName`""
        Out "__RESULT__:FAIL"
        return
    }
} else {
    Out "Putting the new version in place of $($pkg.Version)..."
    $why = ''
    if ($how -eq 'kept') { try { Restore-KeptPackage $pkg } catch { $why = $_.Exception.Message } }
    if (-not $why) { $why = Switch-Package $pkg; if ($why -and $how -eq 'kept') { try { Move-Folder $pkg.Next $pkg.Previous } catch {} } }
    if ($why) {
        Out "FAILED: $why. OpenClaw $($pkg.Version) is still in place."
        if ($how -eq 'beside') { Remove-Folder $pkg.Next }
        Start-OldGateway
        Out "__RESULT__:FAIL"
        return
    }
}

$newVersion = "$((& openclaw --version) 2>&1 | Out-String)".Trim()
if ($how -ne 'npm' -and -not $newVersion.Contains((Get-PackageVersion $pkg.Dir))) {
    $why = Undo-WholeSwitch $pkg
    Out "FAILED: the new version doesn't start: $newVersion. $(if ($why) { "Putting $($pkg.Version) back failed: $why" } else { "OpenClaw $($pkg.Version) is back in place." })"
    Remove-Folder $pkg.Next
    Start-OldGateway
    Out "__RESULT__:FAIL"
    return
}
Out "Installed: $newVersion"
Complete-Step 'putting it in place'
$isVersion = $(if ($newVersion -match '\d+\.\d+\.\d+[\w.-]*') { $Matches[0] } else { $Version })
$entry = @{ id = [guid]::NewGuid().ToString('N'); at = (Get-Date).ToString('s'); kind = $(if ((ConvertTo-Release $isVersion) -lt (ConvertTo-Release $wasVersion)) { 'rollback' } else { 'upgrade' }); from = $wasVersion; to = $isVersion; how = $how; data = $false; backup = $archive; support = $wasSupport }
Write-UpgradeHistory $entry

# Catches schema/plugin-migration mismatches (e.g. agent DB schema v27 vs v38 after a
# version jump) before they can crash the gateway on startup -- exactly what happened
# the first time this tool was built, traced back to a skipped postinstall step.
# Timeout raised to 1200s and the task-state check added after a real incident: doctor --fix
# disables the Scheduled Task to enter maintenance mode and doesn't always reliably re-enable
# it afterward (confirmed live, both from doctor's own known bug and from a run of this tool
# force-killing it at an earlier, too-short timeout) -- an unconditional Start-ScheduledTask
# on a still-Disabled task just throws and leaves the gateway down with no clear reason why.
Out "Running 'openclaw doctor --fix' to settle any pending migrations (this can take several minutes)..."
Invoke-OpenClawCommandPatient "doctor --fix" 1200 3600 $StopOthers
$drFix = $script:PatientResult
if (-not $drFix.Success) {
    Out "  (doctor --fix reported exit $($drFix.ExitCode) -- see above; continuing to start the gateway anyway)"
}
Complete-Step 'doctor --fix'
$fits = @(Repair-Plugins $isVersion); if ($fits) { $fits | ForEach-Object { Out $_ }; Complete-Step 'matching plugins' }
$why = Get-UnreadableReason $wasSupport (Get-DatabaseFloors)
if ($why) { Out "  This changed the databases: OpenClaw $wasVersion can't read them any more. $(if ($archive) { "If you roll back to it, its data from just before this upgrade comes back too ($(Split-Path $archive -Leaf))." } else { 'And there is NO backup from just before this upgrade, so rolling back to it may not be possible.' })" }

Out "Checking the Scheduled Task wasn't left disabled..."
try {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    if ($task.State -eq "Disabled") {
        Out "  Task was left Disabled by doctor -- re-enabling."
        Enable-ScheduledTask -TaskName $TaskName | Out-Null
    }
} catch {
    Out "  Could not check/enable the task: $($_.Exception.Message)"
}

Start-GatewayTask $TaskName $offlineFrom
Out "Polling port 18789 (cold starts on this machine have taken several minutes)..."

Wait-GatewayPort 300 2700 $StopOthers
$up = $script:GatewayUp
Complete-Step 'starting the gateway'

if ($pkg -and $how -ne 'npm') { $x = Clear-PackageLeftovers $pkg; if ($x) { Out $x } }
$entry.up = [bool]$up; $entry.offlineSec = $(if ($up) { [math]::Round(($script:PortUpAt - $offlineFrom).TotalSeconds) } else { 0 }); $entry.totalSec = [math]::Round(((Get-Date) - $begun).TotalSeconds)
$entry.steps = @{ stop = (Get-StepSec 'stopping the gateway'); switch = (Get-StepSec 'putting it in place'); doctor = (Get-StepSec 'doctor --fix'); start = (Get-StepSec 'starting the gateway') }; if ($drFix.Steps) { $entry.steps.doctorSteps = @($drFix.Steps) }
Write-UpgradeHistory $entry
Out "Where the time went: $((@($took | Where-Object { $_.Sec -ge 1 }) | ForEach-Object { "$($_.Name) $(Format-Took $_.Sec)" }) -join ', ')."
if ($up) {
    $off = Format-Took ($script:PortUpAt - $offlineFrom).TotalSeconds
    Out "The gateway was offline for $off."
    Out "Gateway is listening on 18789. Upgrade complete."
    Out "__OFFLINE__:$off"
    Out "__RESULT__:OK"
} else {
    Out "Gateway did NOT come up (waited while a gateway process was alive, up to 45 minutes)."
    Out "Check: Get-Content `"$env:USERPROFILE\.openclaw\logs\watchdog-$(Get-Date -Format yyyy-MM).log`" -Tail 20"
    Out "__RESULT__:TIMEOUT"
}

} finally {
    if ($weDisabledWatchdog) {
        Out "Re-enabling the gateway watchdog task..."
        Resume-GatewayWatchdog
        Out "  re-enabled."
    }
}
'@

# --- Plugin update script (runs in its own Runspace) ------------------------------------------
$pluginsScriptText = @'
param($TaskName)
'@ + $invokeOpenClawCommandSrc + @'

function Out($m) { Write-Output $m }

Out "Pausing the gateway watchdog task so it can't interrupt this run..."
$weDisabledWatchdog = Suspend-GatewayWatchdog 'the plugin update'
Out $(if ($weDisabledWatchdog) { "  paused." } else { "  already off, or couldn't be reached -- leaving as-is." })

try {

# plugins update is offline-only: "requires exclusive offline state ownership" -- it refuses
# outright while the gateway holds the state dir, so stop it first, same as a core upgrade.
# Must be a graceful `gateway stop --force`, not just Stop-ScheduledTask: confirmed live that a
# Stop-ScheduledTask-only stop still leaves plugins update refusing with the same ownership
# error, because the task kill doesn't release OpenClaw's own internal lease cleanly.
$gwPid = Get-GatewayListener
Out "Stopping the gateway (openclaw gateway stop --force)..."
$stopR = Invoke-OpenClawCommand "gateway stop --force" 60
$stopR.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
if (-not $stopR.Success) {
    Out "  (gateway stop --force reported exit $($stopR.ExitCode) -- falling back to Stop-ScheduledTask)"
    try { Stop-ScheduledTask -TaskName $TaskName; Out "  stopped." }
    catch { Out "  (stop reported: $($_.Exception.Message) -- continuing)" }
}

Out "Waiting for port 18789 to go quiet and the gateway's process to end..."
Wait-GatewayStopped $gwPid
Out "  proceeding."

# Each plugin takes one to two and a half minutes: OpenClaw goes through all of its code. The limit is for one
# that hangs. It also writes a line for every place that it can't compile: hundreds, and nothing to act on.
Out "Updating all tracked plugins and hook packs (one to two minutes for each)..."
$r = Invoke-OpenClawCommand "plugins update --all --accept-capabilities --acknowledge-install-policy-warning" 1800
$r.Output -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^\s*Plugin runtime compatibility:' } | ForEach-Object { Out "  $_" }

Out "Starting scheduled task '$TaskName'..."
Start-ScheduledTask -TaskName $TaskName
Out "Polling port 18789..."
Wait-GatewayPort 300 2700 ([bool]$StopOthers)
$up = $script:GatewayUp

if ($r.Success -and $up) {
    Out "Plugin update complete, gateway back up."
    Out "__RESULT__:OK"
} elseif ($r.Success) {
    Out "Plugin update succeeded, but gateway did not come back up (waited while a gateway process was alive) -- see log."
    Out "__RESULT__:TIMEOUT"
} else {
    Out "Plugin update reported exit $($r.ExitCode) -- see log above. Gateway restart was still attempted."
    Out "__RESULT__:FAIL"
}

} finally {
    if ($weDisabledWatchdog) {
        Out "Re-enabling the gateway watchdog task..."
        Resume-GatewayWatchdog
        Out "  re-enabled."
    }
}
'@

# --- Run Doctor script (runs in its own Runspace) ----------------------------------------------
# `doctor --fix` disables the Gateway Scheduled Task to enter maintenance mode and is supposed
# to re-enable it + restart the gateway when it's done -- but this handoff is unreliable in two
# ways, BOTH confirmed live on this machine: (1) doctor can genuinely fail to re-enable the task
# on its own even on a clean run (a known, already-documented upstream bug), and (2) if it ever
# legitimately needs longer than our timeout and gets force-killed, it's interrupted mid-handoff
# -- which is exactly what happened the first time this ran: the task was left Disabled, no
# gateway process existed, and the GUI just reported "failed" with no recovery, stranding the
# user. Timeout raised to 1200s (20 min, matching this install's own observed worst-case doctor/
# update durations) AND the script now always checks/fixes the task + gateway state afterward,
# regardless of whether doctor itself reported success -- never just trust the handoff happened.
$doctorScriptText = @'
param($TaskName, $StopOthers)
'@ + $invokeOpenClawCommandSrc + @'
$StopOthers = [bool]$StopOthers

function Out($m) { Write-Output $m }

Out "Pausing the gateway watchdog task so it can't interrupt this run..."
$weDisabledWatchdog = Suspend-GatewayWatchdog "the 'doctor --fix' run"
Out $(if ($weDisabledWatchdog) { "  paused." } else { "  already off, or couldn't be reached -- leaving as-is." })

try {

if ($StopOthers) {
    foreach ($s in @(Stop-OpenClawCliProcesses)) { Out "Closed OpenClaw $s so it can't block doctor's migration." }
}
Out "Running 'openclaw doctor --fix' (this can take several minutes)..."
Invoke-OpenClawCommandPatient "doctor --fix" 1200 3600 $StopOthers
$r = $script:PatientResult

Out "Checking the Scheduled Task wasn't left disabled..."
try {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    if ($task.State -eq "Disabled") {
        Out "  Task was left Disabled by doctor -- re-enabling."
        Enable-ScheduledTask -TaskName $TaskName | Out-Null
    } else {
        Out "  Task state: $($task.State) -- fine."
    }
} catch {
    Out "  Could not check/enable the task: $($_.Exception.Message)"
}

if (-not (Test-GatewayPort)) {
    Out "Gateway isn't listening -- starting it."
    try { Start-ScheduledTask -TaskName $TaskName } catch { Out "  Start-ScheduledTask reported: $($_.Exception.Message)" }
}

Out "Polling port 18789..."
Wait-GatewayPort 300 2700 ([bool]$StopOthers)
$up = $script:GatewayUp

if ($r.Success -and $up) {
    Out "Doctor complete, gateway confirmed up."
    Out "__RESULT__:OK"
} elseif ($up) {
    Out "Doctor reported exit $($r.ExitCode), but the task is enabled and the gateway is up -- recovered automatically."
    Out "__RESULT__:TIMEOUT"
} else {
    Out "Gateway is STILL not listening on 18789 after doctor and a recovery attempt -- needs manual attention. See log above."
    Out "__RESULT__:FAIL"
}

} finally {
    if ($weDisabledWatchdog) {
        Out "Re-enabling the gateway watchdog task..."
        Resume-GatewayWatchdog
        Out "  re-enabled."
    }
}
'@

# --- Restart Gateway script (runs in its own Runspace) ------------------------------------------
# A plain graceful `openclaw gateway restart` -- not a force-kill, not a full doctor repair.
# This is specifically for the "process is alive but wedged" pattern this install has hit
# repeatedly (an internal worker-thread/WAL-reader leak that leaves the gateway unresponsive
# without ever actually exiting, so Scheduled-Task-level auto-restarts never trigger since
# nothing ever dies) -- a real occurrence of exactly this is what this button was added for.
$restartScriptText = $invokeOpenClawCommandSrc + @'
function Out($m) { Write-Output $m }

Out "Pausing the gateway watchdog task so it can't interrupt this run..."
$weDisabledWatchdog = Suspend-GatewayWatchdog 'the gateway restart'
Out $(if ($weDisabledWatchdog) { "  paused." } else { "  already off, or couldn't be reached -- leaving as-is." })

try {

Out "Running 'openclaw gateway restart' (graceful stop + start)..."
$r = Invoke-OpenClawCommand "gateway restart" 300
$r.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
# This CLI command has a known short internal timeout (~181s) and can report a non-zero exit
# even when the gateway is actually still correctly restarting in the background -- always poll
# the real port state afterward rather than trusting its own exit code alone.

Out "Polling port 18789..."
Wait-GatewayPort 300 1800 $false
$up = $script:GatewayUp

if ($up) {
    Out "Gateway restarted and confirmed up."
    Out "__RESULT__:OK"
} else {
    Out "Gateway did not come back up (waited while a gateway process was alive) -- see log above."
    Out "__RESULT__:FAIL"
}

} finally {
    if ($weDisabledWatchdog) {
        Out "Re-enabling the gateway watchdog task..."
        Resume-GatewayWatchdog
        Out "  re-enabled."
    }
}
'@

# --- Clear Cache script (runs in its own Runspace) -----------------------------------------
# Runs off the UI thread deliberately: this scans ~\.openclaw recursively, and the hang incident
# just fixed in this file proved that kind of enumeration can be very slow in practice on this
# machine. Touches npm's own cache plus a short, specific list of leftover artifact patterns
# doctor itself already flags as safe cleanup (old *.bak/migration-backup files, retained
# npm update-runtime dirs, retained package-backup-*.databases snapshot dirs) -- never anything
# touching live config, sessions, or credentials.
$clearCacheScriptText = $invokeOpenClawCommandSrc + @'
function Out($m) { Write-Output $m }

Out "Clearing npm package cache..."
$npmOut = & npm cache clean --force 2>&1
$npmOut | ForEach-Object { Out "  $_" }
Out "  npm cache clean done."

Out "Scanning for known-safe OpenClaw leftover files..."
$targets = @()
$targets += Get-ChildItem "$env:USERPROFILE\.openclaw" -Filter "*.bak" -Recurse -File -ErrorAction SilentlyContinue
$targets += Get-ChildItem "$env:APPDATA\npm\node_modules" -Filter ".openclaw.package-backup-*.databases" -Directory -ErrorAction SilentlyContinue
$targets += Get-ChildItem "$env:APPDATA\npm" -Filter "openclaw-update-runtime-*" -Directory -ErrorAction SilentlyContinue
# What OpenClaw's own updater left when it was interrupted: whole copies of old versions, 0.3 to 0.6 GB
# each. Only those older than a week, so never one it's working with.
$targets += Get-ChildItem "$env:APPDATA\npm\node_modules" -Directory -Force -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\.openclaw\.(package-backup-[\d-]+|update-stage-\w+|shim-backup-\w+)$' -and $_.CreationTime -lt (Get-Date).AddDays(-7) -and $_.LastWriteTime -lt (Get-Date).AddDays(-7) }
# The version before the current one, which this tool keeps for a quick roll-back.
$targets += Get-ChildItem "$env:APPDATA\npm" -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -in '.openclaw-next', '.openclaw-previous', '.openclaw-previous-old' }

if ($targets.Count -eq 0) {
    Out "  Nothing found to clean up."
} else {
    $totalMb = [math]::Round((($targets | ForEach-Object {
        if ($_.PSIsContainer) { (Get-ChildItem $_.FullName -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum }
        else { $_.Length }
    } | Measure-Object -Sum).Sum / 1MB), 1)
    Out "  Found $($targets.Count) item(s), ~$totalMb MB:"
    foreach ($t in $targets) { Out "    $($t.FullName)" }
    foreach ($t in $targets) {
        try {
            # rd: Remove-Item can't delete a folder with paths over 260 characters in it.
            if ($t.PSIsContainer) { & cmd.exe /d /c rd /s /q "\\?\$($t.FullName)" 2>$null | Out-Null; if (Test-Path -LiteralPath $t.FullName) { throw 'something is using it' } }
            else { Remove-Item -LiteralPath $t.FullName -Force -ErrorAction Stop }
        } catch {
            Out "  Could not remove $($t.FullName): $($_.Exception.Message)"
        }
    }
    Out "  Cleanup complete."
}

Out "__RESULT__:OK"
'@

# Always used as $script:timer: a window with a $timer of its own would otherwise get that one, also in a
# button of the main window that it presses.
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500

function Disable-ActionButtons {
    $btnUpgrade.Enabled = $false
    $btnUpdatePlugins.Enabled = $false
    $btnRunDoctor.Enabled = $false
    $btnRestartGateway.Enabled = $false
    $btnRollback.Enabled = $false
    $btnOpenPortal.Enabled = $false
    $btnClearCache.Enabled = $false
    $btnDiagnose.Enabled = $false
    $btnPluginTimes.Enabled = $false
    $btnBackups.Enabled = $false
    $linkNode.Enabled = $false
    $btnToggleWatchdog.Enabled = $false
}
function Enable-ActionButtons {
    $has = -not $script:openClawMissing
    $btnUpgrade.Enabled = $true
    $btnUpdatePlugins.Enabled = $has
    $btnRunDoctor.Enabled = $has
    $btnRestartGateway.Enabled = $has
    $btnRollback.Enabled = $has
    $btnOpenPortal.Enabled = $has
    $btnClearCache.Enabled = $true
    $btnDiagnose.Enabled = $true
    $btnPluginTimes.Enabled = $true
    $btnBackups.Enabled = $true
    $linkNode.Enabled = $true
    $btnToggleWatchdog.Enabled = $true
}

# Asked before any job that runs a database migration (upgrade, rollback, doctor). Returns $true
# (close them, and keep closing any that restart during the run), $false (leave them), or $null
# (user cancelled). Returns $false straight away when nothing else is running.
function Confirm-OtherOpenClawProcesses([string]$Action) {
    $others = @()
    try { $others = @(Get-OpenClawCliProcesses) } catch { Log "PROCESS CHECK ERROR: $($_.Exception.Message)" }
    if ($others.Count -eq 0) { return $false }
    Log "Other OpenClaw processes before ${Action}: $(($others | ForEach-Object { "$($_.Kind)/$($_.Id)" }) -join ', ')"
    $lines = $others | Group-Object Kind | ForEach-Object {
        $first = ($_.Group | Sort-Object Started | Select-Object -First 1).Started
        $when = if ($first) { ", running since $($first.ToString('h:mm tt'))" } else { "" }
        "    openclaw $($_.Name)  (PID $(($_.Group.Id) -join ', ')$when)"
    }
    $msg = "Other OpenClaw programs are running right now:`n`n$($lines -join "`n")`n`n" +
           "They keep OpenClaw's database open with the version they started with, which can stall the database migration during ${Action}. " +
           "This is what made a past upgrade hang for over an hour. An agent seat may relaunch its TUI on its own; choosing Yes keeps closing it until the run finishes.`n`n" +
           "Yes  =  close them now and keep them closed during the run`n" +
           "No   =  leave them running and continue anyway`n" +
           "Cancel  =  don't start"
    $answer = [System.Windows.Forms.MessageBox]::Show($msg, "Close other OpenClaw programs?", "YesNoCancel", "Warning")
    if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) { return $true }
    if ($answer -eq [System.Windows.Forms.DialogResult]::No) { return $false }
    return $null
}

# --- Pre-flight check (Upgrade / Rollback) ---------------------------------------------------
# Shown before every upgrade or rollback: what the run will do step by step, then checks that
# need the network or a process scan (so they run in a Runspace and stream in), then the target
# version's release notes. Nothing changes until "Upgrade" is pressed there, so it's also the
# dry run. It replaces the separate "close other OpenClaw programs?" prompt for these two jobs.
# The version shown is the version installed: "latest" is resolved here and passed on pinned.
# OpenClaw's stable releases (since about 2026.12.6) carry only links in their GitHub release body:
# the notes themselves are in CHANGELOG/<version>.md, linked from it. Betas still have them inline.
# The watchdog has its own copy of Get-ReleaseNotesText (it must run on its own) -- keep them in step.
$releaseNotesSrc = @'
function Get-ReleaseNotesText($rel) {
    $body = "$($rel.body)"
    $m = [regex]::Match($body, 'https://raw\.githubusercontent\.com/openclaw/openclaw/[\w./-]+/CHANGELOG/[\w.-]+\.md')
    if ($m.Success) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($m.Value)
            $req.UserAgent = 'OpenClawUpgradeTool'; $req.Timeout = 15000; $req.ReadWriteTimeout = 15000
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $t = $sr.ReadToEnd(); $sr.Dispose(); $resp.Close()
            if ($t.Trim()) { return $t }
        } catch {}
    }
    $body
}
$noteLinkOnly = '^(\[[^\]]+\]\(https?://[^)]+\)[\s,.;]*)+$'
# Every top-level "- " item, with the headings it sits under. Its indented follow-on lines and any
# "Technical details" note after it go in More; PR/commit link lines and Thanks lines are dropped.
function Get-NoteItems([string]$Text) {
    $Text = [regex]::Replace($Text, '(?s)<!--.*?-->', '')
    $items = New-Object System.Collections.ArrayList
    $heads = @{}; $cur = $null
    foreach ($l in ($Text -split "`r?`n")) {
        if ($l -match '^(#{1,6})\s+(.*)$') {
            $ht = $Matches[2].Trim(); $lvl = $Matches[1].Length
            if ($ht -match '(?i)^technical details') { continue }
            $heads[$lvl] = $ht
            foreach ($k in @($heads.Keys)) { if ($k -gt $lvl) { $heads.Remove($k) } }
            $cur = $null; continue
        }
        if ($l -match '^ ?[-*]\s+(.+)$') {
            $cur = [pscustomobject]@{ Head = (@($heads.Keys | Sort-Object | ForEach-Object { $heads[$_] }) -join ' / '); Text = $Matches[1].Trim(); More = '' }
            [void]$items.Add($cur); continue
        }
        $t = $l.Trim()
        if (-not $cur -or -not $t -or $t -match '^Thanks\b' -or $t -match $noteLinkOnly) { continue }
        $cur.More += ' ' + $t
    }
    $items
}
# The notes as plain text for the pre-flight window: no HTML comments, Thanks lines, link-only
# lines or "Technical details" notes; links reduced to their text; blank lines only before headings
# and plain paragraphs, not between list items.
function Format-NotesForDisplay([string]$Text) {
    $Text = [regex]::Replace($Text, '(?s)<!--.*?-->', '')
    $out = New-Object System.Collections.Generic.List[string]; $skip = $false; $blank = $true
    foreach ($l in ($Text -split "`r?`n")) {
        $t = $l.Trim()
        if ($l -match '^#{1,6}\s') { $skip = ($t -match '(?i)technical details'); if ($skip) { continue } }
        elseif ($skip) { if ($l -match '^[-*]\s') { $skip = $false } else { continue } }
        if ($t -match '^Thanks\b' -or $t -match $noteLinkOnly) { continue }
        if (-not $t) { $blank = $true; continue }
        if ($blank -and $out.Count -and $l -notmatch '^\s*[-*]\s|^\s{2,}\S') { $out.Add('') }
        $blank = $false
        $out.Add(($l.TrimEnd() -replace '\[([^\]]+)\]\(https?://[^)]+\)', '$1'))
    }
    ($out -join "`n").Trim()
}
'@

$preflightScriptText = "param(`$Target, `$BackupDir, `$TaskName)`r`n" + $openClawProcSrc + $packageSwapSrc + $upgradeHistorySrc + $channelSrc + $pluginFitSrc + $securitySrc + $releaseNotesSrc + @'

$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
function Get-Json([string]$url) { Invoke-RestMethod -Uri $url -Headers @{ 'User-Agent' = 'OpenClawUpgradeTool' } -TimeoutSec 10 }
$warn = 0
function Warn([string]$m) { $script:warn++; "  ! $m" }
$chan = Start-ChannelStatus; $cron = Start-ChannelStatus -Ask 'cron list --all'
$notesCache = @{}

$installed = $null
try { $installed = "$((Get-Content "$env:APPDATA\npm\node_modules\openclaw\package.json" -Raw | ConvertFrom-Json).version)" } catch {}
$resolved = $Target
if ($Target -in 'latest', 'extended-stable') { try { $resolved = "$((Get-Json "https://registry.npmjs.org/openclaw/$Target").version)" } catch { $resolved = $null } }
"__TARGET__:$resolved|$installed"
$tv = Get-PlainVersion $resolved
$iv = Get-PlainVersion $installed
$knows = $null   # the database formats the target reads and writes

"CHECKS"
if (Get-ManagedRelease) {
    Warn "OpenClaw's own updater looks after this installation: the gateway runs a release in $(Get-ManagedRelease)."
    "        Another one from npm, which is what this tool installs, wouldn't reach the gateway. So this can't work here."
    "        Update OpenClaw in a terminal window instead:  openclaw update"
    "__BLOCK__"
}
if (-not $resolved) {
    Warn "Couldn't reach npm to find the latest version -- the install step will probably fail too."
} else {
    try { $knows = (Get-Json "https://registry.npmjs.org/openclaw/$resolved").openclaw.schemaVersions; "  ok  openclaw@$resolved is published on npm" }
    catch { if ($_.Exception.Response) { Warn "openclaw@$resolved wasn't found on npm ($($_.Exception.Message))" } else { Warn "Couldn't ask npm about openclaw@$resolved ($($_.Exception.Message)) -- the install step will probably fail too." } }
}
if ($tv -and $iv) {
    if ($tv -gt $iv)     { "  ok  $installed -> $resolved is an upgrade" }
    elseif ($tv -eq $iv) { "  --  $resolved is already installed; this reinstalls it" }
    else {
        $back = Get-RollbackPlan $resolved $knows $BackupDir
        if ($back.Needed -eq 'no') { "  ok  $installed -> $resolved is a downgrade, and $resolved can read today's data as it is" }
        elseif ($back.Needed -eq 'yes' -and $back.Backup) {
            Warn "$installed -> $resolved is a DOWNGRADE, and $resolved can't read today's data: $($back.Why)."
            "        So OpenClaw's data goes back too, to the backup of $($back.At.ToString('ddd, MMM d, h:mm tt'))."
            "__DATA__:$($back.Backup)"
        } elseif ($back.Needed -eq 'yes') {
            Warn "$installed -> $resolved is a DOWNGRADE, and $resolved can't read today's data: $($back.Why)."
            "        There's no backup from OpenClaw $resolved or older in $BackupDir, so this can't work."
            "__BLOCK__"
        } else { Warn "$installed -> $resolved is a DOWNGRADE. $resolved doesn't say which databases it can read, so it may refuse to run on today's." }
    }
    # With the same formats, going back later is only a change of program.
    if ($tv -gt $iv -and $knows) {
        $has = Get-SchemaSupport "$env:APPDATA\npm\node_modules\openclaw"
        if ($has -and ([int]$knows.state -gt [int]$has.state -or [int]$knows.agent -gt [int]$has.agent)) { "  --  this upgrade changes the databases (main $($has.state) -> $($knows.state), agents $($has.agent) -> $($knows.agent)); if $installed can't read them afterwards, rolling back takes the backup from this run along" }
        elseif ($has) { "  ok  the databases keep their format, so rolling back to $installed later is quick" }
        $late = @(Get-SetAside | Where-Object { $_.Data -and (ConvertTo-Release $_.Version) -gt $iv } | Sort-Object At)[-1]
        if ($late) { "  --  OpenClaw $($late.Version)'s data was set aside on $($late.At.ToString('MMM d')). This upgrade goes on with today's; the Backups window can bring that one back" }
        $use = Get-UsualOffline
        if ($use) { "  --  offline time: $(Format-Took $use.Last) in the last upgrade$(if ($use.Count -gt 1) { ", $(Format-Took $use.Min) to $(Format-Took $use.Max) in the last $($use.Count)" })" }
    }
}

# Known security holes. One that only the version to come has is a reason to think twice; one that no release has
# closed yet isn't, and mustn't keep overnight upgrades from the fixes for others.
if ($resolved -match '^\d' -and $installed) {
    $sec = Update-SecurityInfo $installed $resolved '' 12 10
    if ($sec -and @($sec.asked) -contains "openclaw@$resolved") {
        $now = @(Get-Holes $sec $installed); $then = @(Get-Holes $sec $resolved)
        $closed = @($now | Where-Object { $_.id -notin @($then.id) }); $extra = @($then | Where-Object { $_.id -notin @($now.id) })
        $list = { param($Holes) foreach ($x in @($Holes | Select-Object -First 3)) { "        $($x.title) ($($x.severity)$(if ($x.fixed) { ", fixed in $($x.fixed)" }))" }; if (@($Holes).Count -gt 3) { "        ... and $(@($Holes).Count - 3) more" } }
        if ($closed) { "  ok  closes $(Format-Holes $closed):"; & $list $closed }
        if ($extra) {
            $m = "$resolved has $(Format-Holes $extra) that $installed doesn't have:"
            if ($tv -lt $iv -or @($extra | Where-Object { "$($_.severity)" -in 'critical', 'high' })) { Warn $m } else { "  --  $m" }; & $list $extra
        } elseif ($then) { "  --  $(Format-Holes $then) $(if ($then.Count -eq 1) { 'is' } else { 'are' }) still open in $resolved too" }
        elseif (-not $closed) { "  ok  no known security holes in $resolved" }
    } else { "  --  couldn't look up known security holes" }
}

# Plugins installed from npm (bundled ones ship inside openclaw itself and move with it).
$plugins = @(Get-OwnPlugins)
$kept = Get-OpenClawPackage
if ($kept -and $resolved -and (Test-KeptPackage $kept $resolved)) { "  ok  OpenClaw $resolved is still on this PC from before, so step 2 has nothing to download" }
if ($plugins.Count -eq 0) { "  --  no npm-installed plugins (only bundled ones)" }
foreach ($plugin in $plugins) {
    $name = $plugin.Package; $enc = $name -replace '/', '%2f'
    if (-not $tv) { "  --  plugin $name $($plugin.Version) (couldn't check without a target version)"; continue }
    $new = $(if ($iv -and $tv -lt $iv) { Get-Misfit $plugin $resolved })   # going back: the plugin can be too new
    try {
        $null = Get-Json "https://registry.npmjs.org/$enc/$resolved"
        if ($new) { "  ok  plugin $name $($plugin.Version) $new, so this run gets its $resolved release too (a few minutes more)" }
        else { "  ok  plugin $name has a matching $resolved release (installed: $($plugin.Version))" }
    } catch {
        if ($new) { Warn "plugin $name $($plugin.Version) $new, and there's no $resolved release of it: OpenClaw will leave it out"; continue }
        try {
            $latest = Get-Json "https://registry.npmjs.org/$enc/latest"
            $range = "$($latest.peerDependencies.openclaw)"
            if (Test-VersionRange $range $tv) { "  ok  plugin $name $($latest.version) supports openclaw $range" }
            else { Warn "plugin $name has no $resolved release, and its newest ($($latest.version)) needs openclaw $range" }
        } catch { Warn "couldn't look up plugin $name on npm: $($_.Exception.Message)" }
    }
}

$others = @(Get-OpenClawCliProcesses)
"__STRAYS__:$($others.Count)"
if ($others.Count) {
    Warn "$($others.Count) other OpenClaw program(s) running -- they can block the install and stall the migration:"
    foreach ($o in $others) { "        openclaw $($o.Kind)  (PID $($o.Id), since $(if ($o.Started) { $o.Started.ToString('MMM d h:mm tt') } else { '?' }))" }
} else { "  ok  no other OpenClaw programs running" }

$h = Get-GatewayLockHolder
switch ("$($h.State)") {
    'blocker' { Warn "openclaw $($h.Kind) (PID $($h.Pid)) holds the gateway lock$(if ($h.Launcher) { ", started by $($h.Launcher)" })" }
    'gateway' { "  ok  gateway lock held by the gateway (PID $($h.Pid))" }
    default   { "  --  gateway lock: $($h.State)" }
}

foreach ($pair in @(@('npm global folder', $env:APPDATA), @('backup folder', $BackupDir))) {
    try {
        $root = [System.IO.Path]::GetPathRoot($pair[1])
        $free = (New-Object System.IO.DriveInfo($root)).AvailableFreeSpace / 1GB
        if ($free -lt 3) { Warn ("only {0:N1} GB free on {1} ({2})" -f $free, $root, $pair[0]) }
        else { "  ok  {0:N0} GB free on {1} ({2})" -f $free, $root, $pair[0] }
    } catch {}
}
$lastBackup = Get-ChildItem $BackupDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($lastBackup) { "  --  last backup: {0:N0} MB, {1}" -f ($lastBackup.Length / 1MB), $lastBackup.LastWriteTime.ToString('MMM d h:mm tt') }

try {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    if ($t.State -eq 'Disabled') { "  --  task '$TaskName' is Disabled -- the run re-enables it before starting the gateway" }
    else { "  ok  task '$TaskName' exists ($($t.State))" }
} catch { Warn "scheduled task '$TaskName' not found -- the gateway can't be restarted at the end" }
# Windows restarts by itself for updates outside its active hours, so at night: when overnight upgrades run.
if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { Warn "Windows is waiting to restart for an update, and may do that by itself in the middle of this run -- restart the PC first" }
try {
    $w = Get-ScheduledTask -TaskName 'OpenClaw Gateway Watchdog' -ErrorAction Stop
    "  --  watchdog task: $($w.State)$(if ($w.State -ne 'Disabled') { ' (paused during the run, resumed after)' })"
} catch {}

$chan = Complete-ChannelStatus $chan 30
if ($chan) {
    $on = @($chan.Accounts | Where-Object { $_.Ok }); $busy = @($chan.Accounts | Where-Object { $_.Busy })
    if ($on) { "  ok  connected: $(Join-Names $on.Name) (checked again afterwards)" }
    foreach ($a in @($chan.Accounts | Where-Object { -not $_.Ok })) { "  --  $($a.Name) isn't connected, already before this run: $($a.Why)" }
    if ($busy) { Warn "an agent is answering in $(Join-Names $busy.Name) right now -- this run can cut it off"; "__BUSY__:an agent is answering in $(Join-Names $busy.Name)" }
}
$cron = ConvertFrom-JobList (Read-StatusText $cron 30)
if ($cron -and $cron.Jobs) {
    $bad = @($cron.Jobs | Where-Object { $_.Trouble }); $busy = @($cron.Jobs | Where-Object { $_.Running } | ForEach-Object { "'$($_.Name)'" })
    if ($bad) { foreach ($j in $bad) { "  --  scheduled job '$($j.Name)', already before this run: it $($j.Trouble)" } } else { "  ok  scheduled jobs: $($cron.Jobs.Count), none failing" }
    if ($busy) { $m = "scheduled job$(if ($busy.Count -gt 1) { 's' }) running right now: $(Join-Names $busy)"; Warn "$m -- this run can cut $(if ($busy.Count -gt 1) { 'them' } else { 'it' }) off"; "__BUSY__:$m" }
}

$jam = Get-PcJam
if ($jam) { Warn "this PC is overloaded right now: $($jam.Waiting) threads are waiting for a processor$(if ($jam.Top) { " (busiest: $(Join-Names $jam.Top))" }) -- everything takes longer, also the time the gateway is offline"; '__JAM__:1' }

# Release risk: what's changed between the installed version and the target, and whether people
# are already reporting problems with the target. Several bad upgrades here (schema migrations,
# Windows-only startup hangs) were visible in the notes or issues before they were installed.
if ($tv -and (-not $iv -or $tv -gt $iv)) {
    ""
    "RELEASE RISK  (GitHub: releases $(if ($installed) { "after $installed " })up to $resolved, and open issues)"
    try {
        # Assign first: in PowerShell 5.1 a JSON array from Invoke-RestMethod goes down a pipeline
        # as ONE object unless it's unrolled from a variable.
        $raw = Get-Json 'https://api.github.com/repos/openclaw/openclaw/releases?per_page=50'
        $rels = @($raw | ForEach-Object { $_ } | Where-Object { -not $_.prerelease -and -not $_.draft })
        $targetRel = @($rels | Where-Object { "$($_.tag_name)" -eq "v$resolved" }) | Select-Object -First 1
        if ($targetRel -and $targetRel.published_at) { $script:targetPublished = ([datetime]$targetRel.published_at).ToUniversalTime() }
        $span = @($rels | Where-Object { $rv = Get-PlainVersion "$($_.tag_name)"; $rv -and $rv -le $tv -and (-not $iv -or $rv -gt $iv) } | Sort-Object { Get-PlainVersion "$($_.tag_name)" })
        if (-not $span) { "  --  no GitHub releases found in that range" }
        foreach ($r in $span) {
            $text = Get-ReleaseNotesText $r
            $notesCache["$($r.tag_name)"] = $text
            $breaking = @(); $winItems = @(); $otherItems = @()
            foreach ($it in (Get-NoteItems $text)) {
                $item = $it.Text -replace '\s*\(#\d+[^)]*\).*$', ''
                if ($item.Length -gt 150) { $item = $item.Substring(0, 147) + '...' }
                $all = "$($it.Text) $($it.More)"
                # "breaking" alone isn't enough: "fixes updates breaking links" is a fix, not a breaking change.
                if ($it.Head -match '(?i)breaking' -or $it.Text -match '(?i)^\W*breaking\b|breaking change') { $breaking += $item }
                elseif ($it.Head -match '(?i)\bwindows\b' -or $all -match '(?i)\bwindows\b|\bwin32\b') { $winItems += $item }
                elseif ($all -match '(?i)\bmigrat|\bschema\b|\bnode(\.js)?\s*(\d+|version)|\brequires?\b') { $otherItems += $item }
            }
            $notable = @($winItems) + @($otherItems)
            if ($breaking.Count) {
                Warn ("$($r.tag_name) lists $($breaking.Count) breaking change$(if ($breaking.Count -ne 1) { 's' }) -- read the notes first:")
                foreach ($b in ($breaking | Select-Object -First 4)) { "        $b" }
            } elseif ($notable.Count) {
                "  --  $($r.tag_name): $($winItems.Count) item(s) about Windows, $($otherItems.Count) about migrations / requirements:"
            } else {
                "  ok  $($r.tag_name): nothing about breaking changes, Windows or migrations"
            }
            foreach ($n in ($notable | Select-Object -First 3)) { "        $n" }
        }
    } catch { "  --  couldn't read GitHub releases: $($_.Exception.Message)" }
    try {
        # Only issues opened since the release came out: reports against this release, not old
        # issues that merely mention the number.
        $since = $(if ($script:targetPublished) { " created:>=" + $script:targetPublished.ToString('yyyy-MM-dd') } else { "" })
        $q = [uri]::EscapeDataString("repo:openclaw/openclaw is:issue is:open `"$resolved`"$since")
        $res = Get-Json "https://api.github.com/search/issues?q=$q&per_page=50"
        $items = @($res.items | ForEach-Object { $_ })
        $win = @($items | Where-Object { "$($_.title) $($_.body)" -match '(?i)\bwindows\b|win32|powershell|\.cmd\b' })
        $regr = @($items | Where-Object { ($_.labels.name -join ' ') -match '(?i)regression' })
        $what = "open GitHub issue(s) mention $resolved$(if ($since) { ' since its release' })"
        if ($win.Count -ge 3 -or $regr.Count -ge 1) {
            Warn ("$($res.total_count) $what -- $($win.Count) about Windows, $($regr.Count) labelled regression:")
        } elseif ($res.total_count -gt 0) {
            "  --  $($res.total_count) $what ($($win.Count) about Windows):"
        } else { "  ok  no $what" }
        $shown = @{}; foreach ($i in (@($regr) + @($win) + @($items))) { if ($shown.Count -ge 3 -or $shown.ContainsKey("$($i.number)")) { continue }; $shown["$($i.number)"] = 1; "        #$($i.number) $($i.title)" }
    } catch { "  --  couldn't search GitHub issues: $($_.Exception.Message)" }
}
"__WARN__:$warn"

if ($resolved) {
    ""
    "RELEASE NOTES  (github.com/openclaw/openclaw, v$resolved)"
    try {
        $rel = Get-Json "https://api.github.com/repos/openclaw/openclaw/releases/tags/v$resolved"
        if ($rel.published_at) { "__PUBLISHED__:" + ([datetime]$rel.published_at).ToUniversalTime().ToString('o') }
        $text = $(if ($notesCache.ContainsKey("$($rel.tag_name)")) { $notesCache["$($rel.tag_name)"] } else { Get-ReleaseNotesText $rel })
        $body = Format-NotesForDisplay $text
        $full = [regex]::Match("$($rel.body)", 'https://docs\.openclaw\.ai/releases/[\w.-]+').Value
        if (-not $full) { $full = "$($rel.html_url)" }
        if (-not $body) { "  (the release has no notes)" }
        else {
            if ($body.Length -gt 6000) { $body = $body.Substring(0, 6000) + "`n... (cut -- full notes: $full)" }
            foreach ($l in ($body -split "`r?`n")) { "  $l" }
        }
    } catch { "  (no GitHub release found for v$resolved)" }
}
'@

function Show-PreflightDialog([string]$Target, [string]$Action) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Before you $($Action.ToLower()): pre-flight check"
    $dlg.Size = New-Object System.Drawing.Size(720, 640)
    $dlg.MinimumSize = New-Object System.Drawing.Size(560, 420)
    $dlg.StartPosition = "CenterParent"
    $dlg.MaximizeBox = $true
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblHead = New-Object System.Windows.Forms.Label
    $lblHead.Location = New-Object System.Drawing.Point(15, 12)
    $lblHead.Size = New-Object System.Drawing.Size(675, 22)
    $lblHead.Anchor = "Top, Left, Right"
    $lblHead.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
    $lblHead.Text = "$Action OpenClaw to $Target -- checking..."
    $dlg.Controls.Add($lblHead)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(15, 40)
    $txt.Size = New-Object System.Drawing.Size(675, 470)
    $txt.Anchor = "Top, Bottom, Left, Right"
    $txt.Multiline = $true
    $txt.ScrollBars = "Vertical"
    $txt.ReadOnly = $true
    $txt.BackColor = [System.Drawing.Color]::White
    $txt.Font = New-Object System.Drawing.Font("Consolas", 9)
    $dlg.Controls.Add($txt)
    $dlg.Add_Shown({ $txt.Select(0, 0) }.GetNewClosure())   # not all of it in blue

    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Location = New-Object System.Drawing.Point(15, 516)
    $chk.Size = New-Object System.Drawing.Size(675, 22)
    $chk.Anchor = "Bottom, Left, Right"
    $chk.Text = "Close the other OpenClaw programs listed above first, and keep them closed during the run (recommended)"
    $chk.Checked = $true
    $chk.Visible = $false
    $dlg.Controls.Add($chk)

    # Only for a version that can't read today's data: ticking it is the go-ahead for that.
    $chkData = New-Object System.Windows.Forms.CheckBox
    $chkData.Location = New-Object System.Drawing.Point(15, 492)
    $chkData.Size = New-Object System.Drawing.Size(675, 22)
    $chkData.Anchor = "Bottom, Left, Right"
    $chkData.Visible = $false
    $dlg.Controls.Add($chkData)

    $btnGo = New-Object System.Windows.Forms.Button
    $btnGo.Location = New-Object System.Drawing.Point(480, 548)
    $btnGo.Size = New-Object System.Drawing.Size(100, 30)
    $btnGo.Anchor = "Bottom, Right"
    $btnGo.Text = $Action
    $btnGo.Enabled = $false
    $btnGo.DialogResult = [System.Windows.Forms.DialogResult]::OK
    Set-FlatButtonStyle $btnGo -Primary $true
    $dlg.Controls.Add($btnGo)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Location = New-Object System.Drawing.Point(590, 548)
    $btnCancel.Size = New-Object System.Drawing.Size(100, 30)
    $btnCancel.Anchor = "Bottom, Right"
    $btnCancel.Text = "Cancel"
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    Set-FlatButtonStyle $btnCancel
    $dlg.Controls.Add($btnCancel)
    $dlg.CancelButton = $btnCancel

    $nl = "`r`n"
    $plan = @(
        "WHAT THIS RUN WILL DO",
        "  1. Pause the gateway watchdog so it can't restart the gateway mid-run",
        "  2. Install openclaw@<version> with npm next to the current version, and meanwhile back up",
        "     config, credentials, sessions and workspaces to $backupDir",
        "  3. Stop the gateway (openclaw gateway stop --force) -- OpenClaw is offline from here",
        "  4. Close other OpenClaw programs, if the box below is ticked",
        "  5. Put the new version in place; the current one is kept for a quick roll-back",
        "  6. openclaw doctor --fix -- database migrations; usually minutes, stopped after 60",
        "  7. Start task '$TaskName' and wait for port 18789 (up to 45 min while a gateway is alive)",
        "  8. Resume the watchdog",
        "", "")
    $planData = @(
        "WHAT THIS RUN WILL DO",
        "  1. Check and unpack the backup, and get openclaw@<version> ready",
        "  2. Pause the gateway watchdog so it can't restart the gateway mid-run",
        "  3. Stop the gateway (openclaw gateway stop --force) -- OpenClaw is offline from here",
        "  4. Close other OpenClaw programs, if the box below is ticked",
        "  5. Put that version and its data in place. Today's settings, credentials, chats and agents",
        "     move to a folder next to .openclaw. The agents' workspace files stay as they are",
        "  6. openclaw doctor --fix, then start task '$TaskName' and wait for port 18789",
        "  7. If the gateway doesn't come up: put today's version and data back",
        "  8. Resume the watchdog",
        "", "")
    $st = @{ Plan = $plan; Data = ''; Block = $false; Run = $null; Seen = 0; Lines = (New-Object System.Collections.Generic.List[string]); Resolved = $null; Strays = 0; Warn = -1; Started = (Get-Date) }
    $st.Run = Start-BackgroundScript -ScriptText $preflightScriptText -ArgumentList @($Target, $backupDir, $TaskName)
    $txt.Text = ($plan -join $nl) + "CHECKS$nl  ...running (needs npm and GitHub; a few seconds)"
    $ready = { $btnGo.Enabled = (-not $st.Block -and (-not $st.Data -or $chkData.Checked)) }.GetNewClosure()
    $chkData.Add_CheckedChanged($ready)

    $tick = New-Object System.Windows.Forms.Timer
    $tick.Interval = 250
    $tick.Add_Tick({
      try {
        $out = $st.Run.Output
        $changed = $false
        while ($st.Seen -lt $out.Count) {
            $line = "$($out[$st.Seen])"; $st.Seen++
            if ($line -like '__TARGET__:*') {
                $parts = $line.Substring(11) -split '\|', 2
                if ($parts[0]) { $st.Resolved = $parts[0] }
                $from = $(if ($parts[1]) { "$($parts[1]) -> " } else { "" })
                $lblHead.Text = "$Action OpenClaw: $from$(if ($st.Resolved) { $st.Resolved } else { $Target })"
                foreach ($p in $plan, $planData) { for ($i = 0; $i -lt $p.Count; $i++) { $p[$i] = $p[$i].Replace('openclaw@<version>', "openclaw@$(if ($st.Resolved) { $st.Resolved } else { $Target })") } }
            } elseif ($line -like '__STRAYS__:*') {
                $st.Strays = [int]$line.Substring(11)
                $chk.Visible = ($st.Strays -gt 0)
            } elseif ($line -like '__DATA__:*') {
                $st.Data = $line.Substring(9); $st.Plan = $planData
                $chkData.Text = "Yes, also go back to OpenClaw's data of $((Get-Item -LiteralPath $st.Data).LastWriteTime.ToString('MMM d, h:mm tt')). Newer chats and settings are set aside."
                $txt.Height -= 24; $chkData.Visible = $true
            } elseif ($line -eq '__BLOCK__') { $st.Block = $true
            } elseif ($line -like '__BUSY__:*' -or $line -like '__JAM__:*') { # for the overnight upgrade
            } elseif ($line -like '__WARN__:*') {
                $st.Warn = [int]$line.Substring(9)
                & $ready
            } elseif ($line -like '__PUBLISHED__:*') {
                $released = [datetime]$line.Substring(14)
                $st.Lines.Add("  (released $(Format-Minutes ((Get-Date).ToUniversalTime() - $released.ToUniversalTime()).TotalMinutes) ago)")
            } else { $st.Lines.Add($line) }
            $changed = $true
        }
        $done = $st.Run.Async.IsCompleted
        if ($changed -or $done) {
            $tail = $(if ($done) { "" } else { "$nl  ...still checking" })
            $txt.Text = ($st.Plan -join $nl) + ($st.Lines -join $nl) + $tail
        }
        if ($done) {
            $tick.Stop()
            & $ready
            if ($st.Warn -gt 0) {
                $lblHead.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
                $lblHead.Text += "  ($($st.Warn) warning$(if ($st.Warn -ne 1) { 's' }) -- see '!' lines)"
            } elseif ($st.Warn -eq 0) {
                $lblHead.ForeColor = [System.Drawing.Color]::Green
                $lblHead.Text += "  (all checks passed)"
            }
        } elseif (((Get-Date) - $st.Started).TotalSeconds -gt 30) {
            & $ready   # don't hold the run hostage to a slow network
        }
      } catch { Log "PREFLIGHT TICK ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $tick.Start()

    Limit-ToScreen $dlg
    $result = $dlg.ShowDialog($form)
    $tick.Stop(); $tick.Dispose()
    try {
        if (-not $st.Run.Async.IsCompleted) { $null = $st.Run.PS.BeginStop($null, $null) } else { $st.Run.PS.Dispose() }
    } catch {}
    $dlg.Dispose()
    if ($result -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    Log "Pre-flight accepted: $Action to $(if ($st.Resolved) { $st.Resolved } else { $Target }), strays=$($st.Strays), warnings=$($st.Warn), stopOthers=$($chk.Checked)$(if ($st.Data) { ", with the data of $(Split-Path $st.Data -Leaf)" })"
    [PSCustomObject]@{
        Target     = $(if ($st.Resolved) { $st.Resolved } else { $Target })
        StopOthers = ($st.Strays -gt 0 -and $chk.Checked)
        DataFrom   = $st.Data
    }
}

# Upgrade and Rollback (by hand, overnight, or after a failed health check) all start here, so the
# health check that follows knows what was installed before. $Auto = nobody is watching.
$script:jobFrom = $null; $script:jobTarget = $null; $script:jobAuto = $false; $script:jobResult = $null; $script:jobWhy = ''; $script:jobOffline = ''; $script:jobChannels = ''
# $DataFrom: a backup whose data goes back together with the older version (Get-RollbackPlan).
function Start-OpenClawJob([string]$Kind, [string]$Target, [bool]$StopOthers, [bool]$Auto, [string]$DataFrom = '') {
    Stop-HealthWatch 'another upgrade or rollback started'
    $script:jobFrom = "$(ConvertTo-PlainVersion $lblCurrent.Text)"
    $script:jobTarget = $Target
    $script:jobAuto = $Auto
    $script:jobResult = $null; $script:jobWhy = ''; $script:jobOffline = ''; $script:jobChannels = ''
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $script:jobKind = $Kind
    if ($Kind -eq 'rollback') {
        $lblStatus.Text = "Rolling back to $Target..."
        Write-RunMarker "==== Rollback to $Target started$(if ($DataFrom) { ", with the data of $(Split-Path $DataFrom -Leaf)" })$(if ($Auto) { ' (automatic)' }) ===="
    } else {
        $lblStatus.Text = "Upgrading..."
        Write-RunMarker "==== Upgrade Now started (target: $Target)$(if ($DataFrom) { ", with the data in $(Split-Path $DataFrom -Leaf)" })$(if ($Auto) { ' (overnight, automatic)' }) ===="
    }
    $script:bgRun = $(if ($DataFrom) { Start-BackgroundScript -ScriptText $restoreJobScriptText -ArgumentList @($DataFrom, (Get-BackupScript), $TaskName, $false, $StopOthers, $Target) }
                      else { Start-BackgroundScript -ScriptText $upgradeScriptText -ArgumentList @($Target, $TaskName, $backupDir, $StopOthers) })
    $script:timer.Start()
}

# --- What doctor --fix said ---------------------------------------------------------------------
# Some twenty boxes, most of them for information, in the middle of a long log. These pick out the ones that ask
# something of the user, put the usual ones in plain words, and know which ones the run before didn't have.
$doctorNotesSrc = @'
$doctorRules = @(
    @{ Is = 'will lose access'; Short = "A scheduled job may do less from its next run on"
       Means = "OpenClaw has tightened what scheduled jobs may do. The ones named below can't use what's listed there any more. That's fine, unless their work needs it: have a look at how their next run goes." }
    @{ Is = 'scheduled tool authority: [1-9]'; Short = "A scheduled job has no record of which tools it may use"
       Means = "It was made by an older OpenClaw. If it can't do its work any more, give it its tools with the command below, or delete it and have OpenClaw set it up again." }
    @{ Is = 'plaintext secret'; Short = "A password or key can be read in OpenClaw's settings file"
       Means = "Every program and agent that can read openclaw.json can read it too. OpenClaw can keep it somewhere safer: 'openclaw secrets configure' takes you through it." }
    @{ Is = 'former onboarding defaults'; Short = "A model's answers may be cut shorter than they need to be"
       Means = "Its settings still hold an older default for the longest answer. If you didn't choose that yourself, you can remove maxTokens from that model in OpenClaw's settings." }
    @{ Is = 'skills? (is|are) not usable'; Short = "A skill can't be used on this PC"
       Means = "Something it needs isn't installed or set up. That only matters if you use that skill." }
    @{ Is = 'generate completion cache'; Short = "The Tab key may not complete openclaw's commands"
       Means = "That only matters if you type openclaw commands yourself. The command below puts it right." }
)
# The boxes in these lines:  o  Title ---+  /  |  text  |  /  +---+  (or the same with real line-drawing characters).
function Get-DoctorNotes([string[]]$Lines) {
    $title = ''; $text = $null; $wide = 0
    foreach ($l in @($Lines) + '+--+') {
        if ($l.IndexOf('--') -ge 0 -or $l.IndexOf([char]0x2500) -ge 0) {
            $starts = $l -match '^\s*[o\u25C7]\s+(\S.*?)\s+[-\u2500]{2,}[+\u256E]?\s*$'; $next = $(if ($starts) { $Matches[1] })
            if ($starts -or $l -match '^\s*[+\u251C\u2570][-\u2500]+[+\u256F]\s*$') {
                if ($null -ne $text -and $text.Count) { ConvertTo-DoctorNote $title $text $wide }
                $wide = 0; $title = $next; $text = $(if ($starts) { ,(New-Object System.Collections.ArrayList) } else { $null })
                continue
            }
        }
        if ($null -eq $text) { continue }
        $t = $l.Trim(); if (-not $t -or $t[0] -notin '|', [char]0x2502) { continue }
        $t = $t.Substring(1); if ($t -and $t[$t.Length - 1] -in '|', [char]0x2502) { $t = $t.Substring(0, $t.Length - 1); $wide = [math]::Max($wide, $t.Length - 4) }
        [void]$text.Add(($t -replace '^ {1,2}', '').TrimEnd())
    }
}
function ConvertTo-DoctorNote([string]$Title, [string[]]$Lines, [int]$Wide) {
    # A line that only ended because the next word didn't fit into the box goes on in the next one.
    $out = New-Object System.Collections.ArrayList; $before = ''
    foreach ($l in $Lines) {
        $t = $l.Trim()
        if ($before -and $t -and $t -notmatch '^- ' -and $before.Length + 1 + ($t -split ' ')[0].Length -gt $Wide) { $out[$out.Count - 1] += " $t" } elseif ($t) { [void]$out.Add($t) }
        $before = $l
    }
    # How a plugin is built: hundreds of lines, for its author.
    $say = @($out | Where-Object { $_ -notmatch '^Plugin runtime compatibility:' })
    $all = $say -join "`r`n"; $rule = $null; $ask = $false; $short = ''
    if ($say -and $Title -notmatch '^(Update history|Doctor changes|Plugin registry|Runtime capabilities.*|Database engines|Gateway service definition)$') {
        foreach ($r in $doctorRules) { if ($all -match $r.Is) { $rule = $r; break } }
        $hit = @($say | Where-Object { $_ -match '\bwarning\b|will lose|\bfailed\b|\bmanually\b|\bexpire[sd]?\b|\bunsupported\b|\bdeprecated\b|could ?n[o'']t|cannot|action required|needs? attention|\bmissing\b' -and $_ -notmatch 'tool authority: 0 enabled' })
        $ask = [bool]$rule -or [bool]$hit -or $Title -eq 'Doctor warnings'
        $short = $(if ($rule) { $rule.Short } elseif ($hit) { $hit[0] } else { $say[0] })
    } elseif ($say) { $short = $say[0] } else { $all = 'About how plugins are built. Nothing to act on.'; $short = $all }
    $short = ($short -replace '^- ', '' -replace '\s+', ' ').Trim(); if ($short.Length -gt 160) { $short = $short.Substring(0, 157) + '...' }
    # Dates, versions and numbers change from run to run; that doesn't make it a new note.
    $key = "$Title|$all".ToLower() -replace '[0-9a-f]{8}-[0-9a-f-]{27}|\b[0-9a-f]{12,}\b|\d[\d.:,]*', '#' -replace '\s+', ' '
    [pscustomobject]@{ Title = $Title; Ask = $ask; Short = $short; Means = $(if ($rule) { $rule.Means } else { '' }); Text = $all; Key = $key; New = $false; Hidden = $false; Order = $(if ($rule) { [array]::IndexOf($doctorRules, $rule) + 1 } elseif ($ask) { 0 } else { 99 }) }
}
# Notes the user doesn't want to be reminded of. Kept as a fingerprint of their text, so one that says something else
# (another job, say) shows up again.
function Get-NoteId([string]$Key) { $h = [Security.Cryptography.SHA256]::Create(); try { ([BitConverter]::ToString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($Key))) -replace '-', '').Substring(0, 24).ToLower() } finally { $h.Dispose() } }
function Get-HiddenNotes([string]$RunsLog, [string]$File = 'doctor-notes-hidden.json') { try { @((Get-Content -LiteralPath (Join-Path (Split-Path $RunsLog) $File) -Raw -ErrorAction Stop | ConvertFrom-Json) | ForEach-Object { "$_" }) } catch {} }
function Set-HiddenNote([string]$RunsLog, [string]$Key, [bool]$Hide, [string]$File = 'doctor-notes-hidden.json') {
    $id = Get-NoteId $Key; $all = @(@(Get-HiddenNotes $RunsLog $File) | Where-Object { $_ -and $_ -ne $id }); if ($Hide) { $all += $id }
    [IO.File]::WriteAllText((Join-Path (Split-Path $RunsLog) $File), (ConvertTo-Json -InputObject @($all) -Compress))
}
# The last run in this tool's log with such boxes. Latest: no other run came after it.
function Get-LastDoctorNotes([string]$RunsLog) {
    $all = $null; try { $all = [IO.File]::ReadAllLines($RunsLog) } catch { return }
    $end = $all.Count; $runs = 0; $last = $null
    for ($i = $all.Count - 1; $i -ge 0; $i--) {
        if ($all[$i].IndexOf('==== ') -lt 0 -or $all[$i] -notmatch '^\W?(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)  ==== (.+?) started\b(.*?)=*$') { continue }
        $at = $Matches[1]; $what = $Matches[2]; $more = $Matches[3]; $runs++
        $l = @(for ($n = $i + 1; $n -lt $end; $n++) { if ($all[$n].Length -gt 21) { $all[$n].Substring(21) } }); $end = $i
        $notes = @(Get-DoctorNotes $l); if (-not $notes) { continue }
        if ($last) { $had = @($notes | ForEach-Object { $_.Key }); foreach ($x in $last.Notes) { $x.New = $x.Key -notin $had }; break }
        $to = $(if ("$what $more" -match '\d{4}\.\d+\.\d+[\w.-]*') { " to $($Matches[0])" })
        $last = [pscustomobject]@{ At = [datetime]::ParseExact($at, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture); Latest = ($runs -eq 1); Notes = $notes
                                   What = $(if ($what -match '^Upgrade') { "the upgrade$to" } elseif ($what -match '^Rollback') { "the rollback$to" } elseif ($what -match '^Restore') { 'restoring a backup' } else { "'Run Doctor'" }) }
    }
    $hide = @(Get-HiddenNotes $RunsLog)
    if ($last -and $hide) { foreach ($x in $last.Notes) { if ($x.Ask -and (Get-NoteId $x.Key) -in $hide) { $x.Hidden = $true; $x.Ask = $false; $x.New = $false } } }
    if ($last) { $last.Notes = @($last.Notes | Sort-Object @{ e = { -not $_.Ask } }, @{ e = { -not $_.New } }, Order, Title); $last }
}
'@
. ([scriptblock]::Create($doctorNotesSrc))

# In the log, after a run: only what asks something of the user. Returns how many of those are new.
function Write-DoctorNotes {
    $d = Get-LastDoctorNotes $runLogFile; if (-not $d -or -not $d.Latest) { return 0 }
    $ask = @($d.Notes | Where-Object { $_.Ask }); if (-not $ask) { return 0 }
    $new = @($ask | Where-Object { $_.New }).Count
    Append-Log "Doctor left $($ask.Count) note$(if ($ask.Count -gt 1) { 's' }) worth a look$(if ($new) { " ($new new since the last time)" }). In plain words, and what to do: Upgrade Results > Doctor's Notes."
    foreach ($x in $ask) { Append-Log "  - $($x.Short)$(if ($x.New) { ' (new)' })" }
    $new
}

function Show-DoctorNotes($Owner = $form) {
    $d = Get-LastDoctorNotes $runLogFile; $st = @{ Notes = @(if ($d) { $d.Notes }) }
    $top = { $n = $st.Notes.Count; $ask = @($st.Notes | Where-Object { $_.Ask }).Count; $hid = @($st.Notes | Where-Object { $_.Hidden }).Count
        "What 'openclaw doctor --fix' said on $($d.At.ToString('dddd, MMM d, h:mm tt')), as part of $($d.What). $(if ($ask) { "$ask of its $n notes $(if ($ask -gt 1) { 'are' } else { 'is' }) worth a look." } elseif ($hid) { "You've hidden what was worth a look." } else { 'Nothing in it asks anything of you.' })" }.GetNewClosure()
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Upgrade Tool for OpenClaw - Doctor's notes"
    $dlg.Size = New-Object System.Drawing.Size(800, 560); $dlg.MinimumSize = New-Object System.Drawing.Size(680, 440)
    $dlg.StartPosition = "CenterParent"; $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9); $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblTop = New-Object System.Windows.Forms.Label
    $lblTop.Location = New-Object System.Drawing.Point(15, 12); $lblTop.Size = New-Object System.Drawing.Size(755, 34); $lblTop.Anchor = "Top, Left, Right"
    $lblTop.Text = $(if (-not $d) { "Nothing yet: this tool's log has no run of 'openclaw doctor --fix'. Each upgrade runs it, and what it had to say shows up here." }
        else { & $top })
    $dlg.Controls.Add($lblTop)

    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point(15, 50); $lv.Size = New-Object System.Drawing.Size(755, 190); $lv.Anchor = "Top, Left, Right"
    $lv.View = "Details"; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false; $lv.ShowItemToolTips = $true
    [void]$lv.Columns.Add("", 55); [void]$lv.Columns.Add("About", 150); [void]$lv.Columns.Add("In short", 525)
    $dlg.Controls.Add($lv)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(15, 248); $txt.Size = New-Object System.Drawing.Size(755, 220); $txt.Anchor = "Top, Bottom, Left, Right"
    $txt.Multiline = $true; $txt.ReadOnly = $true; $txt.ScrollBars = "Vertical"; $txt.BackColor = [System.Drawing.Color]::White
    $dlg.Controls.Add($txt)

    $chkAll = New-Object System.Windows.Forms.CheckBox
    $chkAll.Location = New-Object System.Drawing.Point(17, 480); $chkAll.Size = New-Object System.Drawing.Size(230, 24); $chkAll.Anchor = "Left, Bottom"
    $more = { $rest = @($st.Notes | Where-Object { -not $_.Ask }).Count; $chkAll.Text = "Also show $rest more note$(if ($rest -ne 1) { 's' })"; $chkAll.Visible = $rest -gt 0 }.GetNewClosure()
    & $more; $chkAll.Checked = -not @($st.Notes | Where-Object { $_.Ask }).Count
    $dlg.Controls.Add($chkAll)

    $btnCopy = New-Object System.Windows.Forms.Button
    $btnCopy.Location = New-Object System.Drawing.Point(572, 478); $btnCopy.Size = New-Object System.Drawing.Size(95, 30); $btnCopy.Anchor = "Right, Bottom"; $btnCopy.Text = "Copy"; $btnCopy.Enabled = [bool]$st.Notes.Count
    $btnHide = New-Object System.Windows.Forms.Button
    $btnHide.Location = New-Object System.Drawing.Point(439, 478); $btnHide.Size = New-Object System.Drawing.Size(125, 30); $btnHide.Anchor = "Right, Bottom"; $btnHide.Text = "Hide This Note"; $btnHide.Enabled = $false
    $toolTip.SetToolTip($btnHide, "Dealt with, or doesn't matter to you: it isn't counted or mentioned any more. If doctor says something else about it one day, it shows up again.")
    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Location = New-Object System.Drawing.Point(675, 478); $btnClose.Size = New-Object System.Drawing.Size(95, 30); $btnClose.Anchor = "Right, Bottom"; $btnClose.Text = "Close"; $btnClose.DialogResult = "Cancel"
    $dlg.Controls.AddRange(@($btnHide, $btnCopy, $btnClose)); $dlg.CancelButton = $btnClose; Set-FlatButtonStyle $btnHide; Set-FlatButtonStyle $btnCopy; Set-FlatButtonStyle $btnClose

    $say = { param($x) $(if ($x.Means) { "$($x.Title): $($x.Short)$(if ($x.New) { ' (new)' })`r`n`r`n$($x.Means)`r`n`r`nIn doctor's own words:" } else { "$($x.Title)$(if ($x.New) { ' (new)' }):" }) + "`r`n$($x.Text)" }
    $fill = {
        $lv.Items.Clear(); $txt.Text = ''
        foreach ($x in $st.Notes) {
            if (-not $x.Ask -and -not $chkAll.Checked) { continue }
            $it = New-Object System.Windows.Forms.ListViewItem($(if ($x.New) { 'New' } elseif ($x.Hidden) { 'Hidden' } else { '' })); [void]$it.SubItems.Add($x.Title); [void]$it.SubItems.Add($x.Short)
            $it.ForeColor = $(if (-not $x.Ask) { [System.Drawing.Color]::Gray } elseif ($x.New) { [System.Drawing.Color]::FromArgb(255, 200, 100, 0) } else { $colorText })
            $it.ToolTipText = $x.Short; $it.Tag = $x; [void]$lv.Items.Add($it)
        }
        if ($lv.Items.Count) { $lv.Items[0].Selected = $true } else { $btnHide.Enabled = $false }
    }.GetNewClosure()
    $lv.Add_SelectedIndexChanged({
        $x = $(if ($lv.SelectedItems.Count) { $lv.SelectedItems[0].Tag }); $btnHide.Enabled = [bool]($x -and ($x.Ask -or $x.Hidden)); $btnHide.Text = $(if ($x -and $x.Hidden) { 'Show It Again' } else { 'Hide This Note' })
        if ($x) { $txt.Text = & $say $x }
    }.GetNewClosure())
    $btnHide.Add_Click({
        $x = $(if ($lv.SelectedItems.Count) { $lv.SelectedItems[0].Tag }); if (-not $x) { return }
        try { Set-HiddenNote $runLogFile $x.Key (-not $x.Hidden); Log "Doctor's notes: '$($x.Title)' $(if ($x.Hidden) { 'shown again' } else { 'hidden' })" } catch { Log "NOTES HIDE ERROR: $($_.Exception.Message)"; return }
        $st.Notes = @((Get-LastDoctorNotes $runLogFile).Notes); $lblTop.Text = & $top; & $more; & $fill
    }.GetNewClosure())
    $chkAll.Add_CheckedChanged({ & $fill }.GetNewClosure())
    $btnCopy.Add_Click({
        try { Set-ClipboardText (Protect-ReportText ((@($lv.Items | ForEach-Object { & $say $_.Tag }) -join "`r`n`r`n---`r`n`r`n"))); $lblTop.Text = "Copied (your Windows user name is replaced with <user>)." }
        catch { Log "NOTES COPY ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $dlg.Add_Shown({ & $fill }.GetNewClosure())
    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($Owner)
    $dlg.Dispose()
}

# --- Diagnose & Fix ------------------------------------------------------------------------------
# One window that checks for every trap this tool's own history ran into (README "lessons"), in
# plain words, with a one-click fix where a safe one exists. The checks run in a Runspace and
# stream their results, so the quick ones show at once and the four `openclaw` calls (~5 s each)
# fill in last. Nothing here changes anything until a Fix button is clicked and confirmed.
# param() must stay the very first statement of the script text (see the README lesson), so it is
# prepended here and the shared helper code follows it.
# $key: for a finding that can be hidden (Get-NoteId's fingerprint of it).
$diagResultSrc = @'
function New-DiagResult($id, $status, $title, $finding, $detail, $fix = '', $fixText = '', $fixArg = '', $key = '') {
    [pscustomobject]@{ Kind = 'diag'; Id = $id; Status = $status; Title = $title; Finding = $finding
                       Detail = $detail; Fix = $fix; FixText = $fixText; FixArg = "$fixArg"; Key = "$key" }
}

'@
$diagChecksSrc = "param(`$TaskName, `$RunsLog)`r`n" + $doctorNotesSrc + "`r`n" + $openClawProcSrc + $invokeOpenClawCommandSrc + "`r`n" + $speedSrc + "`r`n" + $channelSrc + $pluginFitSrc + $securitySrc + "`r`n" + $diagResultSrc + @'
function Get-PlainVer([string]$s) { if ($s -match '(\d+)\.(\d+)(?:\.(\d+))?') { [version]("{0}.{1}.{2}" -f $Matches[1], $Matches[2], $(if ($Matches[3]) { $Matches[3] } else { 0 })) } }
function Test-Port([int]$Port) {
    $c = New-Object System.Net.Sockets.TcpClient
    try { $a = $c.BeginConnect('127.0.0.1', $Port, $null, $null); ($a.AsyncWaitHandle.WaitOne(800) -and $c.Connected) } catch { $false } finally { $c.Close() }
}
function Format-Took([double]$s) { "{0}m {1:00}s" -f [math]::Floor($s / 60), ($s % 60) }
$oc = Join-Path $env:USERPROFILE '.openclaw'

# --- Node.js and the openclaw command ---------------------------------------------------------
$node = Get-Command node.exe -ErrorAction SilentlyContinue | Select-Object -First 1
$nodeVer = $null
if ($node) { try { $nodeVer = "$(& $node.Source --version 2>$null | Select-Object -First 1)".Trim() } catch {} }
$cmdHits = @(& where.exe openclaw 2>$null | Where-Object { $_ })
$psHits = @(Get-Command openclaw -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source } | Where-Object { $_ })
$shim = @($cmdHits | Where-Object { $_ -match '\.(cmd|bat|exe)$' })[0]
$engines = ''; $pkgVer = ''
if ($shim) {
    $pj = Join-Path (Split-Path $shim) 'node_modules\openclaw\package.json'
    if (Test-Path $pj) { try { $pkg = Get-Content $pj -Raw | ConvertFrom-Json; $engines = "$($pkg.engines.node)"; $pkgVer = "$($pkg.version)" } catch {} }
}
if (-not $node) {
    New-DiagResult 'node' 'FAIL' 'Node.js' "Node.js isn't installed, or isn't on PATH." "OpenClaw runs on Node.js. This tool can get the version that OpenClaw needs from nodejs.org, and puts it on your PATH." 'ui-install-openclaw' 'Install Node.js...'
} else {
    $need = Get-PlainVer $engines; $have = Get-PlainVer $nodeVer
    if ($need -and $have -and $have -lt $need) {
        New-DiagResult 'node' 'FAIL' 'Node.js' "Node $nodeVer is too old: OpenClaw $pkgVer needs $engines." "Install a newer Node.js (LTS) from nodejs.org. OpenClaw's own package says which versions it supports (engines: $engines)." 'ui-node' 'Update Node.js...'
    } else {
        New-DiagResult 'node' 'OK' 'Node.js' ("Node $nodeVer" + $(if ($engines) { " (OpenClaw needs $engines)" })) "Found at $($node.Source)."
    }
}
if (-not $cmdHits -and -not $psHits) {
    New-DiagResult 'cli' 'FAIL' 'openclaw command' "OpenClaw isn't installed: there's no openclaw command on PATH." "This tool can install it from npm, and then opens OpenClaw's own setup. By hand:  npm install -g openclaw@latest" 'ui-install-openclaw' 'Install OpenClaw...'
} elseif (-not $shim) {
    New-DiagResult 'cli' 'FAIL' 'openclaw command' "openclaw is only a PowerShell script here (.ps1), so cmd.exe can't run it." ("Found: " + ($psHits -join ', ') + "`r`n`r`nThis tool, the watchdog and OpenClaw's own gateway task start OpenClaw through cmd.exe, which can't run .ps1 files and quietly picks up a different program instead. Reinstalling with npm (npm install -g openclaw@latest) creates the openclaw.cmd launcher next to it.")
} else {
    New-DiagResult 'cli' 'OK' 'openclaw command' ("Found" + $(if ($pkgVer) { ", version $pkgVer" })) "cmd.exe runs: $shim"
}

# --- A run of this tool that was cut off --------------------------------------------------------
# The watchdog writes it down, and it goes away once such a run has gone through (Clear-CutOff).
$cut = $null; try { $cut = Get-Content -LiteralPath (Join-Path $oc 'upgrade-tool-cut-off.json') -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
if ($cut -and $cut.what -and ((Get-Date) - [datetime]$cut.at).TotalDays -lt 14) {
    $what = "$($cut.what)"; $f = "$($what.Substring(0, 1).ToUpper())$($what.Substring(1)) of $(([datetime]$cut.at).ToString('MMM d, h:mm tt')) didn't finish."
    $d = "The PC restarted, or this tool was closed, in the middle of it."
    if ($what -like 'the restore*') { New-DiagResult 'cutoff' 'WARN' 'Cut-off run' $f "$d If something is missing now: what was there before is set aside, and the Backups window can put it back. Or restore the backup once more." 'ui-backups' 'Open Backups' }
    elseif ($what -like 'the installation*') { New-DiagResult 'cutoff' 'WARN' 'Cut-off run' $f "$d Nothing is half there: OpenClaw is only put in place once it's complete. Do it once more." 'ui-install-openclaw' 'Install OpenClaw...' }
    elseif ($what -like 'the Node.js*') { New-DiagResult 'cutoff' 'WARN' 'Cut-off run' $f "$d If the gateway doesn't run (below), do the Node.js update once more." 'ui-node' 'Open the Node.js update' }
    else { New-DiagResult 'cutoff' 'WARN' 'Cut-off run' $f "$d OpenClaw's data may not be fully converted. 'openclaw doctor --fix' checks that and finishes it. The gateway is offline meanwhile, usually for several minutes." 'ui-doctor' 'Run doctor --fix' }
}

# --- Gateway task, port, lock and process -----------------------------------------------------
$gt = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
$up = Test-Port 18789
if (-not $gt) {
    New-DiagResult 'gwtask' 'FAIL' 'Gateway task' "There's no '$TaskName' scheduled task." "On Windows the OpenClaw gateway runs as a scheduled task, which OpenClaw makes itself (openclaw gateway install). The window behind the button shows what is still missing." 'ui-install-openclaw' 'Set It Up...'
} elseif ("$($gt.State)" -eq 'Disabled') {
    New-DiagResult 'gwtask' 'FAIL' 'Gateway task' "The gateway task is disabled, so nothing will start the gateway." "openclaw doctor --fix disables this task while it repairs, and sometimes doesn't turn it back on (a known OpenClaw bug, worse if doctor gets interrupted). The fix enables the task and starts it." 'enable-gwtask' 'Enable the task and start the gateway'
} else {
    $gi = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    New-DiagResult 'gwtask' 'OK' 'Gateway task' "Enabled ($($gt.State))" ("Last run: $(if ($gi) { $gi.LastRunTime } else { '?' }), result 0x{0:X}" -f $(if ($gi) { [int64]$gi.LastTaskResult } else { 0 }))
}
$gn = Get-GatewayNodePath; $anew = "This writes that file anew, with the Node.js that runs OpenClaw's commands (in a terminal window, as administrator):  openclaw gateway install --force"
if ($gn -and -not (Test-Path -LiteralPath $gn)) {
    New-DiagResult 'gwnode' 'FAIL' 'Gateway start' "The gateway can't start: the Node.js that it's set to use is gone." "Its start file (~\.openclaw\gateway.cmd) names $gn.$(if ($gn -match '\\fnm_multishells\\') { ' That is a folder which fnm, a manager of Node.js versions, makes for one terminal window and removes with it.' })`r`n`r`n$anew"
} elseif ($gn -match '\\fnm_multishells\\|\\bun-node-') {
    New-DiagResult 'gwnode' 'WARN' 'Gateway start' "The gateway is set to use a Node.js that won't stay." "Its start file (~\.openclaw\gateway.cmd) names $gn. $(if ($gn -match '\\bun-node-') { "That is Bun's stand-in for Node.js, in a temporary folder." } else { 'That is a folder which fnm, a manager of Node.js versions, makes for one terminal window and removes with it.' }) Once it's gone, the gateway doesn't start any more.`r`n`r`n$anew"
}
# Of another OpenClaw that was here before, say. One whose program is still there can be meant: a gateway of its own for another profile.
foreach ($t in @(Get-ScheduledTask -TaskName "$TaskName*" -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -ne $TaskName -and $_.TaskName -notlike '*Watchdog*' -and "$($_.State)" -ne 'Disabled' })) {
    $gone = @([regex]::Matches([Environment]::ExpandEnvironmentVariables("$(@($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ')"), '(?i)[a-z]:\\[^"<>|*?\r\n]+?\.(?:cmd|bat|vbs|ps1|mjs|js|exe)\b') | ForEach-Object { $_.Value } | Where-Object { -not (Test-Path -LiteralPath $_) })[0]
    if ($gone) { New-DiagResult 'gwleft' 'WARN' 'Leftover task' "A second gateway task, '$($t.TaskName)', starts a program that's gone." "It points to $gone. It's probably from an OpenClaw that was set up differently before, and does nothing but fail.`r`n`r`nTo remove it, in a PowerShell window as administrator:  Unregister-ScheduledTask -TaskName '$($t.TaskName)' -TaskPath '$($t.TaskPath)'" }
}
if (Get-ManagedRelease) {
    New-DiagResult 'managed' 'INFO' 'Updates' "OpenClaw's own updater looks after this installation." "The gateway runs a release in $(Get-ManagedRelease). Another version from npm, which is what Upgrade and Rollback here install, wouldn't reach it, so they don't start. Update OpenClaw in a terminal window with:  openclaw update`r`n`r`nThe rest of this tool works as usual."
}
# Smart App Control, or rules for programs that a company sets, let in only files they know.
try {
    $kept = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3077; StartTime = (Get-Date).AddDays(-7) } -MaxEvents 200 -ErrorAction Stop | Where-Object { $_.Message -match '\\node\.exe\b' } |
        ForEach-Object { $at = $_.TimeCreated; [regex]::Matches($_.Message, '(?i)\\Device\\HarddiskVolume\d+(\\[^\r\n"<>|*?]+?\.(?:node|dll|exe))\b') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -match 'openclaw' } | ForEach-Object { [pscustomobject]@{ File = $_; At = $at } } } | Sort-Object File -Unique)
    if ($kept) { New-DiagResult 'blocked' 'WARN' 'Blocked files' "Windows has blocked $(if ($kept.Count -eq 1) { "a file of OpenClaw's: $(Split-Path $kept[0].File -Leaf)" } else { "$($kept.Count) files of OpenClaw's" })." "Smart App Control, or this PC's rules for programs, don't know $(if ($kept.Count -eq 1) { 'it' } else { 'them' }), so what needs $(if ($kept.Count -eq 1) { 'it' } else { 'them' }) in OpenClaw doesn't work. That can pass by itself within days, once Microsoft knows the file. Windows Security > App & browser control shows whether Smart App Control is on.`r`n`r`n$(@($kept | Select-Object -First 10 | ForEach-Object { "$($_.At.ToString('MMM d, h:mm tt'))  $($_.File)" }) -join "`r`n")" }
} catch {}
if ($gt) {
    $pr = Get-GatewaySpeedState $TaskName
    if ($pr.Low) {
        New-DiagResult 'gwspeed' 'WARN' 'Gateway speed' $pr.Short "Windows treats the gateway as a background program: Task Scheduler starts tasks at below-normal CPU, disk and memory priority unless told otherwise$(if ($pr.SlowCores) { ", and Windows can keep them on this processor's $($pr.SlowCores) slow cores, together with every Windows service" }). When $(if ($pr.SlowCores) { "those are busy, even if the fast ones are idle" } else { "something else keeps the PC busy" }), the gateway hardly gets a turn: it freezes, and replies take minutes.`r`n`r`nThe fix gives it full speed (normal priority, on any core) without a restart, and the watchdog keeps it that way. Uptime history > What Froze It shows what the freezes come from, and can switch it back.$(if ($sp = Get-SpeedTest) { "`r`n`r`nTested $(([datetime]$sp.at).ToString('MMM d, h:mm tt')): $(Format-SpeedTest $sp)" })" 'gateway-speed' 'Give it full speed'
    } elseif ($pr.Known) {
        New-DiagResult 'gwspeed' 'OK' 'Gateway speed' $pr.Short $pr.Text
    }
}
if ($up) {
    New-DiagResult 'gateway' 'OK' 'Gateway' 'Up, answering on 127.0.0.1:18789' 'The gateway accepts connections.'
} else {
    $listen = $(try { @(Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction Stop)[0] } catch {})
    $owner = $(if ($listen) { Get-Process -Id $listen.OwningProcess -ErrorAction SilentlyContinue })
    $alive = Test-GatewayProcessAlive
    if ($owner -and $owner.ProcessName -ne 'node') {
        New-DiagResult 'gateway' 'FAIL' 'Gateway' "Port 18789 is taken by $($owner.ProcessName) (PID $($owner.Id))." "The gateway needs port 18789. Close $($owner.ProcessName), or change OpenClaw's port (openclaw config set gateway.port <port>) -- but this tool and the watchdog expect 18789."
    } elseif ($alive) {
        New-DiagResult 'gateway' 'WARN' 'Gateway' 'The gateway process is running but not answering yet.' "It's either still starting up (with some plugins that can take 15 minutes or more) or stuck. The watchdog restarts a gateway that hasn't answered for 15 minutes. Start-up times are in Uptime history > Daily Digests."
    } else {
        $h = Get-GatewayLockHolder
        if ($h.State -eq 'blocker') {
            New-DiagResult 'gateway' 'FAIL' 'Gateway' "Down: an OpenClaw '$($h.Kind)' command (PID $($h.Pid)) holds the gateway lock, so the gateway can't start." ("While the gateway is down, some OpenClaw commands run OpenClaw locally and take its state lock. Started by: $(if ($h.Launcher) { $h.Launcher } else { 'unknown' }). The fix stops that command (and only it), then starts the gateway.") 'stop-blocker' "Stop the '$($h.Kind)' command and start the gateway" $h.Pid
        } elseif ($h.State -eq 'stale') {
            New-DiagResult 'gateway' 'FAIL' 'Gateway' 'Down, and its lock was left behind by a process that no longer exists.' "$(if ($h.NowIs) { "Windows has given that process's number ($($h.Pid)) to another program since: $($h.NowIs). OpenClaw takes that one for a running gateway, and doesn't start. " })Stopping the gateway with Task Scheduler (or a crash) skips OpenClaw's own shutdown, so its state lock can stay marked as held. The fix runs 'openclaw gateway stop --force' to release it properly, then starts the gateway task." 'release-lock' 'Release the lock and start the gateway'
        } elseif ($gt -and "$($gt.State)" -ne 'Disabled') {
            New-DiagResult 'gateway' 'FAIL' 'Gateway' 'Down, and nothing is starting it.' 'No gateway process is running and nothing holds its lock. The fix starts the gateway task.' 'start-gateway' 'Start the gateway'
        } else {
            New-DiagResult 'gateway' 'FAIL' 'Gateway' 'Down.' 'Fix the gateway task first (above).'
        }
    }
}

# --- Watchdog ---------------------------------------------------------------------------------
$wt = Get-ScheduledTask -TaskName 'OpenClaw Gateway Watchdog' -ErrorAction SilentlyContinue
$wdScript = Join-Path $oc 'gateway-watchdog.ps1'
if (-not $wt) {
    New-DiagResult 'watchdog' 'INFO' 'Watchdog' "The gateway watchdog isn't installed." "The watchdog checks the gateway every 5 minutes and restarts it when it's down or stuck, and says why it went down. Install it from here (it goes in $oc and runs as your user), or run this tool's installer again with 'Install the OpenClaw Gateway Watchdog' ticked." 'ui-install-watchdog' 'Install the watchdog' 
} elseif (-not (Test-Path $wdScript)) {
    New-DiagResult 'watchdog' 'FAIL' 'Watchdog' "The watchdog task exists but its script is missing ($wdScript)." "Run this tool's installer again with the watchdog option ticked to put the script back."
} elseif ("$($wt.State)" -eq 'Disabled') {
    New-DiagResult 'watchdog' 'WARN' 'Watchdog' "The watchdog is turned off, so a down gateway won't be restarted." "Jobs in this tool pause it and turn it back on afterwards; it stays off only if someone turned it off on purpose (or a job was killed half-way)." 'enable-watchdog' 'Turn the watchdog back on'
} else {
    $wi = Get-ScheduledTaskInfo -TaskName 'OpenClaw Gateway Watchdog' -ErrorAction SilentlyContinue
    # Its log only gets a line when something happens; these two files are written on every run.
    $seen = @(Get-Item -LiteralPath (Join-Path $oc 'watchdog-state.json'), (Join-Path $oc 'logs\stall-history.csv') -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)[-1]
    $age = $(if ($seen) { ((Get-Date) - $seen.LastWriteTime).TotalMinutes } else { -1 })
    $res = $(if ($wi) { [int64]$wi.LastTaskResult } else { 0 })
    # Windows skipped a start, because the run before it was still going.
    $skipped = ('{0:X}' -f $res) -like '*800710E0'; if ($skipped) { $res = 0 }
    if ($res -eq 0x41306) {
        New-DiagResult 'watchdog' 'WARN' 'Watchdog' 'Its last run hung and was stopped after 10 minutes.' "Last run: $($wi.LastRunTime). The next run clears up what's left of it. Once is nothing to worry about; if it keeps happening, look at the log in $oc\logs (View Live Log)."
    } elseif ($res -ne 0 -and $res -ne 0x41301 -and $res -ne 0x41303) {
        New-DiagResult 'watchdog' 'WARN' 'Watchdog' ("Its last run failed (result 0x{0:X})." -f $res) "Last run: $($wi.LastRunTime). Its log is in $oc\logs (View Live Log)."
    } elseif ($age -gt 20) {
        New-DiagResult 'watchdog' 'WARN' 'Watchdog' ("Enabled, but it hasn't run for {0:N0} minutes." -f $age) "It normally runs every 5 minutes. Normal right after the PC wakes from sleep; otherwise check Task Scheduler for 'OpenClaw Gateway Watchdog'."
    } else {
        New-DiagResult 'watchdog' 'OK' 'Watchdog' 'On, checking every 5 minutes' "Last run: $(if ($wi) { $wi.LastRunTime } else { '?' })$(if ($skipped) { ' (skipped: the one before was still going, because the PC is very busy)' })"
    }
}

# --- Leftover OpenClaw commands ---------------------------------------------------------------
# Long-running on purpose: interactive and follow-mode commands are left alone.
$stuck = @(Get-OpenClawCliProcesses | Where-Object { $_.Started -and $_.Started -lt (Get-Date).AddMinutes(-30) -and $_.Kind -notin @('tui', 'logs', 'chat', 'node', 'gateway') })
if ($stuck) {
    $list = ($stuck | ForEach-Object { "'$($_.Kind)' (PID $($_.Id), started $($_.Started.ToString('ddd HH:mm')))" }) -join ', '
    New-DiagResult 'stuck' 'WARN' 'Leftover commands' "$($stuck.Count) OpenClaw command(s) have been running 30+ minutes: $list" "OpenClaw commands sometimes never exit after printing their output, and some keep OpenClaw's database or lock open. The fix stops exactly these processes." 'stop-stuck' 'Stop these commands' (($stuck | ForEach-Object { $_.Id }) -join ',')
} else {
    New-DiagResult 'stuck' 'OK' 'Leftover commands' 'No OpenClaw commands stuck running' 'Checked for openclaw commands (other than tui, logs, chat and node) running 30+ minutes.'
}

# --- Disk and backups -------------------------------------------------------------------------
$drive = Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue
if ($drive) {
    $freeGB = $drive.Free / 1GB
    $diskLimit = 10
    try { $dl = (Get-Content -LiteralPath (Join-Path $oc 'upgrade-tool-watchdog.json') -Raw -ErrorAction Stop | ConvertFrom-Json).lowDiskGB; if ($null -ne $dl) { $diskLimit = [int]$dl } } catch {}
    $st = $(if ($freeGB -lt 1) { 'FAIL' } elseif ($freeGB -lt [math]::Max(5, $diskLimit)) { 'WARN' } else { 'OK' })
    New-DiagResult 'disk' $st 'Disk space' ("{0:N1} GB free on {1}" -f $freeGB, $env:SystemDrive) 'Upgrades download the new OpenClaw package and take a backup first; under a few GB they can fail half-way. Clear Cache empties npm''s download cache, and the Backups window can delete old backups.'
}
$bk = Join-Path $env:USERPROFILE 'OpenClawBackups'
$bkFiles = @(if (Test-Path -LiteralPath $bk -PathType Container) { Get-ChildItem -LiteralPath $bk -File -ErrorAction SilentlyContinue })
$bkGB = ($bkFiles | Measure-Object Length -Sum).Sum / 1GB
$old = Join-Path $oc 'backups'
# Test-Path first: on PowerShell 5.1, Get-ChildItem -Recurse on a missing folder searches its whole parent
# (here all of .openclaw, node_modules included) for items with that name -- minutes of CPU.
$oldFiles = @(if (Test-Path -LiteralPath $old -PathType Container) { Get-ChildItem -LiteralPath $old -File -Recurse -ErrorAction SilentlyContinue })
if ($oldFiles) {
    New-DiagResult 'backups' 'INFO' 'Backups' ("{0} old backup file(s) inside .openclaw\backups ({1:N1} GB)" -f $oldFiles.Count, (($oldFiles | Measure-Object Length -Sum).Sum / 1GB)) "Backups inside .openclaw get copied into every new backup, so each one grows. This tool saves to $bk instead. Look through the old folder and delete what you don't need." 'open-folder' 'Open the old backups folder' $old
} else {
    $bkNew = $bkFiles | Sort-Object LastWriteTime | Select-Object -Last 1
    $bkCfg = $null; $bkSt = $null
    try { $bkCfg = Get-Content -LiteralPath (Join-Path $oc 'upgrade-tool-backup.json') -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
    try { $bkSt = Get-Content -LiteralPath (Join-Path $oc 'upgrade-tool-backup-status.json') -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
    $bkAge = $(if ($bkNew) { ((Get-Date) - $bkNew.LastWriteTime).TotalDays } else { -1 })
    $bkTip = $(if (-not ($bkCfg -and $bkCfg.enabled)) { "Backups are only made when you upgrade. The Backups window can make one every week, prove it can be restored, and keep a second copy on another drive." } elseif (-not "$($bkCfg.copyTo)") { "Backups are made automatically, but only on this drive. A second copy elsewhere (in the Backups window) survives the drive failing." } else { "Made automatically, with a second copy in $($bkCfg.copyTo). They use {0:N1} GB here." -f $bkGB })
    if ($bkCfg -and $bkCfg.enabled -and $bkSt -and "$($bkSt.error)") { New-DiagResult 'backups' 'WARN' 'Backups' "The last backup failed: $($bkSt.error)" $bkTip 'ui-backups' 'Backups...' }
    elseif (-not $bkNew) { New-DiagResult 'backups' 'WARN' 'Backups' 'There is no backup of OpenClaw.' $bkTip 'ui-backups' 'Backups...' }
    elseif ($bkAge -gt 14) { New-DiagResult 'backups' 'WARN' 'Backups' ("The newest backup is {0:N0} days old." -f $bkAge) $bkTip 'ui-backups' 'Backups...' }
    elseif ($bkCfg -and $bkCfg.enabled -and $bkSt -and $bkSt.copyOk -eq $false) { New-DiagResult 'backups' 'WARN' 'Backups' "The second copy failed: $($bkSt.copyError)" $bkTip 'ui-backups' 'Backups...' }
    elseif (-not ($bkCfg -and $bkCfg.enabled -and "$($bkCfg.copyTo)")) { New-DiagResult 'backups' 'INFO' 'Backups' ("{0} backup(s), the newest from {1}" -f $bkFiles.Count, $bkNew.LastWriteTime.ToString('MMM d')) $bkTip 'ui-backups' 'Backups...' }
    else { New-DiagResult 'backups' 'OK' 'Backups' ("{0} backup(s), the newest from {1}" -f $bkFiles.Count, $bkNew.LastWriteTime.ToString('MMM d')) $bkTip }
}

# --- Tool settings ----------------------------------------------------------------------------
$tray = Get-ScheduledTask -TaskName 'OpenClaw Upgrade Tool (tray)' -ErrorAction SilentlyContinue
if (-not $tray -or "$($tray.State)" -eq 'Disabled') {
    New-DiagResult 'startup' 'INFO' 'Start with Windows' "This tool doesn't start with Windows." 'Overnight upgrades, update notices and the weekly report only happen while the tool is running (it can sit in the tray). Turn on Start with Windows in Settings.' 'ui-settings' 'Open Settings'
} else {
    New-DiagResult 'startup' 'OK' 'Start with Windows' 'On' 'The tool starts hidden in the tray at logon.'
}
$alerts = $null
try { $alerts = Get-Content (Join-Path $oc 'upgrade-tool-alerts.json') -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
if ($alerts -and $alerts.webhook) {
    New-DiagResult 'alerts' 'OK' 'Phone alerts' 'A Discord webhook is set up' 'Pick which alerts are sent in Settings.'
} else {
    New-DiagResult 'alerts' 'INFO' 'Phone alerts' 'No phone alerts set up' 'With a Discord webhook, the watchdog tells you when the gateway goes down, comes back, or starts slowly, even when you are away from the PC.' 'ui-settings' 'Open Settings'
}

# --- How the gateway has been running (from the watchdog's daily digest) ------------------------
$dig = $null
try { $dig = Get-Content (Join-Path $oc ("logs\daily\openclaw-{0}.json" -f (Get-Date -Format yyyy-MM-dd))) -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
if ($dig -and $dig.stalls -and $dig.firstAt) {
    $hours = [math]::Max(1.0, ([datetime]$dig.lastAt - [datetime]$dig.firstAt).TotalHours)
    $perH = [double]$dig.stalls.totalSec / $hours
    $top = @($dig.hotSpots)[0]
    $cause = $(if ($top) { " Top cause: " + (($top.frame -replace '^\[native\] in ', '') -replace '@.*$', '') + " ($($top.pct)%)." } else { '' })
    $st = $(if ($perH -ge 120) { 'WARN' } else { 'OK' })
    New-DiagResult 'stalls' $st 'Freezes today' ("Frozen about {0:N0} s per hour, longest {1:N1} s" -f $perH, [double]$dig.stalls.longestSec) ("OpenClaw's main thread stops answering for a moment when it's busy; a few seconds at a time is normal, minutes per hour makes it sluggish.$cause Details by hour in Uptime history > Daily Digests.") 'ui-freezes' 'See what froze it'
}
$sh = Join-Path $oc 'logs\startup-history.csv'
$lastStart = $(if (Test-Path $sh) { @(Import-Csv $sh)[-1] })
if ($lastStart -and $lastStart.seconds) {
    $sec = [double]$lastStart.seconds
    $pl = "$($lastStart.slowestPlugins)" -replace '\+', ', '
    if ($sec -ge 600) {
        New-DiagResult 'startup-time' 'WARN' 'Start-up time' ("The last start-up took {0}, held up by {1}" -f (Format-Took $sec), $pl) "Plugins load side by side at start-up, so one slow plugin holds up the whole gateway. If you don't use a plugin that's slow every time, turning it off speeds up every start-up:  openclaw plugins disable <name>   (then restart the gateway)."
    } else {
        New-DiagResult 'startup-time' 'OK' 'Start-up time' ("The last start-up took {0}" -f (Format-Took $sec)) "Slowest plugins: $pl"
    }
}

$said = $(if ($RunsLog) { Get-LastDoctorNotes $RunsLog }); $ask = @(if ($said) { $said.Notes | Where-Object { $_.Ask } })
if ($ask) {
    $new = @($ask | Where-Object { $_.New }).Count
    New-DiagResult 'notes' 'INFO' "Doctor's notes" "$($ask.Count) note$(if ($ask.Count -gt 1) { 's' }) worth a look from $($said.What)$(if ($new) { ", $new new" })" "On $($said.At.ToString('MMM d, h:mm tt')), 'openclaw doctor --fix' said:`r`n$(@($ask | ForEach-Object { "- $($_.Short)$(if ($_.New) { ' (new)' })" }) -join "`r`n")" 'ui-notes' "Doctor's Notes"
}

if ($pkgVer) {
    $sec = Update-SecurityInfo $pkgVer '' "$nodeVer" 20 10; $holes = @(Get-OpenHoles $sec $pkgVer); $nf = $(if ($sec -and $sec.node) { "$($sec.node.fixedIn)" })
    $more = 'Security Check shows them one by one and what closes them, who else can read OpenClaw''s data, and what OpenClaw''s own security check says.'
    if ($holes) { New-DiagResult 'security' $(if (@($holes | Where-Object { "$($_.severity)" -in 'critical', 'high' })) { 'FAIL' } else { 'WARN' }) 'Security' "$(Join-Names @($holes | ForEach-Object { $_.in } | Select-Object -Unique)): $(Format-Holes $holes)" $more 'ui-security' 'Security Check...' }
    elseif ($nf) { New-DiagResult 'security' 'WARN' 'Security' "Node.js $nf closes security holes that yours ($nodeVer) has" $more 'ui-security' 'Security Check...' }
    elseif ($sec -and @($sec.asked) -contains "openclaw@$pkgVer") { New-DiagResult 'security' 'OK' 'Security' 'No known security holes in OpenClaw, its plugins and Node.js' $more.Replace('them one by one and what closes them, who', 'more: who') 'ui-security' 'Security Check...' }
}

$jam = Get-PcJam
if ($jam) { New-DiagResult 'jam' 'WARN' 'PC load' "This PC is overloaded right now: $($jam.Waiting) threads are waiting for a processor." "$(if ($jam.Top) { "Busiest: $(Join-Names $jam.Top). " })Programs in the background share a few slow cores, so this happens even when most of the processor looks free.`r`n`r`nUntil it's over, OpenClaw answers slowly, an upgrade can take several times as long, and even these checks take minutes. Nothing to repair: wait for the other work to finish, or do it at another time." }

# --- The `openclaw` calls (slowest, so last) ---------------------------------------------
if ($shim) {
    $chan = Start-ChannelStatus; $cron = Start-ChannelStatus -Ask 'cron list --all'; $own = @(); $odd = @(); $ocVersion = ''
    $psi = New-Object System.Diagnostics.ProcessStartInfo 'cmd.exe', '/d /c openclaw plugins list --json 2>nul'
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $list = $null; try { $list = [System.Diagnostics.Process]::Start($psi); $listOut = $list.StandardOutput.ReadToEndAsync() } catch {}
    $v = Invoke-OpenClawCommand '--version' 40
    if ($v.Success -and $v.Output -match 'OpenClaw\s+(\S+)') {
        $ocVersion = $Matches[1]
        New-DiagResult 'runs' 'OK' 'OpenClaw runs' "OpenClaw $ocVersion starts and answers" 'openclaw --version worked.'
        $off = @(); try { $off = @(([IO.File]::ReadAllText("$env:USERPROFILE\.openclaw\openclaw.json") | ConvertFrom-Json).plugins.entries.PSObject.Properties | Where-Object { $_.Value.enabled -eq $false } | ForEach-Object { $_.Name }) } catch {}
        $own = @(Get-OwnPlugins | Where-Object { $_.Id -notin $off }); $odd = @($own | Where-Object { Get-Misfit $_ $ocVersion })
        if ($odd) { New-DiagResult 'plugins' 'WARN' 'Plugins' "OpenClaw leaves out $(Join-Names $odd.Name): too new for it" ((@($odd | ForEach-Object { "$($_.Name) $($_.Version) $(Get-Misfit $_ $ocVersion). Installed: OpenClaw $ocVersion." }) -join "`r`n") + "`r`n`r`nThis happens when OpenClaw goes back to an older version and its plugins don't. 'Update Plugins' gets the releases that go with OpenClaw $ocVersion. The gateway is offline meanwhile, usually for a few minutes.") 'ui-plugins' 'Update Plugins' }
    } else {
        New-DiagResult 'runs' 'FAIL' 'OpenClaw runs' "openclaw --version failed (exit $($v.ExitCode))." (($v.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 12) -join "`r`n")
    }
    $bad = @(); $said = $false
    if ($list) {
        try { $said = $listOut.Wait(60000) -and "$($listOut.Result)".Contains('"plugins"') } catch {}
        if ($said) { $bad = @(Get-PluginTrouble $listOut.Result) } elseif (-not $list.HasExited) { try { & taskkill.exe /T /F /PID $list.Id 2>$null | Out-Null } catch {} }
    }
    if ($odd) { }   # said above, and it's the reason
    elseif ($bad) { New-DiagResult 'plugins' 'WARN' 'Plugins' "OpenClaw can't load $(Join-Names $bad.Name)." ((@($bad | ForEach-Object { "$($_.Name): $($_.Why)" }) -join "`r`n") + "`r`n`r`nSo what it does is missing, also if the gateway runs fine otherwise. 'openclaw doctor --fix' repairs most of these. The gateway is offline meanwhile, usually for several minutes.") 'ui-doctor' 'Run doctor --fix' }
    elseif ($said) { New-DiagResult 'plugins' 'OK' 'Plugins' "All plugins that are on can be loaded" $(if ($own) { "Not part of OpenClaw itself: $(Join-Names @($own | ForEach-Object { "$($_.Name) $($_.Version)" })). They fit OpenClaw $ocVersion." } else { "OpenClaw's own list has no errors." }) }
    $chan = Complete-ChannelStatus $chan 40
    if ($chan -and @($chan.Accounts).Count) {
        $off = @($chan.Accounts | Where-Object { -not $_.Ok }); $on = @($chan.Accounts | Where-Object { $_.Ok })
        if ($off) { New-DiagResult 'channels' 'WARN' 'Channels' "$(Join-Names $off.Name) $(if ($off.Count -gt 1) { "aren't" } else { "isn't" }) connected." ((@($off | ForEach-Object { "$($_.Name): $($_.Why)" }) -join "`r`n") + "`r`n`r`nThe gateway runs, but messages there get no answer. For a full check with the service itself:  openclaw channels status --probe`r`nOften helps: Restart Gateway, or Update Plugins if the channel's plugin is older than OpenClaw. A token that was changed or withdrawn has to be set again:  openclaw configure") }
        else { New-DiagResult 'channels' 'OK' 'Channels' "$(Join-Names $on.Name) connected" "As the gateway records it. For a check with the service itself:  openclaw channels status --probe" }
    }
    $cron = ConvertFrom-JobList (Read-StatusText $cron 40)
    if ($cron -and $cron.Jobs) {
        $bad = @($cron.Jobs | Where-Object { $_.Trouble }); $n = $cron.Jobs.Count
        if ($bad) {
            New-DiagResult 'jobs' 'WARN' 'Scheduled jobs' "$(Join-Names @($bad | ForEach-Object { "'$($_.Name)'" })) $(if ($bad.Count -eq 1) { "$($bad[0].Trouble)." } else { 'are in trouble.' })" ((@($bad | ForEach-Object { "'$($_.Name)' $($_.Trouble).`r`n   its last runs:  openclaw automations runs $($_.Id)`r`n   try it now:  openclaw automations run $($_.Id) --wait" }) -join "`r`n`r`n") + "`r`n`r`nThese are the jobs OpenClaw runs by itself. The Portal shows them under Automations. A job that has to be allowed again: ask its agent, in the chat it was made in, to save the job's tools once more.")
        } else { New-DiagResult 'jobs' 'OK' 'Scheduled jobs' "$n scheduled job$(if ($n -ne 1) { 's' }), none failing" "$(Join-Names @($cron.Jobs | ForEach-Object { "'$($_.Name)'" })). As OpenClaw records $(if ($n -ne 1) { 'their' } else { 'its' }) last runs." }
    }
    $cv = Invoke-OpenClawCommand 'config validate' 60
    if ($cv.Success) {
        New-DiagResult 'config' 'OK' 'Config' 'openclaw.json is valid' 'openclaw config validate found no problems.'
    } elseif ($cv.Output -match 'GatewayLockNamespaceError|cannot verify Gateway ownership|^TIMED OUT') {
        New-DiagResult 'config' 'WARN' 'Config' "OpenClaw couldn't check openclaw.json this time." "That doesn't mean that something is wrong with it. $(if ($cv.Output -match '^TIMED OUT') { "The check took too long, as it can on a busy PC." } else { "OpenClaw first wants to know which gateway the file belongs to, and couldn't find out (its issue #232206)." }) Try again later:  openclaw config validate"
    } else {
        New-DiagResult 'config' 'FAIL' 'Config' 'openclaw config validate found problems.' ((($cv.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 15) -join "`r`n") + "`r`n`r`nRun Doctor on the main window can repair many of these.")
    }
    $cl = Invoke-OpenClawCommand 'config get logging.consoleLevel' 40
    $level = "$(($cl.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))".Trim().Trim('"')
    if ($cl.Success -and $level -in @('error', 'fatal', 'silent')) {
        New-DiagResult 'console' 'OK' 'Console logging' "Console log level: $level" 'The gateway only writes errors to its (hidden) console window.'
    } else {
        New-DiagResult 'console' 'INFO' 'Console logging' ("The gateway writes its full log to a console window nobody sees" + $(if ($cl.Success -and $level) { " (level: $level)" })) "On Windows, writing to the gateway's hidden console can block its main thread (it shows up as writeConsoleLine in freeze profiles). The log file keeps everything either way. The fix sets logging.consoleLevel to 'error'; it takes effect at the next gateway restart." 'console-level' 'Set the console log level to error'
    }
}
'@

# --- Security Check --------------------------------------------------------------------------------
$folderAccessSrc = @'
# Who can get into a folder, besides the user, Windows itself and administrators: one entry per account or group.
# Wide: that's everybody on this PC, or nearly.
function Get-OtherReaders([string]$Path) {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; $all = [ordered]@{}; $no = @{}
    $rules = @((Get-Acl -LiteralPath $Path -ErrorAction Stop).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    foreach ($r in $rules) {
        $sid = $r.IdentityReference.Value; if ($sid -in $me, 'S-1-5-18', 'S-1-5-32-544', 'S-1-3-0', 'S-1-3-4' -or $sid -like 'S-1-5-80-*') { continue }
        $x = [int64][int]$r.FileSystemRights -band 0xFFFFFFFFL; $read = ($x -band 0x90000001L) -ne 0; $write = ($x -band 0x500D0046L) -ne 0
        if ("$($r.AccessControlType)" -eq 'Deny') { if ($read) { $no[$sid] = $true }; continue }; if (-not $read -and -not $write) { continue }
        if ($all.Contains($sid)) { $o = $all[$sid]; $o.Read = $o.Read -or $read; $o.Write = $o.Write -or $write; $o.Inherited = $o.Inherited -or $r.IsInherited; continue }
        # Without a name, it's an account that was removed: nobody can use it any more.
        $name = ''; try { $name = $r.IdentityReference.Translate([Security.Principal.NTAccount]).Value } catch { continue }
        $all[$sid] = [pscustomobject]@{ Sid = $sid; Name = ($name -replace '^.*\\', ''); Read = $read; Write = $write; Inherited = [bool]$r.IsInherited
                                        Wide = $sid -in 'S-1-1-0', 'S-1-2-0', 'S-1-5-2', 'S-1-5-4', 'S-1-5-7', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-32-546' -or $sid -match '^S-1-5-21-.*-51[34]$' }
    }
    foreach ($sid in @($all.Keys)) { if (-not $no[$sid]) { $all[$sid] } }
}

'@
# OpenClaw's own check ('openclaw security audit', which only reads) says a lot in the words of those who built it. What
# most people get to see, in plain words. As: what it's worth here, if that's less than it says.
$auditWordsSrc = @'
$auditWords = @(
    @{ Is = '^gateway\.(bind_no_auth|loopback_no_auth|http\.no_auth)'; Title = 'Gateway sign-in'; Short = 'The gateway lets in whoever reaches it, without asking for a token.'; Means = "Whoever gets in can have agents run commands on this PC. 'openclaw doctor' can set up a token." }
    @{ Is = '^gateway\.(token|password)_'; Title = 'Gateway sign-in'; Short = "The gateway's token or password is too easy to guess."; Means = 'Set a long one, made up by a program. This also signs out what uses the old one.' }
    @{ Is = '^gateway\.tailscale_funnel'; Title = 'Reachable'; Short = 'The whole internet can reach the gateway (Tailscale Funnel).'; Means = "Its token is all that's in between. Unless you need that, let only your own devices in:  openclaw config set gateway.tailscale.mode serve" }
    @{ Is = '^gateway\.tailscale_serve'; Title = 'Reachable'; Short = 'Your devices in Tailscale can reach the gateway.'; Means = "That's what Tailscale Serve is for, and nothing is wrong with it. Anyone you let into your Tailscale network gets that far too, and still needs the gateway's token." }
    @{ Is = '^gateway\.trusted_proxies_missing'; As = 'INFO'; Title = 'Web proxy'; Short = 'Only matters if you put a web proxy of your own in front of the gateway.'; Means = "If you do (nginx or Caddy, say), OpenClaw has to know its address: gateway.trustedProxies. Without one there's nothing to do." }
    @{ Is = '^gateway\.control_ui\.'; Title = 'Portal'; Short = "Other web pages could use the gateway's Portal in your name."; Means = 'The setting gateway.controlUi.allowedOrigins says from which addresses the Portal may be used.' }
    @{ Is = '^security\.trust_model\.multi_user'; Title = 'Who gives orders'; Short = 'It looks as if more than one person can give OpenClaw orders.'; Means = "OpenClaw is made for one person. It also listens in group channels here, and whoever may write there can have it do what you could do on this PC: run programs, read files. That's fine if it's only you, or people you'd trust that far. If not, take them out of the channel's list, or have agents work in a sandbox." }
    @{ Is = '^security\.trust_model\.'; Title = 'Who gives orders'; Short = ''; Means = 'About who shares a conversation with whom. It matters once others than you write to OpenClaw.' }
    @{ Is = '^security\.exposure\.'; Title = 'Open to others'; Short = 'People in open chats or groups can reach powerful tools.'; Means = 'Somebody you don''t know could have your agents run commands or change files. Let in only people you name (the channel''s allowFrom list), or take the tools away for groups.' }
    @{ Is = '^channels\..*\.dm\.open'; Title = 'Open to others'; Short = 'Anybody can write to OpenClaw directly, and it answers.'; Means = 'The setting dmPolicy of that channel is "open". With "pairing", which is the usual one, somebody new has to be let in by you first.' }
    @{ Is = '^channels\..*\.group\.open'; Title = 'Open to others'; Short = 'Everybody in its groups can give OpenClaw orders.'; Means = 'The setting groupPolicy of that channel is "open". With "allowlist", only the groups and people you name get through.' }
    @{ Is = '^tools\.exec\.security_full'; Title = 'Running commands'; Short = 'Agents can run any command on this PC without asking you.'; Means = "Handy, but it also goes for what somebody hides in a web page or a message that an agent reads. The setting tools.exec.security can make it ask." }
    @{ Is = '^tools\.elevated\..*wildcard'; Title = 'Running commands'; Short = 'Every sender may use commands with raised rights.'; Means = 'Name the people instead of "*" in tools.elevated.allowFrom.' }
    @{ Is = '^models\.small_params'; Title = 'Small model'; Short = 'A small model has powerful tools here.'; Means = "Small models are easier to talk into things by text that they read, on a web page, say. Give them fewer tools, or have them work in a sandbox." }
    @{ Is = '^(plugins|hooks)\.installs_unpinned'; As = 'INFO'; Title = 'Plugin versions'; Short = 'Plugins get newer versions by themselves, along with OpenClaw.'; Means = "That's how it's meant to be, and this tool updates them that way. OpenClaw mentions it because a fixed version would be safer if somebody slipped bad code into a new one." }
    @{ Is = '^plugins\..*allow'; Title = 'Plugins'; Short = ''; Means = 'The setting plugins.allow is the list of plugins that OpenClaw may load.' }
    @{ Is = '^runtime\.node_security_patch'; Title = 'Node.js'; Short = 'The Node.js here lacks a security update.'; Means = 'Click the Node version in the main window to update it.' }
    @{ Is = '^fs\.synced_dir'; Title = 'Synced folder'; Short = "OpenClaw's data is in a folder that's synced to a cloud."; Means = 'Its tokens and chats go there too, and syncing can damage its databases while it runs.' }
    @{ Is = '^config\.insecure_or_dangerous'; Title = 'Settings'; Short = 'A setting that switches off a protection is on.'; Means = 'Such settings are meant for a short test.' }
    @{ Is = '^config\.secrets\.'; Title = 'Settings'; Short = 'A password or token is written in the settings file itself.'; Means = "Who can read the file has it. OpenClaw can also take it from Windows' environment, or from its secrets store." }
)
# One row for each kind of finding. Folder rights are looked at by this tool itself: $FoldersOpen, and OpenClaw's lines
# about the same thing are left out.
function ConvertFrom-SecurityAudit([string]$Text, [string[]]$Hidden, [bool]$FoldersOpen, [bool]$NodeOld) {
    try { $j = $Text.Substring($Text.IndexOf('{')) | ConvertFrom-Json } catch { return $null }
    if (-not $j.PSObject.Properties['findings']) { return $null }
    $rows = foreach ($g in @($j.findings | Where-Object { $_ -and "$($_.checkId)" -notlike 'summary.*' } | Group-Object checkId)) {
        if (($FoldersOpen -and $g.Name -match '^fs\..*perms_') -or ($NodeOld -and $g.Name -like 'runtime.node*')) { continue }
        $f = $g.Group[0]; $w = @($auditWords | Where-Object { $g.Name -match $_.Is })[0]
        $own = @($g.Group | ForEach-Object { "$($_.detail)".Trim() } | Where-Object { $_ } | Select-Object -Unique) -join "`n"
        $st = $(if ("$($f.severity)" -eq 'critical') { 'FAIL' } elseif ("$($f.severity)" -eq 'info') { 'INFO' } elseif ($w -and $w.As) { $w.As } else { 'WARN' })
        # Which numbers it names changes from run to run; that doesn't make it something else.
        $key = "$($g.Name)|$own".ToLower() -replace '\d+', '#' -replace '\s+', ' '
        $short = $(if ($w -and $w.Short) { $w.Short } else { "$($f.title)" }); if ($g.Name -match '^channels\.([^.]+)\.') { $short = "$($Matches[1].Substring(0, 1).ToUpper())$($Matches[1].Substring(1)): $short" }
        $say = "$(if ($w) { "$($w.Means)`n`n" })OpenClaw's own words: $($f.title)`n$own$(if ("$($f.remediation)") { "`n`nWhat it suggests: $($f.remediation)" })`n`n($($g.Name))"
        New-DiagResult 'audit' $(if ((Get-NoteId $key) -in $Hidden) { 'HID' } else { $st }) $(if ($w) { $w.Title } else { "OpenClaw's check" }) $short ($say -replace "`r?`n", "`r`n") '' '' '' $key
    }
    [pscustomobject]@{ Rows = @($rows) }
}

'@
$securityCheckSrc = "param(`$TaskName, `$RunsLog, `$BackupDir, `$Latest)`r`n" + $doctorNotesSrc + "`r`n" + $openClawProcSrc + $channelSrc + $securitySrc + "`r`n" + $diagResultSrc + $folderAccessSrc + $auditWordsSrc + @'
$ver = ''; try { $ver = "$((Get-Content -LiteralPath "$env:APPDATA\npm\node_modules\openclaw\package.json" -Raw -ErrorAction Stop | ConvertFrom-Json).version)" } catch {}
$oc = "$env:USERPROFILE\.openclaw"; $nodeExe = Get-GatewayNodePath; if (-not $nodeExe -or -not (Test-Path -LiteralPath $nodeExe)) { $nodeExe = $(try { (Get-Command node.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source } catch { '' }) }
$node = ''; if ($nodeExe) { try { $node = "$(& $nodeExe -v 2>$null)".Trim().TrimStart('v') } catch {} }
# The slowest part, so it starts first.
$audit = $null
if ($ver) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo 'cmd.exe', '/d /c openclaw security audit --json 2>nul'
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    try { $p = [System.Diagnostics.Process]::Start($psi); $audit = [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); End = (New-Object System.Diagnostics.ProcessStartInfo 'taskkill.exe', "/T /F /PID $($p.Id)") }; $audit.End.UseShellExecute = $false; $audit.End.CreateNoWindow = $true } catch {}
}
# It ends together with this check, also when the window is closed in the middle. By then PowerShell runs no commands any more, only .NET.
$done = $false; try {

# --- Known holes
$list = { param($Holes)
    @($Holes | Select-Object -First 25 | ForEach-Object { "- $($_.title) ($($_.severity)$(if ($_.day) { ", $($_.day)" }))$(if ($_.fixed) { " Fixed in $($_.fixed)." } else { ' No fixed release is named.' })`r`n   https://github.com/$(if ($_.from -ne 'npm') { 'openclaw/openclaw/security/' })advisories/$($_.id)" }) -join "`r`n"
    if (@($Holes).Count -gt 25) { "... and $(@($Holes).Count - 25) more." }
}
$bad = { param($Holes) $(if (@($Holes | Where-Object { "$($_.severity)" -in 'critical', 'high' })) { 'FAIL' } else { 'WARN' }) }
$sec = $null
if ($ver) {
    $sec = Update-SecurityInfo $ver $Latest $node 1 15
    if ($sec -and @($sec.asked) -contains "openclaw@$ver") {
        $src = "Looked up $(([datetime]$sec.at).ToString('MMM d, h:mm tt')) in $(Join-Names @($(if (@($sec.from) -contains 'github') { "OpenClaw's own list at GitHub" }), $(if (@($sec.from) -contains 'npm') { "npm's" }))). It's what is publicly known; they're told version numbers, nothing else."
        $own = @(Get-Holes $sec $ver)
        if ($own) {
            $left = @($(if ($Latest) { Get-Holes $sec $Latest }) | ForEach-Object { "$($_.id)" }); $still = @($own | Where-Object { "$($_.id)" -in $left }).Count
            $newer = Test-NewerVersion $Latest $ver; $up = $newer -and $still -lt $own.Count
            $other = @($own | Where-Object { @("$($_.fixed)" -split ', ' | Where-Object { Test-NewerVersion $_ $ver }).Count }).Count -and (Get-ReleaseLine) -ne 'latest'
            $say = $(if (-not $Latest) { '' } elseif (-not $newer) { $(if ($other) { "The releases you go with (Settings) don't have the fix yet; newer ones do." } else { "No release closes $(if ($own.Count -eq 1) { 'it' } else { 'them' }) yet. The watchdog says when one is out." }) } elseif (-not $still) { "OpenClaw $Latest closes $(if ($own.Count -eq 1) { 'it' } else { 'all of them' })." } elseif ($up) { "OpenClaw $Latest closes $($own.Count - $still) of them." } else { "OpenClaw $Latest doesn't close them yet." })
            New-DiagResult 'holes' (& $bad $own) 'OpenClaw' "OpenClaw $ver has $(Format-Holes $own). $say".Trim() "$(@(& $list $own) -join "`r`n")`r`n`r`n$src" $(if ($up) { 'ui-upgrade' }) "Upgrade to $Latest..."
        } else { New-DiagResult 'holes' 'OK' 'OpenClaw' "No known security holes in OpenClaw $ver" $src }
        $pl = @(Get-PluginPackages)
        foreach ($p in $pl) { $h = @(Get-Holes $sec $p.Version $p.Package); if ($h) { New-DiagResult 'plugin-holes' (& $bad $h) 'Plugins' "$($p.Package) $($p.Version) has $(Format-Holes $h)" "$(@(& $list $h) -join "`r`n")`r`n`r`n'Update Plugins' gets the release that goes with your OpenClaw. The gateway is offline meanwhile, usually for a few minutes." 'ui-plugins' 'Update Plugins'; $pl = @($pl | Where-Object { $_.Package -ne $p.Package }) } }
        if ($pl) { New-DiagResult 'plugin-holes' 'OK' 'Plugins' "No known security holes in $(Join-Names @($pl | ForEach-Object { "$($_.Package -replace '^@openclaw/', '') $($_.Version)" }))" "These plugins came from npm. The others are a part of OpenClaw itself." }
    } else { New-DiagResult 'holes' 'INFO' 'OpenClaw' "Couldn't look up known security holes." 'Neither GitHub nor npm answered. Is this PC online?' }
}
if (-not $ver) { New-DiagResult 'holes' 'INFO' 'OpenClaw' "OpenClaw isn't installed on this PC, so there's little to check." 'Install it with the button in the main window.' }
$old = $sec -and $sec.node -and "$($sec.node.version)" -eq $node -and $sec.node.fixedIn
if ($old) { New-DiagResult 'node' 'WARN' 'Node.js' "Node.js $($sec.node.fixedIn) closes security holes that $node still has." "The gateway runs on Node $node ($nodeExe). The release of $($sec.node.day) is marked as a security release by Node.js. nodejs.org/en/blog/vulnerability says what it closes." 'ui-node' 'Update Node.js...' }
elseif ($sec -and $sec.node -and "$($sec.node.version)" -eq $node) { New-DiagResult 'node' 'OK' 'Node.js' "No newer security release for Node.js $node" "The gateway runs on it ($nodeExe). Asked nodejs.org." }

# --- Who reaches the gateway
$at = @(try { [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -eq 18789 } | ForEach-Object { "$($_.Address)" } } catch {})
$far = @($at | Where-Object { $_ -notmatch '^(127\.|::1$)' })
if ($far) { New-DiagResult 'reach' 'WARN' 'Reachable' "Other devices in your network can reach the gateway ($($far -join ', '))." "It asks them for its token, but nothing else is in between$(if ($far -match '^100\.') { '. An address with 100. is usually that of your own Tailscale network' }). If only this PC is meant to use it:  openclaw config set gateway.bind loopback   and then Restart Gateway." }
elseif ($at) { New-DiagResult 'reach' 'OK' 'Reachable' 'Only programs on this PC reach the gateway directly' "It listens on $($at -join ', ')." }

# --- Who can read OpenClaw's data
$open = $false
$copy = ''; try { $copy = "$((Get-Content -LiteralPath "$oc\upgrade-tool-backup.json" -Raw -ErrorAction Stop | ConvertFrom-Json).copyTo)".Trim() } catch {}
$places = @([pscustomobject]@{ Id = 'data'; Title = "OpenClaw's data"; What = "OpenClaw's tokens, sign-ins and chats"; At = @(@($oc) + @(Get-ChildItem -LiteralPath $env:USERPROFILE -Directory -Force -Filter '.openclaw*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }) | Select-Object -Unique) }
            [pscustomobject]@{ Id = 'backups'; Title = 'Backups'; What = "backups, with OpenClaw's tokens, sign-ins and chats in them"; At = @($BackupDir) }
            [pscustomobject]@{ Id = 'copy'; Title = 'Second copy'; What = "backups, with OpenClaw's tokens, sign-ins and chats in them"; At = @($copy) })
foreach ($pl in $places) {
    $found = @(); $here = @($pl.At | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) }); if (-not $here) { continue }
    if ($pl.Id -eq 'copy') {
        $fmt = ''; if ($copy -notlike '\\*') { try { $dr = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($copy)); $fmt = $(if ("$($dr.DriveType)" -eq 'Network') { '' } else { $dr.DriveFormat }) } catch {} }
        if ($fmt -notin 'NTFS', 'ReFS') { New-DiagResult 'folder' 'INFO' $pl.Title $(if ($fmt) { "Whoever has the drive with the second copy can read it ($fmt keeps nobody out)." } else { "Who can read the second copy is decided where that network folder is." }) "$copy holds $($pl.What). Keep it where only you get at it."; continue }
    }
    $failed = ''; foreach ($f in $here) { try { foreach ($o in @(Get-OtherReaders $f)) { $found += [pscustomobject]@{ Path = $f; Who = $o } } } catch { $failed = "$f`: $($_.Exception.Message)" } }
    if (-not $found) {
        if ($failed) { New-DiagResult 'folder' 'INFO' $pl.Title "Couldn't see who can read it." $failed }
        else { New-DiagResult 'folder' 'OK' $pl.Title 'Only you, Windows itself and administrators can read it' "$($here -join "`r`n")`r`n`r`nIt holds $($pl.What)." }
        continue
    }
    if ($pl.Id -eq 'data') { $open = $true }
    $names = @($found | ForEach-Object { $_.Who.Name } | Select-Object -Unique); $wide = @($found | Where-Object { $_.Who.Wide }); $write = @($found | Where-Object { $_.Who.Write })
    $lines = foreach ($f in @($found.Path | Select-Object -Unique)) { $f; foreach ($o in @($found | Where-Object { $_.Path -eq $f })) {
        $in = ''; if (-not $o.Who.Wide) { try { $in = Join-Names @(Get-LocalGroupMember -SID $o.Who.Sid -ErrorAction Stop | ForEach-Object { "$($_.Name)" -replace '^.*\\', '' }) } catch {} }
        "   $($o.Who.Name): can $(if ($o.Who.Read -and $o.Who.Write) { 'read and change it' } elseif ($o.Who.Write) { 'change it' } else { 'read it' })$(if ($o.Who.Wide) { ' (that is, every account on this PC)' } elseif ($in) { " (in this group: $in)" })" } }
    $why = $(if ($names -like 'CodexSandbox*') { "`r`n`r`nCodexSandboxUsers is the sandbox of OpenAI's Codex app. Programs that Codex runs in it are allowed to read your user folder, and so this one. Codex can set that up again by itself; look here once in a while if you use it." })
    # The whole of a drive is never touched.
    $can = @($found | Where-Object { $_.Path.TrimEnd('\') -ne [IO.Path]::GetPathRoot($_.Path).TrimEnd('\') }); $arg = ''
    if ($can) { $arg = ConvertTo-Json -Compress -Depth 4 -InputObject @(foreach ($f in @($can.Path | Select-Object -Unique)) { @{ p = $f; s = @($can | Where-Object { $_.Path -eq $f } | ForEach-Object { $_.Who.Sid }) } }) }
    New-DiagResult 'folder' $(if ($wide) { 'FAIL' } else { 'WARN' }) $pl.Title "$(if ($wide) { 'Every account on this PC' } else { Join-Names $names }) can $(if (-not $write) { 'read' } elseif (@($found | Where-Object { $_.Who.Read })) { 'read and change' } else { 'change' }) it." ("It holds $($pl.What). Besides you, Windows itself and administrators:`r`n$($lines -join "`r`n")$why`r`n`r`n" + $(if ($can) { "The button takes away only this access. Yours, Windows' own and the administrators' stay as they are, and the result says how to give it back." } else { "It's the top of a drive, whose rights this tool leaves alone. Choose a folder on it instead, in the Backups window." })) $(if ($can) { 'folder-access' }) 'Take This Access Away' $arg
}

# --- OpenClaw's own check
if ($audit) {
    try { $audit.P.PriorityClass = 'BelowNormal' } catch {}
    for ($i = 0; $i -lt 600 -and -not $done; $i++) { try { $done = $audit.Out.Wait(250) } catch { break } }
    $r = ConvertFrom-SecurityAudit $(if ($done) { $audit.Out.Result }) @(Get-HiddenNotes $RunsLog 'security-hidden.json') $open ([bool]$old)
    if (-not $r) { New-DiagResult 'audit' 'INFO' "OpenClaw's check" "OpenClaw's own security check gave no answer." "That can happen on a very busy PC. In a terminal window:  openclaw security audit" }
    else { $r.Rows; if (-not @($r.Rows | Where-Object { $_.Status -notin 'HID', 'INFO' })) { New-DiagResult 'audit' 'OK' "OpenClaw's check" "OpenClaw's own security check has $(if ($r.Rows) { 'no other warnings' } else { 'nothing to say' })" "In a terminal window:  openclaw security audit" } }
}

} finally { if ($audit -and -not $done) { try { [void][System.Diagnostics.Process]::Start($audit.End) } catch {} } }
'@

# Fixes run in a Runspace too (each can take a few seconds) and write one line per step.
$diagFixSrc = "param(`$Fix, `$Arg, `$TaskName)`r`n" + $openClawProcSrc + $invokeOpenClawCommandSrc + "`r`n" + $folderAccessSrc + @'

switch ($Fix) {
    'enable-gwtask' {
        Enable-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null; "Enabled the '$TaskName' task."
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop; "Started it. The gateway can take a few minutes to answer."
    }
    'start-gateway' { Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop; "Started the '$TaskName' task. The gateway can take a few minutes to answer." }
    'enable-watchdog' { Enable-ScheduledTask -TaskName 'OpenClaw Gateway Watchdog' -ErrorAction Stop | Out-Null; 'Turned the watchdog back on.' }
    'stop-blocker' {
        Stop-GatewayLockHolder ([int]$Arg)
        if (-not (Test-GatewayProcessAlive)) { Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue; "Started the '$TaskName' task." }
    }
    'release-lock' {
        $r = Invoke-OpenClawCommand 'gateway stop --force' 90
        "openclaw gateway stop --force: exit $($r.ExitCode)"
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop; "Started the '$TaskName' task. The gateway can take a few minutes to answer."
    }
    'stop-stuck' {
        $want = @("$Arg" -split ',' | Where-Object { $_ } | ForEach-Object { [int]$_ })
        # Only processes that are still the same stuck OpenClaw commands -- a PID reused since is skipped.
        foreach ($p in @(Get-OpenClawCliProcesses | Where-Object { $want -contains $_.Id })) {
            try { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null; "Stopped '$($p.Kind)' (PID $($p.Id))." } catch { "Could not stop PID $($p.Id): $($_.Exception.Message)" }
        }
    }
    'console-level' {
        $r = Invoke-OpenClawCommand 'config set logging.consoleLevel error' 60
        if ($r.Success) { "Set logging.consoleLevel to error. It takes effect at the next gateway restart (Restart Gateway on the main window)." }
        else { "FAILED (exit $($r.ExitCode)): " + (($r.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 5) -join ' / ') }
    }
    'folder-access' {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; $jobs = ConvertFrom-Json $Arg
        function Edit-Access([string]$Path, [string[]]$With) { $said = & icacls.exe $Path @With 2>&1; if ($LASTEXITCODE) { throw "icacls: $(@($said | ForEach-Object { "$_" } | Where-Object { $_.Trim() })[0])" } }
        foreach ($x in @($jobs | ForEach-Object { $_ })) {
            $p = "$($x.p)"; if (-not (Test-Path -LiteralPath $p -PathType Container) -or $p.TrimEnd('\') -eq [IO.Path]::GetPathRoot($p).TrimEnd('\')) { continue }
            try {
                $was = @(Get-OtherReaders $p | Where-Object { $_.Sid -in @($x.s) }); if (-not $was) { "$p`: nobody else has access any more."; continue }
                # The user can have got in only as part of one of these groups, on another drive for example: a right of their own first.
                $mine = @((Get-Acl -LiteralPath $p).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq $me -and "$($_.AccessControlType)" -eq 'Allow' -and "$($_.FileSystemRights)" -eq 'FullControl' })
                if (-not $mine) { Edit-Access $p '/grant', "*${me}:(OI)(CI)F" }
                # Handed down from the folder above: this one gets a list of its own from now on, a copy to begin with.
                if (@($was | Where-Object { $_.Inherited })) { Edit-Access $p '/inheritance:d' }
                foreach ($o in $was) { Edit-Access $p '/remove:g', "*$($o.Sid)" }
                $left = @(Get-OtherReaders $p | Where-Object { $_.Sid -in @($x.s) })
                if ($left) { "FAILED: $((@($left | ForEach-Object { $_.Name })) -join ', ') can still get into $p" }
                else { "$((@($was | ForEach-Object { $_.Name })) -join ', ') can't get into $p any more."; foreach ($o in $was) { "   To give it back:  icacls `"$p`" /grant `"$($o.Name):(OI)(CI)$(if ($o.Write) { 'M' } else { 'RX' })`"" } }
            } catch { "FAILED: $p`: $($_.Exception.Message)" }
        }
    }
    default { "Unknown fix '$Fix'." }
}
'@

# The clipboard can be briefly held by another program (clipboard managers, remote desktop); SetText
# then fails at once. SetDataObject retries for up to a second.
function Set-ClipboardText([string]$Text) { [System.Windows.Forms.Clipboard]::SetDataObject($Text, $true, 10, 100) }

# Kind 'security': the same window with the Security Check in it. Opened from another window ($Owner), it returns what is
# to be done once both are closed.
function Show-DiagnoseDialog([string]$Kind = 'diagnose', $Owner = $form) {
    $isSec = $Kind -eq 'security'; $name = $(if ($isSec) { 'Security Check' } else { 'Diagnose & Fix' })
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "OpenClaw $name"
    $dlg.Size = New-Object System.Drawing.Size(860, 640)
    $dlg.MinimumSize = New-Object System.Drawing.Size($(if ($isSec) { 800 } else { 700 }), 480)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblTop = New-Object System.Windows.Forms.Label
    $lblTop.Location = New-Object System.Drawing.Point(15, 12)
    $lblTop.Size = New-Object System.Drawing.Size(815, 20)
    $lblTop.Anchor = "Top, Left, Right"
    $lblTop.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
    $dlg.Controls.Add($lblTop)

    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point(15, 38)
    $lv.Size = New-Object System.Drawing.Size(815, 330)
    $lv.Anchor = "Top, Left, Right, Bottom"
    $lv.View = "Details"; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false
    [void]$lv.Columns.Add("", 60)
    [void]$lv.Columns.Add("Check", 140)
    [void]$lv.Columns.Add("Finding", 590)
    $dlg.Controls.Add($lv)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(15, 376)
    $txt.Size = New-Object System.Drawing.Size(815, 170)
    $txt.Anchor = "Left, Right, Bottom"
    $txt.Multiline = $true; $txt.ReadOnly = $true; $txt.ScrollBars = "Vertical"
    $txt.BackColor = [System.Drawing.Color]::White
    $dlg.Controls.Add($txt)

    $btnFix = New-Object System.Windows.Forms.Button
    $btnFix.Location = New-Object System.Drawing.Point(15, 556)
    $btnFix.Size = New-Object System.Drawing.Size(330, 30)
    $btnFix.Anchor = "Left, Bottom"
    $btnFix.Text = "Fix"
    $btnFix.Enabled = $false
    $dlg.Controls.Add($btnFix)
    Set-FlatButtonStyle $btnFix -Primary $true

    # Something that OpenClaw's own check warns about can be just what the user wants.
    $btnHide = New-Object System.Windows.Forms.Button
    $btnHide.Location = New-Object System.Drawing.Point(353, 556)
    $btnHide.Size = New-Object System.Drawing.Size(105, 30)
    $btnHide.Anchor = "Left, Bottom"
    $btnHide.Text = "Hide This"
    $btnHide.Enabled = $false; $btnHide.Visible = $isSec
    $dlg.Controls.Add($btnHide)

    $btnAgain = New-Object System.Windows.Forms.Button
    $btnAgain.Location = New-Object System.Drawing.Point(530, 556)
    $btnAgain.Size = New-Object System.Drawing.Size(95, 30)
    $btnAgain.Anchor = "Right, Bottom"
    $btnAgain.Text = "Check again"
    $dlg.Controls.Add($btnAgain)
    $btnCopy = New-Object System.Windows.Forms.Button
    $btnCopy.Location = New-Object System.Drawing.Point(632, 556)
    $btnCopy.Size = New-Object System.Drawing.Size(95, 30)
    $btnCopy.Anchor = "Right, Bottom"
    $btnCopy.Text = "Copy results"
    $dlg.Controls.Add($btnCopy)
    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Location = New-Object System.Drawing.Point(735, 556)
    $btnClose.Size = New-Object System.Drawing.Size(95, 30)
    $btnClose.Anchor = "Right, Bottom"
    $btnClose.Text = "Close"
    $btnClose.DialogResult = "Cancel"
    $dlg.Controls.Add($btnClose)
    $dlg.CancelButton = $btnClose
    foreach ($b in @($btnHide, $btnAgain, $btnCopy, $btnClose)) { Set-FlatButtonStyle $b }

    $st = @{ Run = $null; Results = (New-Object System.Collections.ArrayList); Fixing = $false; Then = '' }
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 250

    $colorFor = @{ OK = [System.Drawing.Color]::DarkGreen; WARN = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
                   FAIL = [System.Drawing.Color]::DarkRed; INFO = [System.Drawing.Color]::FromArgb(255, 60, 90, 140); HID = [System.Drawing.Color]::Gray }
    $labelFor = @{ OK = 'OK'; WARN = 'Warning'; FAIL = 'Problem'; INFO = 'Tip'; HID = 'Hidden' }

    $updateTop = {
        $n = @{ FAIL = 0; WARN = 0; INFO = 0 }
        foreach ($r in $st.Results) { if ($n.ContainsKey($r.Status)) { $n[$r.Status]++ } }
        $busy = [bool]$st.Run
        $lblTop.Text = $(if ($busy) { "Checking... ($($st.Results.Count) done; OpenClaw's own $(if ($isSec) { 'check takes up to a minute' } else { 'checks take 15 seconds' }), or longer on a busy PC)" }
                         elseif ($n.FAIL) { "$($n.FAIL) problem(s), $($n.WARN) warning(s). Select one to see what it means and how to fix it." }
                         elseif ($n.WARN) { "No problems, $($n.WARN) warning(s). Select one for details." }
                         else { "All good." + $(if ($n.INFO) { " $($n.INFO) tip(s) below." }) })
        $lblTop.ForeColor = $(if ($busy) { $colorText } elseif ($n.FAIL) { $colorFor.FAIL } elseif ($n.WARN) { $colorFor.WARN } else { $colorFor.OK })
    }.GetNewClosure()

    $showSel = {
        if ($lv.SelectedItems.Count -eq 0) { $btnFix.Enabled = $false; $btnFix.Text = "Fix"; $btnHide.Enabled = $false; return }
        $r = $lv.SelectedItems[0].Tag; $btnHide.Enabled = [bool]"$($r.Key)" -and -not $st.Run; $btnHide.Text = $(if ($r.Status -eq 'HID') { 'Show It Again' } else { 'Hide This' })
        $txt.Text = "$($r.Title): $($r.Finding)`r`n`r`n$($r.Detail)"
        if ($r.Fix) { $btnFix.Text = $r.FixText; $btnFix.Enabled = -not $st.Fixing -and -not $st.Run }
        else { $btnFix.Text = "(nothing to fix here)"; $btnFix.Enabled = $false }
    }.GetNewClosure()
    $lv.Add_SelectedIndexChanged({ try { & $showSel } catch { Log "DIAG SELECT ERROR: $($_.Exception.Message)" } }.GetNewClosure())

    $start = {
        if ($st.Run) { return }
        $lv.Items.Clear(); $st.Results.Clear(); $txt.Text = ''
        $btnFix.Enabled = $false; $btnAgain.Enabled = $false
        $btnHide.Enabled = $false
        $st.Run = $(if ($isSec) { Start-BackgroundScript -ScriptText $securityCheckSrc -ArgumentList @($TaskName, $runLogFile, $backupDir, (Get-LineVersion)) } else { Start-BackgroundScript -ScriptText $diagChecksSrc -ArgumentList @($TaskName, $runLogFile) })
        & $updateTop
        $timer.Start()
    }.GetNewClosure()

    $timer.Add_Tick({
      try {
        $run = $st.Run
        if (-not $run) { $timer.Stop(); return }
        while ($run.NextIndex -lt $run.Output.Count) {
            $r = $run.Output[$run.NextIndex]; $run.NextIndex++
            if ($r -isnot [string] -and $r.PSObject.Properties['Kind'] -and $r.Kind -eq 'diag') {
                [void]$st.Results.Add($r)
                $it = New-Object System.Windows.Forms.ListViewItem($labelFor[$r.Status])
                [void]$it.SubItems.Add($r.Title)
                [void]$it.SubItems.Add($(if ($r.Fix -and $r.Fix -notmatch '^(ui-|open-)') { "$($r.Finding)   [fix available]" } else { $r.Finding }))
                $it.ForeColor = $colorFor[$r.Status]
                $it.Tag = $r
                # Problems first, then warnings, tips, OK -- in the order they arrived within each.
                $rank = @{ FAIL = 0; WARN = 1; INFO = 2; OK = 3; HID = 4 }
                $pos = $lv.Items.Count
                for ($i = 0; $i -lt $lv.Items.Count; $i++) { if ($rank[$lv.Items[$i].Tag.Status] -gt $rank[$r.Status]) { $pos = $i; break } }
                [void]$lv.Items.Insert($pos, $it)
            }
        }
        if ($run.Async.IsCompleted) {
            $timer.Stop()
            try { $run.PS.EndInvoke($run.Async) | Out-Null } catch { Log "DIAG CHECKS ERROR: $($_.Exception.Message)" }
            foreach ($e in $run.PS.Streams.Error) { Log "DIAG CHECKS ERROR: $e" }
            $run.PS.Dispose()
            $st.Run = $null
            $btnAgain.Enabled = $true
            Log "$(if ($isSec) { 'Security Check' } else { 'Diagnose' }): $(($st.Results | ForEach-Object { "$($_.Id)=$($_.Status)" }) -join ' ')"
            # A row picked while the checks still ran has its Fix button off: on now.
            if ($lv.SelectedItems.Count -gt 0) { & $showSel } elseif ($lv.Items.Count -gt 0) { $lv.Items[0].Selected = $true }
        }
        & $updateTop
      } catch { Log "DIAG TIMER ERROR: $($_.Exception.Message)"; $timer.Stop(); $st.Run = $null; $btnAgain.Enabled = $true }
    }.GetNewClosure())

    $btnAgain.Add_Click({ try { & $start } catch { Log "DIAG START ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    $btnHide.Add_Click({
        try {
            if ($lv.SelectedItems.Count -eq 0) { return }; $k = "$($lv.SelectedItems[0].Tag.Key)"; if (-not $k) { return }
            Set-HiddenNote $runLogFile $k ($lv.SelectedItems[0].Tag.Status -ne 'HID') 'security-hidden.json'; & $start
        } catch { Log "SECURITY HIDE ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $btnCopy.Add_Click({
        try {
            $lines = @("OpenClaw $name -- $(Get-Date -Format 'yyyy-MM-dd HH:mm') -- tool v$toolVersion", '')
            foreach ($it in $lv.Items) { $r = $it.Tag; $lines += ("[{0}] {1}: {2}" -f $labelFor[$r.Status], $r.Title, $r.Finding) }
            Set-ClipboardText ((Protect-ReportText ($lines -join "`r`n")))
            $lblTop.Text = "Copied (your Windows user name is replaced with <user>)."
        } catch { Log "DIAG COPY ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $btnFix.Add_Click({
      try {
        if ($lv.SelectedItems.Count -eq 0) { return }
        $r = $lv.SelectedItems[0].Tag
        switch ($r.Fix) {
            'ui-settings' { Show-SettingsDialog; & $start; return }
            'ui-digests' { Show-DigestViewer; return }
            'ui-freezes' { Show-FreezeCauses; return }
            'gateway-speed' { if (Request-GatewaySpeed 'Full' $dlg) { & $start }; return }
            'ui-node' { Show-NodeUpdate; return }
            'ui-security' { $t = @(Show-DiagnoseDialog 'security' $dlg)[-1]; if ($t) { $st.Then = "$t"; $dlg.Close() }; return }
            'ui-upgrade' { $st.Then = 'upgrade'; $dlg.Close(); return }
            'ui-install-openclaw' { $st.Then = 'install'; $dlg.Close(); return }
            'ui-notes' { Show-DoctorNotes $dlg; return }
            'ui-doctor' { $st.Then = 'doctor'; $dlg.Close(); return }
            'ui-plugins' { $st.Then = 'plugins'; $dlg.Close(); return }
            'ui-backups' { Show-Backups; if (-not $script:bgRun) { & $start }; return }
            'ui-install-watchdog' {
                if (-not (Get-WatchdogSourceDir)) {
                    [void][System.Windows.Forms.MessageBox]::Show("The watchdog's files aren't next to this tool, so it can't be installed from here. Run this tool's installer again with 'Install the OpenClaw Gateway Watchdog' ticked.", "Diagnose & Fix", "OK", "Information")
                    return
                }
                $a = [System.Windows.Forms.MessageBox]::Show("Install the gateway watchdog?`n`nIt's copied into $env:USERPROFILE\.openclaw and runs every 5 minutes (and at logon) as a scheduled task under your account.", "Diagnose & Fix", "OKCancel", "Question")
                if ($a -ne 'OK') { return }
                try { Install-GatewayWatchdog; Update-WatchdogButton }
                catch { [void][System.Windows.Forms.MessageBox]::Show("Couldn't install it: $($_.Exception.Message)", "Diagnose & Fix", "OK", "Warning") }
                & $start; return
            }
            'open-folder' { if (Test-Path $r.FixArg) { Start-Process explorer.exe "`"$($r.FixArg)`"" }; return }
        }
        $ok = [System.Windows.Forms.MessageBox]::Show("$($r.FixText)?`n`n$($r.Title): $($r.Finding)$(if ($r.Fix -eq 'folder-access') { "`n`nYour own access, Windows' and the administrators' stay as they are. This can take a minute." })", $name, "OKCancel", "Question")
        if ($ok -ne 'OK') { return }
        Log "Diagnose fix: $($r.Fix) $($r.FixArg)"
        $st.Fixing = $true; $btnFix.Enabled = $false; $btnAgain.Enabled = $false
        $lblTop.Text = "Fixing: $($r.FixText)..."; $lblTop.ForeColor = $colorText
        $fixRun = Start-BackgroundScript -ScriptText $diagFixSrc -ArgumentList @($r.Fix, $r.FixArg, $TaskName)
        $ft = New-Object System.Windows.Forms.Timer
        $ft.Interval = 300
        $ft.Add_Tick({
          try {
            if (-not $fixRun.Async.IsCompleted) { return }
            $ft.Stop()
            $err = $null
            try { $fixRun.PS.EndInvoke($fixRun.Async) | Out-Null } catch { $err = $_.Exception.Message }
            $out = @($fixRun.Output | ForEach-Object { "$_" })
            foreach ($e in $fixRun.PS.Streams.Error) { $out += "ERROR: $e" }
            if ($err) { $out += "ERROR: $err" }
            if (-not $out) { $out = @("Nothing needed doing -- it had already sorted itself out.") }
            $fixRun.PS.Dispose()
            foreach ($l in $out) { Log "  fix: $l" }
            $st.Fixing = $false
            [System.Windows.Forms.MessageBox]::Show(($out -join "`n"), $name, "OK", $(if ($out -match '^(ERROR|FAILED)') { "Warning" } else { "Information" })) | Out-Null
            try { Update-WatchdogButton; Invoke-StatusRefresh } catch {}
            & $start
          } catch { Log "DIAG FIX TIMER ERROR: $($_.Exception.Message)"; $ft.Stop(); $st.Fixing = $false; $btnAgain.Enabled = $true }
        }.GetNewClosure())
        $ft.Start()
      } catch { Log "DIAG FIX ERROR: $($_.Exception.Message)"; $st.Fixing = $false; $btnAgain.Enabled = $true }
    }.GetNewClosure())

    $dlg.Add_Shown({ try { & $start } catch { Log "DIAG START ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    # Not waited for: a check that waits for OpenClaw can't be stopped at once, and the window would stand still.
    $dlg.Add_FormClosed({ $timer.Stop(); if ($st.Run) { try { [void]$st.Run.PS.BeginStop($null, $null) } catch {} } }.GetNewClosure())
    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($Owner)
    $dlg.Dispose()
    if ($Owner -ne $form) { return $st.Then }
    if ($st.Then -eq 'upgrade') { $btnUpgrade.PerformClick() } elseif ($st.Then -eq 'doctor') { $btnRunDoctor.PerformClick() } elseif ($st.Then -eq 'plugins') { $btnUpdatePlugins.PerformClick() } elseif ($st.Then -eq 'install') { Show-InstallOpenClaw }
}
# What the watchdog wrote down about a run that was cut off is settled once this kind of run went through.
function Clear-CutOff([string]$Kind) {
    try {
        $f = "$env:USERPROFILE\.openclaw\upgrade-tool-cut-off.json"; if (-not (Test-Path -LiteralPath $f)) { return }
        $w = "$((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).what)"
        if ($Kind -in 'upgrade', 'rollback', 'restore' -or ($Kind -eq 'doctor' -and $w -notlike 'the restore*') -or ($Kind -eq 'plugins' -and $w -like 'the plugin update*') -or ($Kind -eq 'node' -and $w -like 'the Node.js*') -or ($Kind -eq 'install' -and $w -like 'the installation*')) { Remove-Item -LiteralPath $f -Force; Log "Settled: $w was cut off before" }
    } catch { Log "CUT-OFF NOTE ERROR: $($_.Exception.Message)" }
}

# --- Report for upstream ---------------------------------------------------------------------------
# Puts together what an OpenClaw bug report needs -- versions, uptime, freezes and their causes,
# start-up times, top errors -- from data the watchdog already keeps, with personal details taken
# out. Shown in an editable box first; nothing is sent anywhere. Never reads openclaw.json.
function Protect-ReportText([string]$t) {
    $u = [regex]::Escape($env:USERNAME)
    $t = $t -replace "(?i)\\Users\\$u\b", '\Users\<user>' -replace "(?i)/Users/$u\b", '/Users/<user>'
    $t = $t -replace "(?i)\b$([regex]::Escape($env:COMPUTERNAME))\b", '<pc>'
    $t = $t -replace '(?i)https?://(discord(app)?\.com/api/webhooks|hooks\.slack\.com)/\S+', '<webhook>'
    $t = $t -replace '[\w.+-]+@[\w-]+\.[\w.-]+', '<email>'
    $t = $t -replace '(?i)\b(token|key|secret|password|auth|bearer)\b(["'':=\s]+)[^\s"'',;]{8,}', '$1$2<redacted>'
    $t = $t -replace '\b(sk|xox[abp]|ghp|gho|github_pat)[-_][A-Za-z0-9_-]{10,}', '<redacted>'
    # Long random-looking strings (tokens, keys): 32+ characters mixing letters and digits.
    $t = [regex]::Replace($t, '\b(?=[A-Za-z0-9_-]*\d)(?=[A-Za-z0-9_-]*[A-Za-z])[A-Za-z0-9_-]{32,}\b', '<redacted>')
    $t
}

function Get-UpstreamReport([string]$OpenClawVersion) {
    $oc = Join-Path $env:USERPROFILE '.openclaw'
    $L = New-Object System.Collections.Generic.List[string]
    # Only these fields: with all of them, Windows first measures the processor's load, for more than a second.
    $os = Get-CimInstance Win32_OperatingSystem -Property Caption, BuildNumber, TotalVisibleMemorySize -ErrorAction SilentlyContinue
    $cpu = @(Get-CimInstance Win32_Processor -Property Name, NumberOfCores, NumberOfLogicalProcessors -ErrorAction SilentlyContinue)[0]
    $nodeV = try { "$(& node --version 2>$null)".Trim() } catch { '?' }
    $L.Add('## Environment')
    $L.Add("- OpenClaw: $OpenClawVersion")
    $L.Add("- Node: $nodeV")
    $L.Add("- Windows: $(if ($os) { "$($os.Caption) build $($os.BuildNumber)" } else { '?' })")
    if ($cpu) { $L.Add(("- CPU: {0} ({1} cores / {2} threads), RAM {3:N0} GB" -f $cpu.Name.Trim(), $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors, ($os.TotalVisibleMemorySize / 1MB))) }
    $L.Add("- Gateway runs as a Windows scheduled task; numbers below come from the Unofficial Upgrade Tool for OpenClaw v$toolVersion's watchdog (an independent project), which reads OpenClaw's own log.")
    $L.Add('')

    try {
        $hist = Get-OutageHistory
        $L.Add('## Uptime')
        foreach ($w in @(@('7 days', 7), @('30 days', 30))) {
            $u = Get-UptimePercent $hist $w[1]
            if ($u) { $L.Add(("- {0}: {1:N2}% up, {2} outage(s), {3} down" -f $w[0], $u.Percent, $u.Count, (Format-Minutes $u.DownMinutes))) }
        }
        $L.Add('')
    } catch {}

    # Main-thread stalls: the last 7 days of digests.
    $digs = @(Get-ChildItem (Join-Path $oc 'logs\daily') -Filter 'openclaw-*.json' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 7 |
        ForEach-Object { try { Get-Content $_.FullName -Raw | ConvertFrom-Json } catch {} })
    if ($digs) {
        $L.Add('## Main-thread stalls (`main-thread stall: elapsedMs=` lines)')
        $L.Add('| Day | Stalls | Frozen total | Per hour | Longest |')
        $L.Add('|---|---|---|---|---|')
        foreach ($d in $digs) {
            $h = [math]::Max(1.0, ([datetime]$d.lastAt - [datetime]$d.firstAt).TotalHours)
            $L.Add(("| {0} | {1} | {2:N0} s | {3:N0} s | {4:N1} s |" -f $d.date, $d.stalls.count, [double]$d.stalls.totalSec, ([double]$d.stalls.totalSec / $h), [double]$d.stalls.longestSec))
        }
        $L.Add('')
        $hot = @{}
        foreach ($d in $digs) { foreach ($s in @($d.hotSpots)) { if ($s.frame) { $k = Format-DigestFrame $s.frame; $hot[$k] = [double]$hot[$k] + [double]$s.sec } } }
        if ($hot.Count) {
            $tot = ($hot.Values | Measure-Object -Sum).Sum
            $L.Add('Top self-time frames in `main-thread stall profile` lines over those days:')
            foreach ($e in ($hot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 8)) {
                $L.Add(("- {0:N0}%  ``{1}``" -f (100 * $e.Value / $tot), $e.Key))
            }
            $L.Add('')
        }
    }

    $sh = Join-Path $oc 'logs\startup-history.csv'
    $starts = @(if (Test-Path $sh) { Import-Csv $sh | Select-Object -Last 8 })
    if ($starts) {
        $L.Add('## Gateway start-ups (`startup phase: ready` total, slowest `plugins.gateway-load.plugin.*`)')
        $L.Add('| Ready at | Took | Slowest plugins |')
        $L.Add('|---|---|---|')
        foreach ($s in $starts) {
            $sec = [double]$s.seconds
            $L.Add(("| {0} | {1}m {2:00}s | {3} ({4} s) |" -f $s.ready, [math]::Floor($sec / 60), ($sec % 60), ($s.slowestPlugins -replace '\+', ', '), $s.slowestPluginSec))
        }
        $L.Add('')
    }

    $today = @($digs | Select-Object -Last 1)[0]
    if ($today -and $today.errors -and @($today.errors.top).Count) {
        $L.Add("## Most frequent errors on $($today.date) ($($today.errors.count) errors, $($today.errors.warnCount) warnings)")
        foreach ($e in @($today.errors.top | Select-Object -First 8)) { $L.Add(("- {0}x  ``{1}``" -f $e.count, $e.msg)) }
        $L.Add('')
    }
    Protect-ReportText ($L -join "`r`n")
}

function Show-UpstreamReport {
    $ver = "$($lblCurrent.Text -replace '^Current version:\s*(OpenClaw\s+)?', '')"
    if ($ver -match 'checking|could not') { $ver = '?' }
    $text = Get-UpstreamReport $ver

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Report for OpenClaw upstream"
    $dlg.Size = New-Object System.Drawing.Size(860, 680)
    $dlg.MinimumSize = New-Object System.Drawing.Size(820, 420)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point(15, 10)
    $lbl.Size = New-Object System.Drawing.Size(815, 34)
    $lbl.Anchor = "Top, Left, Right"
    $lbl.Text = "What OpenClaw's developers usually ask for, from the data the watchdog keeps. Your user name, PC name, e-mail addresses, webhook URLs and anything that looks like a token or key are taken out; openclaw.json is never read. Edit freely, then copy it into an issue."
    $dlg.Controls.Add($lbl)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(15, 48)
    $txt.Size = New-Object System.Drawing.Size(815, 538)
    $txt.Anchor = "Top, Left, Right, Bottom"
    $txt.Multiline = $true; $txt.ScrollBars = "Both"; $txt.WordWrap = $false
    $txt.Font = New-Object System.Drawing.Font("Consolas", 9)
    $txt.Text = $text
    $dlg.Controls.Add($txt)
    $dlg.Add_Shown({ $txt.Select(0, 0) }.GetNewClosure())   # not all of it in blue

    $btnCopyR = New-Object System.Windows.Forms.Button
    $btnCopyR.Location = New-Object System.Drawing.Point(15, 596)
    $btnCopyR.Size = New-Object System.Drawing.Size(130, 30)
    $btnCopyR.Anchor = "Left, Bottom"
    $btnCopyR.Text = "Copy"
    $dlg.Controls.Add($btnCopyR)
    Set-FlatButtonStyle $btnCopyR -Primary $true
    $btnIssues = New-Object System.Windows.Forms.Button
    $btnIssues.Location = New-Object System.Drawing.Point(155, 596)
    $btnIssues.Size = New-Object System.Drawing.Size(200, 30)
    $btnIssues.Anchor = "Left, Bottom"
    $btnIssues.Text = "Open OpenClaw's issue list"
    $dlg.Controls.Add($btnIssues)
    $btnWatchR = New-Object System.Windows.Forms.Button
    $btnWatchR.Location = New-Object System.Drawing.Point(365, 596)
    $btnWatchR.Size = New-Object System.Drawing.Size(150, 30)
    $btnWatchR.Anchor = "Left, Bottom"
    $btnWatchR.Text = "Watched issues..."
    $dlg.Controls.Add($btnWatchR)
    $btnCloseR = New-Object System.Windows.Forms.Button
    $btnCloseR.Location = New-Object System.Drawing.Point(735, 596)
    $btnCloseR.Size = New-Object System.Drawing.Size(95, 30)
    $btnCloseR.Anchor = "Right, Bottom"
    $btnCloseR.Text = "Close"
    $btnCloseR.DialogResult = "Cancel"
    $dlg.Controls.Add($btnCloseR)
    $dlg.CancelButton = $btnCloseR
    foreach ($b in @($btnIssues, $btnWatchR, $btnCloseR)) { Set-FlatButtonStyle $b }

    $btnCopyR.Add_Click({ try { Set-ClipboardText ($txt.Text); $btnCopyR.Text = "Copied" } catch { Log "REPORT COPY ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    # Opens the issue list, not a pre-filled new issue: the text goes in by paste, never in a URL.
    $btnIssues.Add_Click({ Start-Process 'https://github.com/openclaw/openclaw/issues?q=is%3Aissue+is%3Aopen+windows' })
    $btnWatchR.Add_Click({ try { Show-WatchedIssues } catch { Log "ISSUES ERROR: $($_.Exception.Message)" } })
    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}

# ---- Node.js update (v1.14.0) ------------------------------------------------------------------
# OpenClaw runs on Node.js, and nothing else here keeps Node itself current. How it's updated depends
# on how it was installed:
#   portable  -- a node folder somewhere (this PC: C:\tools\node-26.12.1, named in gateway.cmd and on
#                the user PATH). The new version goes in a sibling folder, gateway.cmd and PATH are
#                pointed at it, and the old folder is kept, so anything still using it keeps working
#                and going back is just pointing them back.
#   msi       -- Program Files\nodejs: the official installer, run silently.
#   nvm/fnm/volta/scoop/choco -- a version manager owns it; the tool shows its command instead.
# Which version: the newest release in the major you're on (same ABI, so OpenClaw's native modules
# keep working), plus the newest LTS major if OpenClaw's own "engines" allows it.
# $Engines: what an OpenClaw that isn't installed yet needs. $PathFirst: the Node.js that npm runs on, not the gateway's.
$nodeInfoSrc = @'
param($Fetch, $Engines = '', $PathFirst = $false)
function Get-V([string]$s) { if ($s -match '(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" } }
function Test-Engines([string]$range, [version]$v) {
    if (-not $range) { return $true }
    foreach ($alt in ($range -split '\|\|')) {
        $ok = $true
        foreach ($c in @($alt.Trim() -split '\s+' | Where-Object { $_ })) {
            if ($c -notmatch '^(>=|<=|>|<|=)?v?(\d+(?:\.\d+){0,2})') { continue }
            $op = $Matches[1]; $parts = @($Matches[2] -split '\.'); while ($parts.Count -lt 3) { $parts += '0' }
            $w = [version]($parts -join '.')
            $r = switch ($op) { '>=' { $v -ge $w } '<=' { $v -le $w } '>' { $v -gt $w } '<' { $v -lt $w } default { $v -eq $w } }
            if (-not $r) { $ok = $false; break }
        }
        if ($ok) { return $true }
    }
    $false
}
$info = [ordered]@{ Kind = 'none'; Version = $null; NodeExe = $null; NodeDir = $null; GatewayNode = $null; PathNode = $null
                    Engines = ''; OpenClaw = ''; Arch = $(if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' })
                    Manager = ''; Candidates = @(); Error = ''; Fetched = $false; Fits = $false; HasNpm = $false }
try {
    $pkg = Get-Content "$env:APPDATA\npm\node_modules\openclaw\package.json" -Raw -ErrorAction Stop | ConvertFrom-Json
    $info.Engines = "$($pkg.engines.node)"; $info.OpenClaw = "$($pkg.version)"
} catch {}
if (-not $info.Engines) { $info.Engines = "$Engines" }
# The gateway's node is the one that matters; gateway.cmd names it (or relies on PATH).
$gw = Join-Path $env:USERPROFILE '.openclaw\gateway.cmd'
if (Test-Path -LiteralPath $gw -PathType Leaf) {
    $m = [regex]::Match([IO.File]::ReadAllText($gw), '"?([A-Za-z]:\\[^"\r\n]*?\\node\.exe)"?', 'IgnoreCase')
    if ($m.Success) { $info.GatewayNode = $m.Groups[1].Value }
}
$w = @(& where.exe node.exe 2>$null)
if ($w.Count) { $info.PathNode = "$($w[0])" }
$info.NodeExe = if ($PathFirst -and $info.PathNode) { $info.PathNode } elseif ($info.GatewayNode -and (Test-Path -LiteralPath $info.GatewayNode)) { $info.GatewayNode } else { $info.PathNode }
if ($info.NodeExe) {
    $info.NodeDir = Split-Path $info.NodeExe
    try { $info.Version = "$(& $info.NodeExe -v 2>$null)".Trim().TrimStart('v') } catch {}
    $info.Fits = [bool]($info.Version -and (Test-Engines $info.Engines (Get-V $info.Version)))
    $d = $info.NodeDir; $info.HasNpm = Test-Path -LiteralPath "$d\npm.cmd"
    $info.Kind = if (($env:NVM_SYMLINK -and $d -ieq $env:NVM_SYMLINK.TrimEnd('\')) -or ($env:NVM_HOME -and $d -like "$($env:NVM_HOME.TrimEnd('\'))*")) { 'nvm' }
                 elseif ($d -match '(?i)\\fnm(_multishells)?\\') { 'fnm' }
                 elseif ($d -match '(?i)\\volta\\') { 'volta' }
                 elseif ($d -match '(?i)\\scoop\\') { 'scoop' }
                 elseif ($d -match '(?i)\\chocolatey\\') { 'choco' }
                 elseif ($d -ieq "$env:ProgramFiles\nodejs") { 'msi' }
                 else { 'portable' }
}
if ($Fetch -and ($info.Version -or $info.Engines)) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $idx = Invoke-RestMethod -Uri 'https://nodejs.org/dist/index.json' -TimeoutSec 20 -UseBasicParsing
        $info.Fetched = $true
        $cur = Get-V "$($info.Version)"
        $want = if ($info.Kind -eq 'msi') { "win-$($info.Arch)-msi" } else { "win-$($info.Arch)-zip" }
        $rel = @($idx | Where-Object { @($_.files) -contains $want } | ForEach-Object { [pscustomobject]@{ V = (Get-V $_.version); Date = "$($_.date)"; Lts = $(if ($_.lts) { "$($_.lts)" } else { '' }) } } | Where-Object { $_.V })
        $same = $rel | Where-Object { $cur -and $_.V.Major -eq $cur.Major -and $_.V -gt $cur } | Sort-Object V -Descending | Select-Object -First 1
        # A newer major than yours; if yours doesn't fit OpenClaw at all, whichever does.
        $lts = $rel | Where-Object { $_.Lts -and (-not $cur -or -not $info.Fits -or $_.V.Major -gt $cur.Major) -and (Test-Engines $info.Engines $_.V) } | Sort-Object V -Descending | Select-Object -First 1
        if ($same -and $lts -and $same.V -eq $lts.V) { $lts = $null }
        $c = @()
        if ($same) { $c += [pscustomobject]@{ Version = "$($same.V)"; Date = $same.Date; Lts = $same.Lts; Kind = 'same'; Note = "newest Node $($cur.Major).x"; Fits = (Test-Engines $info.Engines $same.V) } }
        if ($lts) { $c += [pscustomobject]@{ Version = "$($lts.V)"; Date = $lts.Date; Lts = $lts.Lts; Kind = 'major'; Note = "$(if ($cur -and $lts.V -gt $cur) { 'newer major ' })(LTS '$($lts.Lts)'), allowed by OpenClaw's requirements"; Fits = $true } }
        $info.Candidates = $c
        if ($cur -and -not $info.Fits) { $info.Error = "Node $($info.Version) is outside what OpenClaw $($info.OpenClaw) supports ($($info.Engines))." }
    } catch { $info.Error = "Couldn't reach nodejs.org: $($_.Exception.Message)" }
}
$info.Manager = switch ($info.Kind) {
    'nvm' { 'nvm install {0} ; nvm use {0}' } 'fnm' { 'fnm install {0} ; fnm default {0}' } 'volta' { 'volta install node@{0}' }
    'scoop' { 'scoop update nodejs' } 'choco' { 'choco upgrade nodejs -y' } default { '' } }
[pscustomobject]$info
'@

# Downloads Node.js from nodejs.org and checks it against the checksum published there. A 'portable' one is unpacked
# into $Parent\node-<version>, and used as it is if it's there already; an 'msi' stays a file. $script:NodeNew is then
# the new node.exe, or the installer. Throws when anything is off; nothing has been changed then.
$nodeFetchSrc = @'
function Get-NodeFiles([string]$Version, [string]$Kind, [string]$Arch, [string]$Parent) {
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "'$Version' isn't a version of Node.js" }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $base = "https://nodejs.org/dist/v$Version"; $file = $(if ($Kind -eq 'msi') { "node-v$Version-$Arch.msi" } else { "node-v$Version-win-$Arch.zip" })
    if ($Kind -ne 'msi') { $dir = Join-Path $Parent "node-$Version"; $exe = Join-Path $dir 'node.exe' }
    if ($Kind -ne 'msi' -and (Test-Path -LiteralPath $exe) -and "$(& $exe -v 2>&1)".Trim() -eq "v$Version") { Out "Node $Version is already in $dir -- no download needed."; $script:NodeNew = $exe; return }
    $work = Join-Path $env:TEMP "openclaw-node-v$Version"; New-Item -ItemType Directory -Force -Path $work | Out-Null; $dl = Join-Path $work $file
    Out "Downloading $file from nodejs.org..."
    try {
        Invoke-WebRequest -Uri "$base/$file" -OutFile $dl -UseBasicParsing -TimeoutSec 600
        $sums = Invoke-RestMethod -Uri "$base/SHASUMS256.txt" -UseBasicParsing -TimeoutSec 60
    } catch { throw "Node.js couldn't be downloaded: $($_.Exception.Message)" }
    $expected = ("$sums" -split "`n" | Where-Object { $_ -match "\s$([regex]::Escape($file))\s*$" } | ForEach-Object { ($_ -split '\s+')[0] } | Select-Object -First 1)
    $actual = (Get-FileHash -LiteralPath $dl -Algorithm SHA256).Hash
    if (-not $expected -or $actual -ne $expected.ToUpper()) { Remove-Item -LiteralPath $dl -Force; throw "the download's SHA-256 doesn't match nodejs.org's published checksum (expected $expected, got $actual)" }
    Out ("  {0:N1} MB, SHA-256 matches nodejs.org's SHASUMS256.txt." -f ((Get-Item -LiteralPath $dl).Length / 1MB))
    if ($Kind -eq 'msi') { $script:NodeNew = $dl; return }
    if (Test-Path -LiteralPath $dir) { throw "$dir is there already, but its node.exe isn't Node $Version. Move that folder away first" }
    Out "Unpacking to $dir..."
    $tmp = "$dir.unpacking"
    try {
        New-Item -ItemType Directory -Force -Path $Parent | Out-Null
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($dl, $tmp)
        [IO.Directory]::Move((Get-ChildItem -LiteralPath $tmp -Directory | Select-Object -First 1).FullName, $dir)
        Remove-Item -LiteralPath $tmp -Recurse -Force; Remove-Item -LiteralPath $dl -Force
    } catch { throw "unpacking Node.js failed: $($_.Exception.Message)" }
    $got = "$(& $exe -v 2>&1)".Trim()
    if ($got -ne "v$Version") { throw "the new node.exe says '$got' instead of v$Version" }
    Out "  $exe runs: $got"
    $script:NodeNew = $exe
}
function Install-NodeMsi([string]$File) {
    $log = Join-Path (Split-Path $File) 'msiexec.log'
    Out "Running the Node.js installer silently (msiexec /qn)..."
    $p = Start-Process msiexec.exe -ArgumentList '/i', "`"$File`"", '/qn', '/norestart', '/l*v', "`"$log`"" -Wait -PassThru
    if ($p.ExitCode -eq 3010) { Out "  Installed; Windows wants a restart to finish replacing files that were in use." }
    elseif ($p.ExitCode -ne 0) { throw "msiexec exited $($p.ExitCode) (log: $log)" }
}
'@

# The update itself, run like an upgrade (output streams into the main window's log).
$nodeJobScriptText = "param(`$Version, `$Kind, `$NodeDir, `$Arch, `$TaskName)`r`n" + $invokeOpenClawCommandSrc + "`r`n" + $nodeFetchSrc + @'
function Out($m) { Write-Output $m }
$ProgressPreference = 'SilentlyContinue'
try { Get-NodeFiles $Version $Kind $Arch (Split-Path $NodeDir) }
catch { Out "FAILED: $($_.Exception.Message)"; Out "Nothing was changed."; Out "__RESULT__:FAIL"; return }
$newDir = $NodeDir; $newExe = Join-Path $NodeDir 'node.exe'
if ($Kind -eq 'portable') { $newExe = $script:NodeNew; $newDir = Split-Path $newExe }

Out "Pausing the gateway watchdog task so it can't interrupt this run..."
$weDisabledWatchdog = Suspend-GatewayWatchdog 'the Node.js update'
$gwCmd = Join-Path $env:USERPROFILE '.openclaw\gateway.cmd'
$gwBackup = $null; $pathBackup = $null; $switched = $false
try {
    Out "Stopping the gateway (openclaw gateway stop --force)..."
    $stopR = Invoke-OpenClawCommand "gateway stop --force" 60
    $stopR.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
    if (-not $stopR.Success) {
        Out "  (gateway stop --force reported exit $($stopR.ExitCode) -- falling back to Stop-ScheduledTask)"
        try { Stop-ScheduledTask -TaskName $TaskName } catch {}
    }
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline -and (Test-GatewayPort)) { Start-Sleep -Milliseconds 500 }
    Start-Sleep -Seconds 3

    if ($Kind -eq 'msi') {
        try { Install-NodeMsi $script:NodeNew } catch { Out "FAILED: $($_.Exception.Message). Node wasn't changed; starting the gateway again."; throw 'msi' }
        $got = "$(& $newExe -v 2>&1)".Trim()
        Out "  $newExe now reports $got"
        $switched = $true
    } else {
        # gateway.cmd: point the gateway at the new node.exe (backup first).
        $oldExe = Join-Path $NodeDir 'node.exe'
        if (Test-Path -LiteralPath $gwCmd -PathType Leaf) {
            $txt = [IO.File]::ReadAllText($gwCmd)
            if ($txt.IndexOf($oldExe, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $gwBackup = "$gwCmd.pre-node-$Version"
                Copy-Item -LiteralPath $gwCmd -Destination $gwBackup -Force
                $new = [regex]::Replace($txt, [regex]::Escape($oldExe), $newExe.Replace('$', '$$'), 'IgnoreCase')
                [IO.File]::WriteAllText($gwCmd, $new, (New-Object System.Text.UTF8Encoding($false)))
                Out "Pointed gateway.cmd at $newExe (old copy: $(Split-Path $gwBackup -Leaf))."
            } else {
                Out "gateway.cmd doesn't name $oldExe -- it finds node on PATH, so the PATH change below covers it."
            }
        }
        # User PATH: swap the old folder for the new one, keeping %VARIABLES% unexpanded.
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        $raw = $key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
        # Not $kind: PowerShell names ignore case, and $Kind (portable/msi) decides the roll-back below.
        $pathValueKind = try { $key.GetValueKind('Path') } catch { 'ExpandString' }
        $parts = @($raw -split ';')
        $hit = $false
        $newParts = foreach ($p in $parts) {
            if ($p -and ([Environment]::ExpandEnvironmentVariables($p).TrimEnd('\') -ieq $NodeDir.TrimEnd('\'))) { $hit = $true; $newDir } else { $p }
        }
        if ($hit) {
            $pathBackup = @{ Raw = $raw; Kind = $pathValueKind }
            $key.SetValue('Path', ($newParts -join ';'), $pathValueKind)
            # Tell Windows (and new programs) PATH changed: setting a user variable broadcasts it.
            [Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', '1', 'User'); [Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', $null, 'User')
            Out "Your user PATH now has $newDir instead of $NodeDir (programs started from now on use it)."
        } else {
            Out "Your user PATH doesn't list $NodeDir, so it was left alone."
        }
        $key.Close()
        $env:PATH = (@($env:PATH -split ';' | ForEach-Object { if ($_.TrimEnd('\') -ieq $NodeDir.TrimEnd('\')) { $newDir } else { $_ } }) -join ';')
        $switched = $true
    }

    Out "Starting the gateway ('$TaskName' task)..."
    try { Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop } catch { Out "  Start-ScheduledTask reported: $($_.Exception.Message)" }
    Out "Waiting for the gateway to listen on port 18789 (start-ups can take 10-20 minutes)..."
    Wait-GatewayPort 300 2700 $false
    if (-not $script:GatewayUp) { throw 'gateway' }
    Out "Gateway is up on Node $Version."
    $v = Invoke-OpenClawCommand '--version' 60
    Out "  openclaw --version: $(($v.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1))"
    if ($Kind -eq 'portable') { Out "The old Node folder ($NodeDir) is kept, so anything still using it keeps working. Delete it once you're happy." }
    Out "__RESULT__:OK"
} catch {
    $why = "$($_.Exception.Message)"
    if ($why -ne 'msi' -and $why -ne 'gateway') { Out "FAILED: $why" }
    if ($why -eq 'gateway') { Out "The gateway didn't come back up on Node $Version." }
    if ($switched -and $Kind -eq 'portable') {
        Out "Putting the old Node back..."
        try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch {}
        if ($gwBackup) { Copy-Item -LiteralPath $gwBackup -Destination $gwCmd -Force; Out "  gateway.cmd restored." }
        if ($pathBackup) {
            $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
            $key.SetValue('Path', $pathBackup.Raw, $pathBackup.Kind); $key.Close()
            [Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', '1', 'User'); [Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', $null, 'User')
            Out "  User PATH restored."
        }
    } elseif ($switched -and $Kind -eq 'msi') {
        Out "The installer can't be undone from here: reinstall your previous Node version from nodejs.org if OpenClaw won't run."
    }
    Out "Starting the gateway again..."
    try { Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop } catch { Out "  Start-ScheduledTask reported: $($_.Exception.Message)" }
    Out "__RESULT__:FAIL"
} finally {
    if ($weDisabledWatchdog) { Out "Re-enabling the gateway watchdog task..."; Resume-GatewayWatchdog }
}
'@

$script:nodeInfo = $null
$script:nodeRun = $null
$nodeTimer = New-Object System.Windows.Forms.Timer
$nodeTimer.Interval = 500
$nodeTimer.Add_Tick({
  try {
    if (-not $script:nodeRun -or -not $script:nodeRun.Async.IsCompleted) { return }
    $nodeTimer.Stop()
    $run = $script:nodeRun; $script:nodeRun = $null
    try { $run.PS.EndInvoke($run.Async) | Out-Null } catch {}
    $i = @($run.Output) | Where-Object { $_ -isnot [string] } | Select-Object -Last 1
    $run.PS.Dispose()
    if ($i) { $script:nodeInfo = $i; Update-NodeLink }
  } catch { Log "NODE CHECK ERROR: $($_.Exception.Message)" }
})
function Start-NodeCheck {
    if ($script:nodeRun) { return }
    $script:nodeRun = Start-BackgroundScript -ScriptText $nodeInfoSrc -ArgumentList @($true)
    $nodeTimer.Start()
}
function Update-NodeLink {
    $i = $script:nodeInfo
    if (-not $i -or -not $i.Version) { $linkNode.Text = "Node: not found"; $linkNode.LinkColor = [System.Drawing.Color]::DarkRed; return }
    $c = @($i.Candidates)
    if ($i.Error -and $i.Error -like 'Node * is outside*') { $linkNode.Text = "Node $($i.Version): too old"; $linkNode.LinkColor = [System.Drawing.Color]::DarkRed }
    elseif ($c.Count) { $linkNode.Text = "Node $($c[0].Version) available"; $linkNode.LinkColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0) }
    else { $linkNode.Text = "Node v$($i.Version)"; $linkNode.LinkColor = [System.Drawing.Color]::DimGray }
    $toolTip.SetToolTip($linkNode, "Node.js $($i.Version) at $($i.NodeDir)$(if ($c.Count) { " -- $($c[0].Version) is out" }). Click to update Node.")
}

function Show-NodeUpdate {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Update Node.js"
    $dlg.Size = New-Object System.Drawing.Size(600, 430)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblNow = New-Object System.Windows.Forms.Label
    $lblNow.Location = New-Object System.Drawing.Point(15, 12)
    $lblNow.Size = New-Object System.Drawing.Size(555, 64)
    $lblNow.Text = "Checking Node.js and nodejs.org..."
    $dlg.Controls.Add($lblNow)

    $grp = New-Object System.Windows.Forms.GroupBox
    $grp.Location = New-Object System.Drawing.Point(15, 80)
    $grp.Size = New-Object System.Drawing.Size(555, 82)
    $grp.Text = "Update to"
    $dlg.Controls.Add($grp)
    $rb1 = New-Object System.Windows.Forms.RadioButton
    $rb1.Location = New-Object System.Drawing.Point(12, 22); $rb1.Size = New-Object System.Drawing.Size(530, 22); $rb1.Visible = $false
    $rb2 = New-Object System.Windows.Forms.RadioButton
    $rb2.Location = New-Object System.Drawing.Point(12, 48); $rb2.Size = New-Object System.Drawing.Size(530, 22); $rb2.Visible = $false
    $grp.Controls.Add($rb1); $grp.Controls.Add($rb2)

    $lblHow = New-Object System.Windows.Forms.Label
    $lblHow.Location = New-Object System.Drawing.Point(15, 170)
    $lblHow.Size = New-Object System.Drawing.Size(555, 170)
    $lblHow.ForeColor = [System.Drawing.Color]::DimGray
    $dlg.Controls.Add($lblHow)

    $btnGo = New-Object System.Windows.Forms.Button
    $btnGo.Location = New-Object System.Drawing.Point(15, 348)
    $btnGo.Size = New-Object System.Drawing.Size(250, 30)
    $btnGo.Text = "Update Node"
    $btnGo.Enabled = $false
    $dlg.Controls.Add($btnGo)
    Set-FlatButtonStyle $btnGo -Primary $true
    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Location = New-Object System.Drawing.Point(475, 348)
    $btnClose.Size = New-Object System.Drawing.Size(95, 30)
    $btnClose.Text = "Close"
    $btnClose.DialogResult = "Cancel"
    $dlg.Controls.Add($btnClose)
    $dlg.CancelButton = $btnClose
    Set-FlatButtonStyle $btnClose

    $st = @{ Run = $null; Info = $null }
    $kindText = @{ portable = 'a portable copy (a plain folder)'; msi = "installed with the nodejs.org installer"; nvm = 'managed by nvm-windows'; fnm = 'managed by fnm'
                   volta = 'managed by Volta'; scoop = 'installed with Scoop'; choco = 'installed with Chocolatey' }
    $show = {
        $i = $st.Info
        if (-not $i -or -not $i.Version) { $lblNow.Text = "Node.js wasn't found (not in gateway.cmd, not on PATH). This tool can install it: Diagnose & Fix, the Node.js row."; return }
        $lblNow.Text = "Installed: Node $($i.Version) at $($i.NodeDir), $($kindText[$i.Kind]).`r`n" +
                       $(if ($i.Engines) { "OpenClaw $($i.OpenClaw) supports Node $($i.Engines)." } else { '' }) +
                       $(if ($i.Error) { "`r`n$($i.Error)" } else { '' })
        $c = @($i.Candidates)
        $rbs = @($rb1, $rb2)
        for ($k = 0; $k -lt 2; $k++) {
            if ($k -lt $c.Count) { $rbs[$k].Text = "Node $($c[$k].Version) -- $($c[$k].Note), released $($c[$k].Date)"; $rbs[$k].Tag = $c[$k]; $rbs[$k].Visible = $true }
            else { $rbs[$k].Visible = $false }
        }
        if ($c.Count) { $rb1.Checked = $true } else { if ($i.Fetched) { $grp.Text = "Up to date" }; $rb1.Text = $(if ($i.Fetched) { "Node $($i.Version) is the newest $(([version]$i.Version).Major).x release." } else { "Couldn't check nodejs.org." }); $rb1.Visible = $true; $rb1.Enabled = $false }
        if ($i.Manager) {
            $cmd = $(if ($c.Count) { $i.Manager -f $c[0].Version } else { $i.Manager -f $i.Version })
            $lblHow.Text = "Node here is $($kindText[$i.Kind]), so update it with that tool rather than from here:`r`n`r`n    $cmd`r`n`r`nThen restart the gateway (Restart Gateway on the main window)."
            $btnGo.Enabled = $false
        } elseif ($i.Kind -eq 'msi') {
            $lblHow.Text = "What happens: downloads the official installer from nodejs.org and checks its SHA-256, pauses the watchdog, stops the gateway gracefully, runs the installer silently, then starts the gateway and waits for it. OpenClaw is offline until the gateway is back. An installer update can't be undone from here (reinstall the old version from nodejs.org if needed). Other Node programs that are running may need a Windows restart to pick it up."
            $btnGo.Enabled = [bool]$c.Count
        } else {
            $lblHow.Text = "What happens: downloads Node from nodejs.org and checks its SHA-256, unpacks it next to the current folder (as node-<version>), pauses the watchdog and stops the gateway gracefully, points gateway.cmd and your user PATH at the new folder, then starts the gateway and waits for it (start-ups can take 10-20 minutes; OpenClaw is offline meanwhile). If the gateway doesn't come back, gateway.cmd and PATH are put back. The old folder is kept, so other programs still using it keep working."
            $btnGo.Enabled = [bool]$c.Count
        }
    }.GetNewClosure()

    $dlgTimer = New-Object System.Windows.Forms.Timer
    $dlgTimer.Interval = 250
    $dlgTimer.Add_Tick({
      try {
        $run = $st.Run
        if (-not $run -or -not $run.Async.IsCompleted) { return }
        $dlgTimer.Stop()
        try { $run.PS.EndInvoke($run.Async) | Out-Null } catch {}
        $st.Info = @($run.Output) | Where-Object { $_ -isnot [string] } | Select-Object -Last 1
        $run.PS.Dispose(); $st.Run = $null
        if ($st.Info) { $script:nodeInfo = $st.Info; Update-NodeLink }
        & $show
      } catch { Log "NODE DIALOG ERROR: $($_.Exception.Message)"; $dlgTimer.Stop() }
    }.GetNewClosure())

    $btnGo.Add_Click({
      try {
        $sel = @($rb1, $rb2) | Where-Object { $_.Visible -and $_.Checked -and $_.Tag } | Select-Object -First 1
        if (-not $sel) { return }
        $c = $sel.Tag; $i = $st.Info
        $major = if ($c.Kind -eq 'major') { "`n`nThis is a new major version of Node. OpenClaw's requirements allow it, but if a plugin's native module doesn't load, the gateway won't come back and the old Node is put back automatically." } else { '' }
        $ok = [System.Windows.Forms.MessageBox]::Show($dlg, "Update Node $($i.Version) to $($c.Version)?`n`nThe gateway is stopped for this and OpenClaw is offline until it has started again.$major", "Update Node.js", "OKCancel", "Question")
        if ($ok -ne 'OK') { return }
        $dlg.Tag = $c.Version
        $dlg.Close()
      } catch { Log "NODE UPDATE CLICK ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $dlg.Add_Shown({
      try {
        $st.Run = Start-BackgroundScript -ScriptText $nodeInfoSrc -ArgumentList @($true)
        $dlgTimer.Start()
      } catch { Log "NODE DIALOG START ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $dlg.Add_FormClosed({ $dlgTimer.Stop(); $dlgTimer.Dispose() }.GetNewClosure())

    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $ver = "$($dlg.Tag)"; $info = $st.Info
    $dlg.Dispose()
    if ($ver -and $info) { Start-NodeJob $ver $info }
}

function Start-NodeJob([string]$Version, $Info) {
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = "Updating Node.js to $Version..."
    $lblStatus.ForeColor = $colorText
    $script:jobKind = "node"
    Write-RunMarker "==== Node.js update started: $($Info.Version) -> $Version ($($Info.Kind), $($Info.NodeDir)) ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $nodeJobScriptText -ArgumentList @($Version, $Info.Kind, $Info.NodeDir, $Info.Arch, $TaskName)
    $script:timer.Start()
}

# ---- Installing OpenClaw (v1.23.0) ---------------------------------------------------------------
# On a PC without OpenClaw the main button says Install OpenClaw. The window behind it goes through what an OpenClaw
# needs, one step after the other: Node.js, the npm package, OpenClaw's own setup, the gateway's background task, and
# this tool's Quick setup. The tool does the first two (a job in the main window). OpenClaw's setup asks for accounts
# and permissions, so it runs in a window of its own and only the user answers it: nothing here presses on for them.
$installCheckSrc = "param(`$NodeInfoSrc, `$Target)`r`n" + $openClawProcSrc + "`r`n" + $openClawFindSrc + @'
$c = [ordered]@{ Found = (Find-OpenClaw); Latest = ''; Engines = ''; Error = ''; Node = $null; FreeGB = $null; OtherUser = '' }
if ($c.Found.State -eq 'none') {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $m = Invoke-RestMethod -Uri "https://registry.npmjs.org/openclaw/$Target" -TimeoutSec 20 -UseBasicParsing; $c.Latest = "$($m.version)"; $c.Engines = "$($m.engines.node)"
    } catch { $c.Error = "npm's website can't be reached ($($_.Exception.Message.Trim()))" }
}
if ($c.Found.State -ne 'elsewhere') { $c.Node = & ([scriptblock]::Create($NodeInfoSrc)) $true $c.Engines $true | Select-Object -Last 1 }
try { $c.FreeGB = [math]::Round((New-Object IO.DriveInfo ($env:APPDATA.Substring(0, 1))).AvailableFreeSpace / 1GB, 1) } catch {}
# Started with another account's password at the UAC prompt, everything would end up in that account's profile.
try {
    $e = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe' AND SessionId=$((Get-Process -Id $PID).SessionId)" -ErrorAction Stop)[0]
    if ($e -and "$((Invoke-CimMethod -InputObject $e -MethodName GetOwnerSid).Sid)" -notin '', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { $c.OtherUser = "$((Invoke-CimMethod -InputObject $e -MethodName GetOwner).User)" }
} catch {}
[pscustomobject]$c
'@

# What there is and what comes next. $Now: Config, Task, Up, Watchdog. State of a step: done, next, later or stop.
function Get-InstallSteps($Check, $Now) {
    $f = $Check.Found; $n = $Check.Node; $here = $f.State -eq 'here'
    $r = [pscustomobject]@{ Steps = @(); Do = ''; Button = ''; Stop = ''; Node = $null }
    $which = "OpenClaw$(if ($here -and $f.Version) { " $($f.Version)" } elseif ($Check.Latest) { " $($Check.Latest)" })"
    $new = @(@($n.Candidates) | Where-Object { $_.Fits })[0]
    $folder = $(if ($n.Version -and $n.NodeDir) { Split-Path $n.NodeDir } else { "$env:LOCALAPPDATA\Programs\nodejs" })
    $nodeOk = $false; $nodeText = 'What OpenClaw runs on.'; $nodeStop = ''
    if (-not $n) { }
    elseif ($n.Version -and $n.Fits -and $n.PathNode) { $nodeOk = $true; $r.Node = @{ Do = 'use'; Dir = $n.NodeDir }; $nodeText = "Node.js $($n.Version) is here$(if ($n.Engines) { ', and OpenClaw works with it' })." }
    elseif ($n.Version -and $n.Fits -and $n.HasNpm) { $r.Node = @{ Do = 'path'; Dir = $n.NodeDir }; $nodeText = "Node.js $($n.Version) is in $($n.NodeDir), but that folder isn't on your PATH. It's added there." }
    elseif ($n.Version -and $n.Manager) {
        $nodeText = "Node.js $($n.Version) doesn't fit OpenClaw, which needs $($n.Engines). It's looked after by $($n.Kind), so it has to be updated with that: $($n.Manager -f $(if ($new) { $new.Version } else { 'lts' }))"
        $nodeStop = "First update Node.js with $($n.Kind), then click Check Again."
    }
    elseif (-not $new) { $nodeText = 'OpenClaw runs on Node.js, which this PC doesn''t have in a version that fits.'; $nodeStop = "nodejs.org can't be reached to get it. Check the internet connection, then click Check Again." }
    elseif ($n.Version -and $n.Kind -eq 'msi') { $r.Node = @{ Do = 'msi'; Dir = $n.NodeDir; Version = $new.Version; Arch = $n.Arch }; $nodeText = "Node.js $($n.Version) doesn't fit OpenClaw, which needs $($n.Engines). It's updated to $($new.Version) with the installer from nodejs.org." }
    else {
        $r.Node = @{ Do = 'install'; Dir = $folder; Version = $new.Version; Arch = $n.Arch }
        $nodeText = $(if ($n.Version) { "Node.js $($n.Version) doesn't fit OpenClaw, which needs $($n.Engines). $($new.Version) goes next to it and is used instead; the old folder stays." }
                      else { "OpenClaw runs on it. Node.js $($new.Version) comes from nodejs.org (about 35 MB, its checksum is compared) and goes in $folder." })
    }
    $setUp = $Now.Config -or $Now.Task -or $Now.Up
    $gw = $(if ($Now.Up -and $Now.Task) { "It's running, and starts with Windows." }
            elseif ($Now.Up) { "It's running, but without a background task: only until its window is closed or the PC restarts." }
            elseif ($Now.Task) { "Its background task is there, but the gateway isn't answering. Just started, it can take several minutes." }
            else { "The part of OpenClaw that does the work. It runs as a background task that starts with Windows; OpenClaw's setup makes it." })
    $all = @(
        @('Node.js', $nodeOk, $nodeText),
        @('OpenClaw', $here, $(if ($here) { "$which is installed." } else { "$which comes from npm: a few minutes, about 0.6 GB. It's started once to see that it works here, and only then put in place.$(if ($f.Data) { ' The data you have from before stays as it is.' })" })),
        @("OpenClaw's own setup", ($here -and $setUp), $(if ($here -and $setUp) { 'It has been set up.' } elseif ($f.Data) { "There are settings from before, so there's nothing to ask." } else { "It asks which AI to use, how to sign in to it, and what it may do. That happens in OpenClaw's own window: only you can answer that, and this tool doesn't see it." })),
        @("OpenClaw's gateway", ($here -and $Now.Up -and $Now.Task), $gw),
        @('Keep it running', [bool]$Now.Watchdog, $(if ($Now.Watchdog) { 'The watchdog is on. Quick setup in the tray menu has the rest.' } else { "Quick setup: the watchdog that restarts the gateway when it's down, weekly backups, alerts on your phone." })))
    $r.Stop = $(if ($f.State -eq 'elsewhere') { $f.Why } elseif ($Check.OtherUser) { "This tool runs as $env:USERNAME, but $($Check.OtherUser) is signed in to Windows. OpenClaw would be installed for $env:USERNAME. Start the tool from an account that is an administrator itself." }
                elseif (-not $here -and $Check.Error) { "$($Check.Error). Check the internet connection, then click Check Again." } elseif (-not $nodeOk -and $nodeStop) { $nodeStop }
                elseif (-not $here -and $null -ne $Check.FreeGB -and $Check.FreeGB -lt 2) { "Only $($Check.FreeGB) GB is free on drive $($env:APPDATA.Substring(0, 2)). OpenClaw needs about 2 GB while it's being installed." })
    $do = 'install', 'install', 'onboard', $(if ($Now.Task) { 'start' } else { 'gateway' }), 'quick'; $at = -1
    for ($i = 0; $i -lt 5; $i++) {
        $s = $(if ($all[$i][1]) { 'done' } elseif ($r.Stop) { 'stop' } elseif ($at -lt 0) { $at = $i; $r.Do = $do[$i]; 'next' } else { 'later' })
        $r.Steps += [pscustomobject]@{ Title = $all[$i][0]; State = $s; Text = $all[$i][2] }
    }
    $r.Button = switch ($r.Do) {
        'install' { "Install $(@($(if (-not $nodeOk) { 'Node.js' }), $(if (-not $here) { 'OpenClaw' }) | Where-Object { $_ }) -join ' and ')" }
        'onboard' { "Open OpenClaw's Setup" } 'gateway' { 'Set Up the Gateway' } 'start' { 'Start the Gateway' } 'quick' { 'Quick Setup...' } default { '' }
    }
    $r
}

# Steps 1 and 2, run like an upgrade. OpenClaw is installed into a folder of its own first (as for an upgrade) and moved
# into place when it has been seen to start, so a failed or cut-off installation leaves nothing half there.
$installScriptText = "param(`$Version, `$Node)`r`n" + $invokeOpenClawCommandSrc + "`r`n" + $packageSwapSrc + "`r`n" + $nodeFetchSrc + "`r`n" + $openClawFindSrc + @'
# The user's own PATH, as it is written (%VARIABLES% and all).
function Get-UserPath {
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $false)
    try { [pscustomobject]@{ Raw = "$($k.GetValue('Path', '', 'DoNotExpandEnvironmentNames'))"; Kind = $(try { $k.GetValueKind('Path') } catch { 'ExpandString' }) } } finally { $k.Close() }
}
function Set-UserPath($Path) {
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    try { $k.SetValue('Path', $Path.Raw, $Path.Kind) } finally { $k.Close() }
    # Tell Windows (and new programs) PATH changed: setting a user variable broadcasts it.
    [Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', '1', 'User'); [Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', $null, 'User')
}
# Puts a folder on the user's PATH (in the place of $Instead, or $First of all), and on this program's.
function Add-ToPath([string]$Dir, [string]$Instead = '', [switch]$First) {
    $same = { param($a, $b) $b -and [Environment]::ExpandEnvironmentVariables("$a").TrimEnd('\') -ieq $b.TrimEnd('\') }
    $p = Get-UserPath; $parts = @($p.Raw -split ';' | Where-Object { $_ })
    if (-not @($parts | Where-Object { & $same $_ $Dir })) {
        $out = @($parts | ForEach-Object { if (& $same $_ $Instead) { $Dir } else { $_ } })
        if ($out -notcontains $Dir) { $out = $(if ($First) { @($Dir) + $out } else { $out + @($Dir) }) }
        $p.Raw = $out -join ';'; Set-UserPath $p
        Out "  Your PATH has $Dir now (for programs that are started from now on)."
    }
    $mine = @($env:PATH -split ';' | Where-Object { $_ -and -not (& $same $_ $Dir) }); $env:PATH = $(if ($First) { @($Dir) + $mine } else { $mine + @($Dir) }) -join ';'
}
function Out($m) { Write-Output $m }
$ProgressPreference = 'SilentlyContinue'
$paused = Suspend-GatewayWatchdog 'the installation of OpenClaw'
try {
    # --- Node.js
    if ($Node.Do -eq 'msi') { Get-NodeFiles $Node.Version 'msi' $Node.Arch ''; Install-NodeMsi $script:NodeNew; $dir = $Node.Dir }
    elseif ($Node.Do -eq 'install') { Get-NodeFiles $Node.Version 'portable' $Node.Arch $Node.Dir; $dir = Split-Path $script:NodeNew }
    else { $dir = $Node.Dir }
    if ($Node.Do -ne 'use') {
        $old = @(Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object { Split-Path $_.Source })[0]
        Add-ToPath $dir $old -First
        # The PATH of the PC comes before the user's own.
        if ($old -and $old -ine $dir -and @("$([Environment]::GetEnvironmentVariable('Path', 'Machine'))" -split ';' | Where-Object { $_.TrimEnd('\') -ieq $old }).Count) { Out "  Careful: $old is on the PATH of the whole PC, which comes first, so a new terminal still finds the old Node.js. Take that folder off the system PATH, or uninstall that Node.js." }
    }
    $has = "$(& cmd.exe /d /c 'node --version 2>&1' | Select-Object -Last 1)".Trim(); $npm = "$(& cmd.exe /d /c 'npm --version 2>nul' | Select-Object -Last 1)".Trim()
    if ($has -notmatch '^v\d') { throw "Node.js doesn't run: $has" }
    if ($npm -notmatch '^\d') { throw "Node.js $has is here, but npm, which belongs to it, isn't" }
    if ($Node.Version -and $has -ne "v$($Node.Version)") { throw "Node.js $($Node.Version) is in place, but $has still comes first on this PC" }
    Out "Node.js $has, with npm $npm"
    # A Node.js without an installer has npm put programs in its own folder, where the next Node.js update would lose them.
    $prefix = "$(& cmd.exe /d /c 'npm prefix -g 2>nul' | Select-Object -Last 1)".Trim()
    if ($Node.Do -eq 'install' -and $prefix -ieq $dir) {
        $prefix = Join-Path $env:APPDATA 'npm'
        & cmd.exe /d /c "npm config set prefix `"$prefix`" --location=user 2>&1" | ForEach-Object { Out "  $_" }
        Out "  npm puts programs in $prefix from now on, like after Node's own installer."
    }
    if (-not $prefix) { throw "npm doesn't say where it puts programs (npm prefix -g)" }

    # --- OpenClaw
    if ((Find-OpenClaw).State -eq 'here') { Out "OpenClaw is here already." }
    else {
        New-Item -ItemType Directory -Force -Path "$prefix\node_modules" | Out-Null
        $pkg = [pscustomobject]@{ Prefix = $prefix; Dir = "$prefix\node_modules\openclaw"; Version = ''; Next = "$prefix\.openclaw-next" }
        if (Get-PackageVersion $pkg.Dir) { Out "OpenClaw $(Get-PackageVersion $pkg.Dir) is in $prefix already; that folder just isn't on your PATH." }
        else {
            Out "Getting OpenClaw $Version from npm (a few minutes)..."
            $i = Start-PackageInstall $pkg $Version
            while (-not $i.P.WaitForExit(30000) -and ((Get-Date) - $i.Started).TotalMinutes -lt 30) { Out "  npm is still at it, after $(Format-Took ((Get-Date) - $i.Started).TotalSeconds)" }
            $r = Complete-PackageInstall $pkg $i $Version
            if ($r.Error) {
                @($r.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 15) | ForEach-Object { Out "  $_" }
                Remove-Folder $pkg.Next
                throw "$($r.Error)$(if ($r.Output -match 'spawn git|ENOENT.*\bgit\b') { '. It needs Git for Windows for this: install that from git-scm.com, then try again' })"
            }
            Out "  Done in $(Format-Took $r.Sec), and it starts: OpenClaw $($r.Version)"
            if (Test-Path -LiteralPath $pkg.Dir) {
                $aside = "$prefix\.openclaw-incomplete-$(Get-Date -Format 'yyyyMMdd-HHmmss')"; Move-Folder $pkg.Dir $aside
                Out "  An incomplete OpenClaw was there. It's in $aside now, and can be deleted."
            }
            Move-Folder "$($pkg.Next)\node_modules\openclaw" $pkg.Dir; Copy-Launchers $pkg.Next $prefix; Remove-Folder $pkg.Next
        }
        Add-ToPath $prefix
    }
    $v = Invoke-OpenClawCommand '--version' 120
    $said = "$(@($v.Output -split "`r?`n" | Where-Object { $_.Trim() })[0])".Trim()
    if ($said -notmatch '\d+\.\d+\.\d+') { throw "OpenClaw is in place, but 'openclaw --version' says: $said" }
    Out "Installed: $($said -replace '^(?=\d)', 'OpenClaw ')"
    # Windows' own setting for scripts stops openclaw.ps1, which is what PowerShell picks.
    $policy = @('MachinePolicy', 'UserPolicy', 'CurrentUser', 'LocalMachine' | ForEach-Object { "$(Get-ExecutionPolicy -Scope $_)" } | Where-Object { $_ -ne 'Undefined' })[0]
    if ($policy -in $null, 'Restricted', 'AllSigned') { Out "In a PowerShell window, type openclaw.cmd instead of openclaw: Windows doesn't let PowerShell run scripts here. A Command Prompt takes both." }
    Out "__RESULT__:OK"
} catch {
    Out "FAILED: $($_.Exception.Message)"
    Out "__RESULT__:FAIL"
} finally {
    if ($paused) { Resume-GatewayWatchdog }
}
'@

function Start-InstallJob($Check, $Plan) {
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = "Installing OpenClaw..."
    $lblStatus.ForeColor = $colorText
    $script:jobKind = "install"
    Write-RunMarker "==== OpenClaw installation started: $(if ($Check.Found.State -eq 'here') { 'Node.js only' } else { $Check.Latest }), Node.js: $($Plan.Node.Do) $($Plan.Node.Version) ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $installScriptText -ArgumentList @($Check.Latest, $Plan.Node)
    $script:timer.Start()
}
# OpenClaw's own commands, in a window the user sees and answers. It stays open, so that a message can be read.
function Start-OpenClawConsole([string]$Title, [string]$Command) {
    Log "Opened for the user: $Command"
    Start-Process cmd.exe -ArgumentList '/d', '/k', "title $Title & $Command" -WorkingDirectory $env:USERPROFILE
}
function Get-InstallNow {
    [pscustomobject]@{ Config = [bool]((Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.openclaw\openclaw.json')) -or $env:OPENCLAW_CONFIG_PATH -or $env:OPENCLAW_STATE_DIR)
                       Task = [bool](Get-TaskQuick $TaskName); Up = [bool](Test-GatewayPort); Watchdog = ((Get-WatchdogSetupState) -eq 'on') }
}

function Show-InstallOpenClaw {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Install OpenClaw"
    $dlg.Size = New-Object System.Drawing.Size(620, 612)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }
    $gray = [System.Drawing.Color]::DimGray
    $mk = {
        param($type, $x, $y, $w, $h, $text)
        $c = New-Object "System.Windows.Forms.$type"
        $c.Location = New-Object System.Drawing.Point($x, $y); $c.Size = New-Object System.Drawing.Size($w, $h); $c.Text = $text
        $dlg.Controls.Add($c); $c
    }
    $lblHead = & $mk Label 15 12 575 26 "Install OpenClaw"
    $lblHead.Font = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold)
    $lblTop = & $mk Label 15 40 575 36 "Checking what this PC has already..."
    $lblTop.ForeColor = $gray
    $bold = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold); $mark = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold)
    $rows = @(for ($i = 0; $i -lt 5; $i++) {
        $y = 84 + 70 * $i
        $a = & $mk Label 15 $y 26 24 ''; $a.Font = $mark
        $b = & $mk Label 45 ($y + 2) 545 18 ''; $b.Font = $bold
        $c = & $mk Label 45 ($y + 21) 545 48 ''; $c.ForeColor = $gray
        @{ Mark = $a; Title = $b; Text = $c }
    })
    $lblNote = & $mk Label 15 438 575 66 ''
    $lblNote.ForeColor = $gray
    $lnkOther = & $mk LinkLabel 15 506 575 18 "Other ways: OpenClaw's page about Windows (this tool can't look after its Windows Hub app)"
    $btnGo = & $mk Button 15 532 250 30 'Install'
    $btnCheck = & $mk Button 375 532 110 30 'Check Again'
    $btnClose = & $mk Button 495 532 95 30 'Close'
    Set-FlatButtonStyle $btnGo $true; Set-FlatButtonStyle $btnCheck; Set-FlatButtonStyle $btnClose
    $btnGo.Enabled = $false; $btnCheck.Enabled = $false
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnClose
    $lnkOther.Add_LinkClicked({ Start-Process 'https://docs.openclaw.ai/platforms/windows' })

    $st = @{ Run = $null; Check = $null; Plan = $null; Shown = ''; Quiet = [datetime]::MinValue; Then = '' }
    $show = {
        $p = Get-InstallSteps $st.Check (Get-InstallNow); $st.Plan = $p
        $key = (ConvertTo-Json -InputObject $p -Depth 4 -Compress); $btnGo.Enabled = $p.Do -and (Get-Date) -gt $st.Quiet
        if ($key -eq $st.Shown) { return }; $st.Shown = $key
        for ($i = 0; $i -lt 5; $i++) {
            $s = $p.Steps[$i]; $rows[$i].Title.Text = $s.Title; $rows[$i].Text.Text = $s.Text
            $rows[$i].Mark.Text = $(switch ($s.State) { 'done' { [string][char]0x2713 } 'next' { [string][char]0x25BA } default { [string][char]0x25CB } })
            $rows[$i].Mark.ForeColor = $(switch ($s.State) { 'done' { [System.Drawing.Color]::DarkGreen } 'next' { [System.Drawing.Color]::DarkOrange } default { $gray } })
            $rows[$i].Title.ForeColor = $(if ($s.State -in 'done', 'next') { $colorText } else { $gray })
        }
        $lblTop.ForeColor = $(if ($p.Stop) { [System.Drawing.Color]::DarkRed } else { $gray })
        $lblTop.Text = $(if ($p.Stop) { $p.Stop } elseif (-not $p.Do) { "Everything is in place." } elseif ($p.Do -eq 'install') { "What this PC still needs, one step after the other. Nothing is changed before you click." } else { "The program is installed. This window follows along: a step gets its tick as soon as it's done." })
        $lblNote.Text = $(if ($p.Do -eq 'install') { "It all goes in your own profile, and the folders are added to your PATH. npm runs with this tool's administrator rights, as it does for an upgrade. To take OpenClaw off again: npm uninstall -g openclaw" }
                          elseif ($p.Do -in 'onboard', 'gateway') { "It opens in a black window with administrator rights: OpenClaw needs those for a gateway that starts with Windows. Read what it says about security before you agree to anything. Come back here when it's done." } else { '' })
        $btnGo.Text = $(if ($p.Button) { $p.Button } else { 'Nothing left to do' })
    }.GetNewClosure()
    $check = {
        if ($st.Run) { return }
        $btnGo.Enabled = $false; $btnCheck.Enabled = $false; $lblTop.ForeColor = $gray; $lblTop.Text = "Checking what this PC has already..."; $st.Shown = ''
        $st.Run = Start-BackgroundScript -ScriptText $installCheckSrc -ArgumentList @($nodeInfoSrc, $Version)
    }.GetNewClosure()
    $dlgTimer = New-Object System.Windows.Forms.Timer
    $dlgTimer.Interval = 400; $st.Tick = 0
    $dlgTimer.Add_Tick({
      try {
        if ($st.Run) {
            if (-not $st.Run.Async.IsCompleted) { return }
            $run = $st.Run; $st.Run = $null
            try { $run.PS.EndInvoke($run.Async) | Out-Null } catch { Log "INSTALL CHECK ERROR: $($_.Exception.Message)" }
            $st.Check = @($run.Output | Where-Object { $_ -isnot [string] }) | Select-Object -Last 1
            $run.PS.Dispose(); $btnCheck.Enabled = $true
            if (-not $st.Check) { $lblTop.ForeColor = [System.Drawing.Color]::DarkRed; $lblTop.Text = "The check didn't work (see upgrade-gui.log). Click Check Again."; return }
            Log "Install check: OpenClaw $($st.Check.Found.State) $($st.Check.Found.Version), newest $($st.Check.Latest), Node.js $($st.Check.Node.Version) $($st.Check.Node.Kind) fits=$($st.Check.Node.Fits), $($st.Check.FreeGB) GB free $($st.Check.Error)"
            & $show
        } elseif ($st.Check -and ++$st.Tick % 5 -eq 0) { & $show }
      } catch { Log "INSTALL WINDOW ERROR: $($_.Exception.Message)"; $st.Run = $null; $btnCheck.Enabled = $true }
    }.GetNewClosure())
    $btnCheck.Add_Click({ try { & $check } catch { Log "INSTALL CHECK ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    $btnGo.Add_Click({
      try {
        $p = $st.Plan; if (-not $p) { return }
        if ($p.Do -in 'install', 'quick') { $st.Then = $p.Do; $dlg.Close(); return }
        # Not twice by a double click: two setups at once would get in each other's way.
        $st.Quiet = (Get-Date).AddSeconds(15); $btnGo.Enabled = $false
        switch ($p.Do) {
            'onboard' { Start-OpenClawConsole 'OpenClaw setup' 'openclaw onboard --install-daemon' }
            'gateway' { Start-OpenClawConsole 'OpenClaw gateway' 'openclaw gateway install && openclaw gateway start' }
            'start'   { $st.Quiet = (Get-Date).AddMinutes(5); Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop; Log "Install window: gateway task started" }
        }
      } catch { Log "INSTALL CLICK ERROR: $($_.Exception.Message)"; $lblTop.ForeColor = [System.Drawing.Color]::DarkRed; $lblTop.Text = "That didn't work: $($_.Exception.Message)" }
    }.GetNewClosure())
    $dlg.Add_Shown({ try { & $check; $dlgTimer.Start() } catch { Log "INSTALL WINDOW START ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    $dlg.Add_FormClosed({ $dlgTimer.Stop(); $dlgTimer.Dispose() }.GetNewClosure())
    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
    if ($st.Then -eq 'install') { Start-InstallJob $st.Check $st.Plan; return }
    Start-VersionCheck
    if ($st.Then -eq 'quick') { Show-QuickSetup }
}

# ---- Watched OpenClaw issues (v1.15.0) ----------------------------------------------------------
# OpenClaw GitHub issues to keep an eye on, in ~\.openclaw\upgrade-tool-issues.json: by default
# #211588 (plugin loading on the gateway's main thread -- the slow start-ups and stalls) and #170956
# (Windows restarts and updates). The watchdog checks them every 6 hours while the gateway is up and
# notifies when one is closed or reopened, or a release's notes list it or the pull request that
# fixed it (gateway-watchdog.ps1, Update-WatchedIssues). This window lists them, adds and removes
# them, and checks right away (-IssuesOnly). The footer's Issues link turns bold while there's news.
$issuesFile = Join-Path $env:USERPROFILE '.openclaw\upgrade-tool-issues.json'
$defaultWatchedIssues = @(
    @{ number = 211588; note = 'Plugin loading on the gateway main thread: slow start-ups and stalls' },
    @{ number = 170956; note = 'Windows: slow start-up and unreliable restarts and updates' }
)
function Get-WatchedIssues {
    try { if (Test-Path -LiteralPath $issuesFile) { return (Get-Content -LiteralPath $issuesFile -Raw -ErrorAction Stop | ConvertFrom-Json) } }
    catch { Log "Watched issues: can't read the list: $($_.Exception.Message)" }
    $null
}
function Set-IssueProp($i, [string]$name, $value) { $i | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
# Rewrites the list under the watchdog's own mutex, so a watchdog check running at the same moment
# can't overwrite the change. $Change gets the current issues and returns the new list.
function Update-WatchedIssueFile([scriptblock]$Change, [int]$WaitMs = 5000) {
    $m = $null; $owned = $false
    try {
        $m = New-Object System.Threading.Mutex($false, 'Global\OpenClawGatewayWatchdog')
        try { $owned = $m.WaitOne($WaitMs) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { Log "Watched issues: the watchdog is busy, list not saved"; return $false }
        $w = Get-WatchedIssues
        if (-not $w) { $w = [pscustomobject]@{} }
        $cur = @()
        if ($w.PSObject.Properties['issues']) { $cur = @($w.issues | Where-Object { $_ }) }
        $new = @(& $Change $cur)
        $w | Add-Member -NotePropertyName issues -NotePropertyValue $new -Force
        ConvertTo-Json -InputObject $w -Depth 6 | Set-Content -LiteralPath $issuesFile -Encoding UTF8
        $true
    } catch { Log "Watched issues: couldn't save the list: $($_.Exception.Message)"; $false }
    finally { if ($owned) { try { $m.ReleaseMutex() } catch {} }; if ($m) { $m.Dispose() } }
}
# First start of v1.15.0 or later: watch the two issues behind this tool's Windows workarounds.
function Initialize-WatchedIssues {
    if (Test-Path -LiteralPath $issuesFile) { return }
    if (Update-WatchedIssueFile { param($l) foreach ($d in $defaultWatchedIssues) { [pscustomobject]$d } }) {
        Log "Watched issues: now watching #211588 and #170956"
    }
}
function Get-IssueVer([string]$s) { if ($s -match '(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" } }
function Get-InstalledOpenClawVer {
    try { Get-IssueVer "$((Get-Content (Join-Path $env:APPDATA 'npm\node_modules\openclaw\package.json') -Raw -ErrorAction Stop | ConvertFrom-Json).version)" } catch { $null }
}
# Same signature as the watchdog sets as seenStatus on an issue's first check -- keep them in step.
function Get-IssueSig($i) {
    $r = @(@($i.related) | Where-Object { $_ -and "$($_.fixedIn)" } | Sort-Object { [int]$_.number } | ForEach-Object { "#$($_.number)@$($_.fixedIn)" })
    "$($i.state)|$($i.reason)|$($i.fixedIn)|$($i.betaIn)|$($i.mentionIn)$(if ($r.Count) { '|' + ($r -join ',') })"
}
# Fixes that mention a still-open issue and have shipped, newest release first.
function Get-ShippedRelated($i) { @(@($i.related) | Where-Object { $_ -and "$($_.fixedIn)" } | Sort-Object { Get-IssueVer "$($_.fixedIn)" } -Descending) }
# What's new since this window was last opened: new comments, or a change of status or fix.
function Get-IssueNews($i) {
    if ($null -ne $i.comments -and $null -ne $i.seenComments -and [int]$i.comments -gt [int]$i.seenComments) {
        $c = [int]$i.comments - [int]$i.seenComments
        "$c new comment$(if ($c -ne 1) { 's' })"
    }
    if ($i.PSObject.Properties['seenStatus'] -and "$($i.seenStatus)" -and "$($i.seenStatus)" -ne (Get-IssueSig $i)) { 'status changed' }
}
function Get-IssueStatusText($i) {
    if ("$($i.error)") { return $(if ("$($i.error)" -match '404') { 'not found' } else { 'check failed' }) }
    if (-not "$($i.state)") { return 'not checked yet' }
    if ($i.state -eq 'open') { return 'Open' }
    switch ("$($i.reason)") { 'completed' { 'Closed: fixed' } 'merged' { 'Merged' } 'not_planned' { 'Closed: not planned' } 'duplicate' { 'Closed: duplicate' } default { 'Closed' } }
}
function Get-IssueFixText($i, $installed) {
    if ("$($i.fixedIn)") {
        $v = Get-IssueVer "$($i.fixedIn)"
        return "in $($i.fixedIn)" + $(if ($installed -and $v) { if ($installed -ge $v) { ' (you have it)' } else { ' (not installed)' } })
    }
    if ("$($i.betaIn)") { return "beta $($i.betaIn) only" }
    if ($i.state -eq 'closed' -and $i.reason -in 'completed', 'merged') { return 'not released yet' }
    if ($i.state -eq 'open') { $sh = @(Get-ShippedRelated $i); if ($sh.Count) { return "partial, in $($sh[0].fixedIn)" } }
    if ("$($i.mentionIn)") { return "mentioned in $($i.mentionIn)" }
    '-'
}
$fontFooterBold = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
function Update-IssuesLink {
    try {
        $w = Get-WatchedIssues
        $news = @(@($w.issues) | Where-Object { $_ -and @(Get-IssueNews $_).Count })
        $linkIssues.Text = $(if ($news.Count) { "Issues ($($news.Count))" } else { 'Issues' })
        $linkIssues.Font = $(if ($news.Count) { $fontFooterBold } else { $linkAbout.Font })
        $toolTip.SetToolTip($linkIssues, $(if ($news.Count) { "News on $($news.Count) watched OpenClaw issue(s) -- click to see." } else { "OpenClaw GitHub issues you're watching (#211588 and #170956 by default): you're told when one is closed or its fix ships." }))
    } catch { Log "ISSUES LINK ERROR: $($_.Exception.Message)" }
}

$issueCheckSrc = @'
param($Wd)
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Wd`" -IssuesOnly"
$psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
$p = [System.Diagnostics.Process]::Start($psi)
$o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
if (-not $p.WaitForExit(180000)) { try { $p.Kill() } catch {}; [pscustomobject]@{ Out = ''; Err = 'timed out after 3 minutes' }; return }
[pscustomobject]@{ Out = $o.GetAwaiter().GetResult(); Err = $e.GetAwaiter().GetResult() }
'@
# The installed watchdog if it knows -IssuesOnly, else the copy the installer puts next to this tool.
function Get-IssueCheckScript {
    foreach ($p in @((Join-Path $env:USERPROFILE '.openclaw\gateway-watchdog.ps1'), (Join-Path $PSScriptRoot 'gateway-watchdog.ps1'))) {
        try { if ((Test-Path -LiteralPath $p -PathType Leaf) -and (Select-String -LiteralPath $p -Pattern 'IssuesOnly' -SimpleMatch -Quiet)) { return $p } } catch {}
    }
    $null
}

# Asks for an issue number or link (openclaw/openclaw only) and an optional note.
function Read-IssueNumber($Owner) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = "Watch an OpenClaw issue"
    $d.Size = New-Object System.Drawing.Size(470, 215)
    $d.StartPosition = "CenterParent"; $d.FormBorderStyle = "FixedDialog"; $d.MaximizeBox = $false; $d.MinimizeBox = $false
    $d.Font = New-Object System.Drawing.Font("Segoe UI", 9); $d.BackColor = $colorBg
    if ($form.Icon) { $d.Icon = $form.Icon }
    $l1 = New-Object System.Windows.Forms.Label; $l1.Location = New-Object System.Drawing.Point(15, 14); $l1.Size = New-Object System.Drawing.Size(430, 20)
    $l1.Text = "Issue number or link (github.com/openclaw/openclaw/issues/...):"
    $t1 = New-Object System.Windows.Forms.TextBox; $t1.Location = New-Object System.Drawing.Point(15, 36); $t1.Size = New-Object System.Drawing.Size(425, 23)
    $l2 = New-Object System.Windows.Forms.Label; $l2.Location = New-Object System.Drawing.Point(15, 68); $l2.Size = New-Object System.Drawing.Size(430, 20)
    $l2.Text = "Why you're watching it (optional):"
    $t2 = New-Object System.Windows.Forms.TextBox; $t2.Location = New-Object System.Drawing.Point(15, 90); $t2.Size = New-Object System.Drawing.Size(425, 23)
    $err = New-Object System.Windows.Forms.Label; $err.Location = New-Object System.Drawing.Point(15, 124); $err.Size = New-Object System.Drawing.Size(225, 36)
    $err.ForeColor = [System.Drawing.Color]::DarkRed; $err.Font = New-Object System.Drawing.Font("Segoe UI", 8)
    $ok = New-Object System.Windows.Forms.Button; $ok.Location = New-Object System.Drawing.Point(250, 128); $ok.Size = New-Object System.Drawing.Size(90, 28); $ok.Text = "Watch"
    $cancel = New-Object System.Windows.Forms.Button; $cancel.Location = New-Object System.Drawing.Point(350, 128); $cancel.Size = New-Object System.Drawing.Size(90, 28); $cancel.Text = "Cancel"
    $cancel.DialogResult = "Cancel"
    $d.Controls.AddRange(@($l1, $t1, $l2, $t2, $err, $ok, $cancel))
    Set-FlatButtonStyle $ok $true; Set-FlatButtonStyle $cancel
    $d.AcceptButton = $ok; $d.CancelButton = $cancel
    $ok.Add_Click({
        $s = $t1.Text.Trim(); $n = 0
        if ($s -match 'github\.com/([\w.-]+/[\w.-]+)/(?:issues|pull)/(\d+)') {
            if ($Matches[1] -ne 'openclaw/openclaw') { $err.Text = "Only issues in openclaw/openclaw can be watched."; return }
            $n = [int]$Matches[2]
        } elseif ($s -match '^#?(\d{1,9})$') { $n = [int]$Matches[1] }
        if ($n -le 0) { $err.Text = "Type an issue number (like 211588) or paste its link."; return }
        $d.Tag = [pscustomobject]@{ Number = $n; Note = $t2.Text.Trim() }
        $d.DialogResult = "OK"
    }.GetNewClosure())
    $res = $null
    if ($d.ShowDialog($Owner) -eq [System.Windows.Forms.DialogResult]::OK) { $res = $d.Tag }
    $d.Dispose()
    $res
}

function Show-WatchedIssues {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Upgrade Tool for OpenClaw - Watched OpenClaw issues"
    $dlg.Size = New-Object System.Drawing.Size(880, 500)
    $dlg.MinimumSize = New-Object System.Drawing.Size(720, 420)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblTop = New-Object System.Windows.Forms.Label
    $lblTop.Location = New-Object System.Drawing.Point(15, 10)
    $lblTop.Size = New-Object System.Drawing.Size(835, 36)
    $lblTop.Anchor = "Top, Left, Right"
    $lblTop.Text = "OpenClaw issues you're watching on GitHub. The watchdog checks them every 6 hours while the gateway is up and tells you (and Discord, if set up) when one is closed or reopened, or a release ships its fix or part of it. Double-click one to open it."
    $dlg.Controls.Add($lblTop)

    $list = New-Object System.Windows.Forms.ListView
    $list.Location = New-Object System.Drawing.Point(15, 50)
    $list.Size = New-Object System.Drawing.Size(835, 190)
    $list.Anchor = "Top, Left, Right"
    $list.View = "Details"; $list.FullRowSelect = $true; $list.HideSelection = $false; $list.MultiSelect = $false
    foreach ($c in @(@('Issue', 70), @('Title', 325), @('Status', 120), @('Fix', 185), @('Comments', 110))) { [void]$list.Columns.Add($c[0], $c[1]) }
    $dlg.Controls.Add($list)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(15, 248)
    $txt.Size = New-Object System.Drawing.Size(835, 140)
    $txt.Anchor = "Top, Bottom, Left, Right"
    $txt.Multiline = $true; $txt.ReadOnly = $true; $txt.ScrollBars = "Vertical"; $txt.BackColor = [System.Drawing.Color]::White
    $dlg.Controls.Add($txt)

    $mkBtn = {
        param($x, $w, $text)
        $b = New-Object System.Windows.Forms.Button
        $b.Location = New-Object System.Drawing.Point($x, 398); $b.Size = New-Object System.Drawing.Size($w, 30)
        $b.Anchor = "Bottom, Left"; $b.Text = $text
        $dlg.Controls.Add($b); Set-FlatButtonStyle $b
        $b
    }
    $btnAdd = & $mkBtn 15 110 "&Add issue..."
    $btnRemove = & $mkBtn 131 90 "&Remove"
    $btnOpen = & $mkBtn 227 125 "&Open on GitHub"
    $btnCheck = & $mkBtn 358 105 "&Check now"
    $lblState = New-Object System.Windows.Forms.Label
    $lblState.Location = New-Object System.Drawing.Point(473, 404)
    $lblState.Size = New-Object System.Drawing.Size(272, 20)
    $lblState.Anchor = "Bottom, Left, Right"
    $lblState.AutoEllipsis = $true
    $dlg.Controls.Add($lblState)
    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Location = New-Object System.Drawing.Point(755, 398); $btnClose.Size = New-Object System.Drawing.Size(95, 30)
    $btnClose.Anchor = "Bottom, Right"; $btnClose.Text = "Close"; $btnClose.DialogResult = "Cancel"
    $dlg.Controls.Add($btnClose); Set-FlatButtonStyle $btnClose
    $dlg.CancelButton = $btnClose

    $st = @{ Run = $null; Data = $null; Started = $null; Events = @{}; Checked = $false }
    $fill = {
        $w = Get-WatchedIssues
        $st.Data = $w
        $sel = $(if ($list.SelectedItems.Count) { [int]$list.SelectedItems[0].Tag.number } else { 0 })
        $inst = Get-InstalledOpenClawVer
        $list.BeginUpdate(); $list.Items.Clear()
        foreach ($i in @(@($w.issues) | Where-Object { $_ })) {
            $news = @(Get-IssueNews $i)
            $com = ''
            if ($null -ne $i.comments) {
                $com = "$($i.comments)"
                if ($null -ne $i.seenComments -and [int]$i.comments -gt [int]$i.seenComments) { $com += " (+$([int]$i.comments - [int]$i.seenComments) new)" }
            }
            $it = New-Object System.Windows.Forms.ListViewItem("#$($i.number)")
            [void]$it.SubItems.Add($(if ("$($i.title)") { "$($i.title)" } elseif ("$($i.note)") { "$($i.note)" } else { '(not checked yet)' }))
            [void]$it.SubItems.Add((Get-IssueStatusText $i))
            [void]$it.SubItems.Add((Get-IssueFixText $i $inst))
            [void]$it.SubItems.Add($com)
            $it.Tag = $i
            if ($news.Count -or $st.Events.ContainsKey([int]$i.number)) { $it.Font = New-Object System.Drawing.Font($list.Font, [System.Drawing.FontStyle]::Bold) }
            if ("$($i.error)") { $it.ForeColor = [System.Drawing.Color]::DarkRed }
            elseif ("$($i.fixedIn)") { $it.ForeColor = [System.Drawing.Color]::DarkGreen }
            elseif ($i.state -eq 'closed') { $it.ForeColor = [System.Drawing.Color]::DimGray }
            [void]$list.Items.Add($it)
            if ($sel -and [int]$i.number -eq $sel) { $it.Selected = $true }
        }
        $list.EndUpdate()
        if ($list.Items.Count -and -not $list.SelectedItems.Count) { $list.Items[0].Selected = $true }
        if (-not $list.Items.Count) { $txt.Text = "No issues watched. Add one with Add issue... (a number like 211588, or a github.com/openclaw/openclaw/issues/... link)."; $btnRemove.Enabled = $false; $btnOpen.Enabled = $false }
        if (-not $st.Run) {
            $lc = ''
            if ($w -and $w.PSObject.Properties['lastCheck'] -and $w.lastCheck) { try { $lc = ([datetime]$w.lastCheck).ToString('MMM d, h:mm tt') } catch {} }
            $lblState.ForeColor = [System.Drawing.Color]::DimGray
            if (-not $st.Checked) { $lblState.Text = $(if ($lc) { "Last checked $lc." } else { "Not checked yet -- click Check now." }) }
        }
    }.GetNewClosure()
    $show = {
        if (-not $list.SelectedItems.Count) { $btnRemove.Enabled = $false; $btnOpen.Enabled = $false; return }
        $btnRemove.Enabled = -not $st.Run; $btnOpen.Enabled = $true
        $i = $list.SelectedItems[0].Tag
        $inst = Get-InstalledOpenClawVer
        $L = New-Object System.Collections.Generic.List[string]
        $L.Add("#$($i.number)   $(Get-IssueStatusText $i)$(if ($null -ne $i.comments) { "   $($i.comments) comment$(if ([int]$i.comments -ne 1) { 's' })" })")
        if ("$($i.title)") { $L.Add("$($i.title)") }
        $L.Add($(if ("$($i.url)") { "$($i.url)" } else { "https://github.com/openclaw/openclaw/issues/$($i.number)" }))
        if ("$($i.note)") { $L.Add("Why it's watched: $($i.note)") }
        if ($st.Events.ContainsKey([int]$i.number)) { $L.Add("Just found: $($st.Events[[int]$i.number])") }
        else { $news = @(Get-IssueNews $i); if ($news.Count) { $L.Add("New since you last looked: $($news -join ', ')") } }
        $L.Add('')
        $q = { param($t) if ("$t") { " Release notes: `"$t`"" } else { '' } }
        if ("$($i.fixedIn)") {
            $v = Get-IssueVer "$($i.fixedIn)"
            $have = $(if ($inst -and $v) { if ($inst -ge $v) { " You have it ($inst)." } else { " You have $inst; upgrade to get it." } } else { '' })
            $L.Add("Fixed in OpenClaw $($i.fixedIn).$have$(& $q $i.fixQuote)")
        } elseif ("$($i.betaIn)") { $L.Add("The fix is in the beta $($i.betaIn), not in a stable release yet. You'll be told when a stable release has it.") }
        elseif ($i.state -eq 'closed' -and $i.reason -in 'completed', 'merged') { $L.Add("Closed as fixed, but the fix isn't in a release yet. You'll be told when it is.") }
        elseif ($i.state -eq 'closed') { $L.Add("Closed without a fix ($((Get-IssueStatusText $i) -replace '^Closed: ', '')). Remove it if you don't need it any more.") }
        elseif ($i.state -eq 'open' -and @(@($i.related) | Where-Object { $_ }).Count) { $L.Add("Not fully fixed yet: it's still open, but part of it may be. You'll be told when it's closed, or another related fix ships.") }
        elseif ("$($i.mentionIn)") { $L.Add("Still open, but the notes for OpenClaw $($i.mentionIn) mention it.$(& $q $i.mentionQuote)") }
        elseif ($i.state -eq 'open') { $L.Add("No fix yet. You'll be told when it's closed, or a release's notes mention it.") }
        if ($i.state -eq 'open') {
            $rel = @(@($i.related) | Where-Object { $_ })
            if ($rel.Count) {
                $L.Add("Related fixes merged so far:")
                foreach ($r in (@(Get-ShippedRelated $i) + @($rel | Where-Object { -not "$($_.fixedIn)" } | Sort-Object { [int]$_.number } -Descending))) {
                    $v = Get-IssueVer "$($r.fixedIn)"
                    $where = $(if ($v) { "in OpenClaw $($r.fixedIn)$(if ($inst) { if ($inst -ge $v) { ' (you have it)' } else { ' (not installed)' } })" } elseif ("$($r.betaIn)") { "in the beta $($r.betaIn) only" } else { "merged $(try { ([datetime]$r.merged).ToString('MMM d') } catch { '' })" })
                    $L.Add("   #$($r.number)  $($where): $($r.title)")
                }
            }
        }
        if (@($i.fixRefs | Where-Object { $_ }).Count) { $L.Add("Release notes are searched for what closed it: $(@($i.fixRefs) -join ', ')") }
        if ("$($i.error)") { $L.Add("The last check failed: $($i.error)") }
        $times = @()
        if ("$($i.updated)") { try { $times += "last activity on GitHub $(([datetime]$i.updated).ToString('MMM d, h:mm tt'))" } catch {} }
        if ("$($i.checked)") { try { $times += "checked $(([datetime]$i.checked).ToString('MMM d, h:mm tt'))" } catch {} }
        if ($times.Count) { $L.Add(($times -join '; ').Substring(0, 1).ToUpper() + ($times -join '; ').Substring(1) + '.') }
        $txt.Text = $L -join "`r`n"
    }.GetNewClosure()
    $list.Add_SelectedIndexChanged($show)
    $openSel = { if ($list.SelectedItems.Count) { $i = $list.SelectedItems[0].Tag; Start-Process $(if ("$($i.url)") { "$($i.url)" } else { "https://github.com/openclaw/openclaw/issues/$([int]$i.number)" }) } }.GetNewClosure()
    $list.Add_DoubleClick($openSel)
    $btnOpen.Add_Click($openSel)

    $dlgTimer = New-Object System.Windows.Forms.Timer
    $dlgTimer.Interval = 300
    $startCheck = {
        if ($st.Run) { return }
        $wd = Get-IssueCheckScript
        if (-not $wd) { $lblState.ForeColor = [System.Drawing.Color]::DarkRed; $lblState.Text = "Can't check: the watchdog script isn't installed."; return }
        $st.Run = Start-BackgroundScript -ScriptText $issueCheckSrc -ArgumentList @($wd)
        $st.Started = Get-Date
        $lblState.ForeColor = $colorText; $lblState.Text = "Checking GitHub..."
        foreach ($b in @($btnCheck, $btnAdd, $btnRemove)) { $b.Enabled = $false }
        $dlgTimer.Start()
    }.GetNewClosure()
    $dlgTimer.Add_Tick({
        try {
            $r = $st.Run
            if (-not $r) { $dlgTimer.Stop(); return }
            if (-not $r.Async.IsCompleted) { $lblState.Text = "Checking GitHub... $([int]((Get-Date) - $st.Started).TotalSeconds)s"; return }
            $dlgTimer.Stop()
            $res = @($r.Output) | Select-Object -Last 1
            try { $r.PS.EndInvoke($r.Async) | Out-Null } catch {}
            $r.PS.Dispose(); $st.Run = $null; $st.Checked = $true
            $btnCheck.Enabled = $true; $btnAdd.Enabled = $true
            $line = "$(@("$($res.Out)" -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1)"
            if ($line -match '^\{') {
                $j = $line | ConvertFrom-Json
                $evs = @($j.events | Where-Object { $_ })
                foreach ($ev in $evs) { $st.Events[[int]$ev.Number] = "$($ev.Text)"; Log "Watched issues: #$($ev.Number) $($ev.Text)" }
                $lblState.ForeColor = $(if ($evs.Count) { [System.Drawing.Color]::DarkGreen } else { [System.Drawing.Color]::DimGray })
                $lblState.Text = $(if ($evs.Count) { "Checked just now: $($evs.Count) change$(if ($evs.Count -ne 1) { 's' }), shown in bold." } else { "Checked just now: nothing new." })
            } else {
                $msg = $(if ($line -match '^ERROR: (.+)') { $Matches[1] } elseif ("$($res.Err)".Trim()) { "Check failed: $(@("$($res.Err)".Trim() -split "`r?`n")[0])" } else { "Check failed (no answer)." })
                Log "Watched issues: check failed: $msg"
                $lblState.ForeColor = [System.Drawing.Color]::DarkRed; $lblState.Text = $msg
            }
            & $fill; & $show
        } catch { $dlgTimer.Stop(); Log "ISSUE CHECK ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $btnCheck.Add_Click($startCheck)

    $btnAdd.Add_Click({
        try {
            $n = Read-IssueNumber $dlg
            if (-not $n) { return }
            if (@(@($st.Data.issues) | Where-Object { $_ -and [int]$_.number -eq $n.Number }).Count) {
                [void][System.Windows.Forms.MessageBox]::Show($dlg, "You're already watching #$($n.Number).", "Watched issues", "OK", "Information"); return
            }
            $num = $n.Number; $note = $n.Note
            if (-not (Update-WatchedIssueFile ({ param($l) @($l) + @([pscustomobject]@{ number = $num; note = $note }) }.GetNewClosure()))) {
                [void][System.Windows.Forms.MessageBox]::Show($dlg, "Couldn't save the list (the watchdog may be busy). Try again in a minute.", "Watched issues", "OK", "Warning"); return
            }
            Log "Watched issues: added #$num"
            & $fill
            foreach ($it in $list.Items) { if ([int]$it.Tag.number -eq $num) { $it.Selected = $true; $it.EnsureVisible() } }
            & $startCheck
        } catch { Log "ISSUE ADD ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $btnRemove.Add_Click({
        try {
            if (-not $list.SelectedItems.Count) { return }
            $num = [int]$list.SelectedItems[0].Tag.number
            if (-not (Update-WatchedIssueFile ({ param($l) @($l | Where-Object { [int]$_.number -ne $num }) }.GetNewClosure()))) {
                [void][System.Windows.Forms.MessageBox]::Show($dlg, "Couldn't save the list (the watchdog may be busy). Try again in a minute.", "Watched issues", "OK", "Warning"); return
            }
            Log "Watched issues: removed #$num"
            $st.Events.Remove($num)
            & $fill; & $show
        } catch { Log "ISSUE REMOVE ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    # Closing counts as having looked: new comments and status changes stop being "new".
    $dlg.Add_FormClosed({
        try {
            $dlgTimer.Stop()
            $w = Get-WatchedIssues
            $pending = @(@($w.issues) | Where-Object { $_ -and ("$($_.checked)" -and (@(Get-IssueNews $_).Count -or -not $_.PSObject.Properties['seenStatus'])) })
            if ($pending.Count) {
                [void](Update-WatchedIssueFile {
                    param($l)
                    foreach ($i in $l) {
                        if ("$($i.checked)") {
                            if ($null -ne $i.comments) { Set-IssueProp $i 'seenComments' ([int]$i.comments) }
                            Set-IssueProp $i 'seenStatus' (Get-IssueSig $i)
                        }
                        $i
                    }
                } 2000)
            }
            Update-IssuesLink
        } catch { Log "ISSUES CLOSE ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    & $fill
    & $show
    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}

# ---- Quick setup (v1.15.0) ----------------------------------------------------------------------
# Shown once on the very first launch (instead of going straight into the tour), and from the tray
# menu: the choices that matter most on one page. Nothing changes until Apply; all of it is also in
# Settings.
$watchdogTaskName = "OpenClaw Gateway Watchdog"
# The installer also puts the watchdog's files next to this script, so a watchdog that was skipped
# at install time (or whose task never got registered) can be set up from here.
function Get-WatchdogSourceDir {
    foreach ($f in 'gateway-watchdog.ps1', 'install-watchdog-task.ps1') { if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $f))) { return $null } }
    $PSScriptRoot
}
# 'on', 'off' (task turned off), 'missing' (can be installed from here) or 'unavailable'.
function Get-WatchdogSetupState {
    $t = Get-TaskQuick $watchdogTaskName
    if ($t) { return $(if ($t.State -eq 'Disabled') { 'off' } else { 'on' }) }
    $(if (Get-WatchdogSourceDir) { 'missing' } else { 'unavailable' })
}
# A watchdog task from before v1.17.1 starts through a VBScript launcher, with a 3-day time limit. It's
# switched to starting PowerShell directly, with a 10-minute one; its schedule, account and on/off
# state stay. Same action as install-watchdog-task.ps1 -- keep the two in step.
function Update-WatchdogTaskAction {
    try {
        $q = Get-TaskQuick $watchdogTaskName
        if (-not $q -or $q.Execute -notmatch 'wscript') { return }
        $t = Get-ScheduledTask -TaskName $watchdogTaskName -ErrorAction Stop
        if ("$($t.Actions[0].Execute)" -notmatch 'wscript' -or "$($t.Actions[0].Arguments)" -notmatch '^\s*"?([^"]+\\gateway-watchdog)\.vbs"?\s*$') { return }
        $ps1 = "$($Matches[1]).ps1"
        if (-not (Test-Path -LiteralPath $ps1)) { return }
        $sys = "$env:SystemRoot\System32"
        $a = New-ScheduledTaskAction -Execute "$sys\conhost.exe" -Argument "--headless `"$sys\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ps1`""
        $t.Settings.ExecutionTimeLimit = 'PT10M'
        Set-ScheduledTask -TaskName $watchdogTaskName -Action $a -Settings $t.Settings -ErrorAction Stop | Out-Null
        Log "Watchdog task: now starts PowerShell directly instead of through VBScript"
    } catch { Log "Watchdog task: not switched from VBScript: $($_.Exception.Message)" }
}
# Copies the watchdog into ~\.openclaw (unless it's already there) and registers its task with the
# installer's own script.
function Install-GatewayWatchdog {
    $src = Get-WatchdogSourceDir
    if (-not $src) { throw "the watchdog's files aren't next to this tool" }
    $dst = Join-Path $env:USERPROFILE '.openclaw'
    if (-not (Test-Path -LiteralPath $dst)) { New-Item -ItemType Directory -Path $dst -Force | Out-Null }
    foreach ($f in 'gateway-watchdog.ps1', 'openclaw-backup.ps1') {
        $s = Join-Path $src $f; $d = Join-Path $dst $f
        if ((Test-Path -LiteralPath $s) -and -not (Test-Path -LiteralPath $d)) { Copy-Item -LiteralPath $s -Destination $d -ErrorAction Stop }
    }
    $p = Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $src 'install-watchdog-task.ps1')`"",
        '-WatchdogPath', "`"$(Join-Path $dst 'gateway-watchdog.ps1')`"" -WindowStyle Hidden -Wait -PassThru
    if ($p.ExitCode -ne 0 -or (Get-WatchdogSetupState) -ne 'on') { throw "registering its scheduled task failed (exit code $($p.ExitCode))" }
    Log "Setup: watchdog installed in $dst"
}

function Show-QuickSetup {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Upgrade Tool for OpenClaw - Quick setup"
    $dlg.Size = New-Object System.Drawing.Size(620, 718)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }
    $gray = [System.Drawing.Color]::DimGray
    $small = New-Object System.Drawing.Font("Segoe UI", 8)
    $mk = {
        param($type, $parent, $x, $y, $w, $h, $text)
        $c = New-Object "System.Windows.Forms.$type"
        $c.Location = New-Object System.Drawing.Point($x, $y)
        $c.Size = New-Object System.Drawing.Size($w, $h)
        if ($null -ne $text) { $c.Text = $text }
        $parent.Controls.Add($c)
        $c
    }
    $lblHead = & $mk Label $dlg 15 12 575 26 "Welcome to the Unofficial Upgrade Tool for OpenClaw"
    $lblHead.Font = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold)
    $lblSub = & $mk Label $dlg 15 40 575 34 "A few choices to get the most out of it. Nothing changes until you click Apply, and all of it can be changed later in Settings (or here again: tray menu > Quick setup)."
    $lblSub.ForeColor = $gray

    # Your OpenClaw
    $g0 = & $mk GroupBox $dlg 12 78 580 70 "Your OpenClaw"
    $gwTaskOk = $false
    $gwTaskOk = [bool](Get-TaskQuick $TaskName)
    $ok = [string][char]0x2713
    $l01 = & $mk Label $g0 12 20 555 20 $(if ($gwTaskOk) { "$ok  Gateway task '$TaskName' found" } else { "!  No '$TaskName' task yet: $(if ($script:openClawMissing) { 'Install OpenClaw' } else { 'Diagnose && Fix' }) in the main window sets that up" })
    $l01.ForeColor = $(if ($gwTaskOk) { [System.Drawing.Color]::DarkGreen } else { [System.Drawing.Color]::DarkOrange })
    $l02 = & $mk Label $g0 12 42 555 20 $(if ($script:gatewayUp) { "$ok  Gateway answering on port 18789" } else { "!  Gateway not answering right now (it may still be starting)" })
    $l02.ForeColor = $(if ($script:gatewayUp) { [System.Drawing.Color]::DarkGreen } else { [System.Drawing.Color]::DarkOrange })

    # Keep it running
    $wdState = Get-WatchdogSetupState
    $g1 = & $mk GroupBox $dlg 12 154 580 200 "Keep it running"
    $chkWd = & $mk CheckBox $g1 12 20 555 22 "Gateway watchdog: checks every 5 minutes, restarts the gateway if it's down, and says why"
    $lblWd = & $mk Label $g1 30 42 535 16 ''
    $lblWd.ForeColor = $gray; $lblWd.Font = $small
    switch ($wdState) {
        'on'      { $chkWd.Checked = $true; $chkWd.Enabled = $false; $lblWd.Text = "Installed and on." }
        'off'     { $chkWd.Checked = $true; $lblWd.Text = "Installed but turned off -- leave this ticked to turn it back on." }
        'missing' { $chkWd.Checked = $true; $lblWd.Text = "Not installed -- leave this ticked to install it (in your .openclaw folder)." }
        default   { $chkWd.Checked = $false; $chkWd.Enabled = $false; $lblWd.Text = "Not installed, and its files aren't next to this tool: reinstall the tool with the watchdog option." }
    }
    $chkStart = & $mk CheckBox $g1 12 62 555 22 "Start with Windows, hidden in the tray (no UAC prompt at logon)"
    $chkStart.Checked = $true
    $chkNotify = & $mk CheckBox $g1 12 86 555 22 "Notify me about new OpenClaw and tool versions"
    $chkNotify.Checked = $script:updateNotify
    $chkAuto = & $mk CheckBox $g1 12 110 262 22 "Install new OpenClaw releases overnight at"
    $cmbHour = & $mk ComboBox $g1 278 109 80 22 $null
    $cmbHour.DropDownStyle = "DropDownList"
    for ($h = 0; $h -lt 24; $h++) { [void]$cmbHour.Items.Add((Get-Date -Hour $h -Minute 0).ToString('h tt')) }
    $cmbHour.SelectedIndex = [int]$script:cfg.autoUpgradeHour
    $chkAuto.Checked = [bool]$script:cfg.autoUpgrade
    $lblAuto = & $mk Label $g1 365 113 205 30 "after a day's wait and the pre-flight check; rolls back if unhealthy"
    $lblAuto.ForeColor = $gray; $lblAuto.Font = $small
    $bkCfg = Get-BackupSettings
    $chkBackup = & $mk CheckBox $g1 12 144 555 22 "Back up OpenClaw every week, and test that each backup can be restored"
    $chkBackup.Enabled = [bool](Get-BackupScript) -and -not $bkCfg.enabled
    $chkBackup.Checked = [bool](Get-BackupScript)
    $speed = Get-GatewaySpeedState $TaskName
    $chkSpeed = & $mk CheckBox $g1 12 168 555 22 $(if ($speed.Kept) { "Full speed for the gateway (already on)" } else { "Let the gateway run at full speed, so background work doesn't freeze it (no restart)" })
    $chkSpeed.Enabled = $gwTaskOk -and -not $speed.Kept
    $chkSpeed.Checked = $gwTaskOk
    $toolTip.SetToolTip($chkSpeed, "Normal priority, on any of the processor's cores. Windows treats it as a background program otherwise: below-normal priority$(if ($speed.SlowCores) { ", and it can be kept on the $($speed.SlowCores) slow cores" }).`nThis changes the '$TaskName' task and the running gateway, and the watchdog keeps it that way.")
    $toolTip.SetToolTip($chkBackup, "Mondays at 4 AM, keeping the last 8, in $backupDir. The Backups window can add a second copy on another drive.")
    $toolTip.SetToolTip($chkStart, "Needed for overnight upgrades and the weekly report, which run inside the tool.")

    # Phone alerts
    $alertCfg = Get-AlertConfig
    $g2 = & $mk GroupBox $dlg 12 360 580 92 "Phone alerts (optional)"
    $lblHook = & $mk Label $g2 12 25 138 20 "Discord webhook URL:"
    $txtHook = & $mk TextBox $g2 152 22 283 22 $null
    $txtHook.UseSystemPasswordChar = $true
    $btnTest = & $mk Button $g2 445 20 120 26 "Send test"
    Set-FlatButtonStyle $btnTest
    $lnkHow = & $mk LinkLabel $g2 152 52 95 18 "How to get one"
    $lblTest = & $mk Label $g2 252 52 318 34 $(if ($alertCfg.Webhook) { "A webhook is already saved; paste a new one only to replace it." } else { "Gateway down, back up and fixed alerts on your phone, even when this tool isn't running." })
    $lblTest.ForeColor = $gray; $lblTest.Font = $small

    # OpenClaw's own fixes
    $w0 = Get-WatchedIssues
    $watchingDefaults = (-not $w0) -or (@(@($w0.issues) | Where-Object { $_ -and [int]$_.number -in 211588, 170956 }).Count -gt 0)
    $g3 = & $mk GroupBox $dlg 12 458 580 66 "OpenClaw's own fixes"
    $chkIssues = & $mk CheckBox $g3 12 18 555 42 "Watch #211588 (slow plugin loading) and #170956 (Windows restarts and updates) on GitHub, and tell me when they're closed or a release fixes them"
    $chkIssues.Checked = $watchingDefaults

    # Then
    $g4 = & $mk GroupBox $dlg 12 530 580 74 "Then"
    $chkDiag = & $mk CheckBox $g4 12 20 555 22 "Check for known problems (Diagnose && Fix: about 15 seconds; it asks before fixing anything)"
    $chkDiag.Checked = $true
    $chkTour = & $mk CheckBox $g4 12 44 555 22 "Show me around the main window (a short tour)"
    $chkTour.Checked = $true

    $btnApply = & $mk Button $dlg 392 620 95 30 "Apply"
    $btnSkip = & $mk Button $dlg 497 620 95 30 "Skip for now"
    Set-FlatButtonStyle $btnApply $true; Set-FlatButtonStyle $btnSkip
    $btnSkip.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnSkip

    $hookPattern = '^https://(ptb\.|canary\.)?discord(app)?\.com/api/webhooks/\d+/[\w-]+'
    $lnkHow.Add_Click({ Start-Process 'https://support.discord.com/hc/en-us/articles/228383668-Intro-to-Webhooks' })
    $btnTest.Add_Click({
        try {
            $url = $txtHook.Text.Trim()
            if (-not $url) { $lblTest.ForeColor = [System.Drawing.Color]::DarkRed; $lblTest.Text = "Paste a webhook URL first."; return }
            if ($url -notmatch $hookPattern) { $lblTest.ForeColor = [System.Drawing.Color]::DarkRed; $lblTest.Text = "That isn't a Discord webhook URL."; return }
            $lblTest.ForeColor = $colorText; $lblTest.Text = "Sending..."; $dlg.Cursor = 'WaitCursor'; $dlg.Refresh()
            $res = Send-AlertNow '' 'Test from the Unofficial Upgrade Tool for OpenClaw' 'Phone alerts are set up. Gateway down / back up / auto-fix messages will arrive here.' $url
            $dlg.Cursor = 'Default'
            if ($res -eq 'sent') { $lblTest.ForeColor = [System.Drawing.Color]::Green; $lblTest.Text = "Sent -- check Discord." }
            else { $lblTest.ForeColor = [System.Drawing.Color]::DarkRed; $lblTest.Text = $res }
        } catch { $dlg.Cursor = 'Default'; $lblTest.Text = "failed: $($_.Exception.Message)" }
    }.GetNewClosure())
    $btnApply.Add_Click({
        $url = $txtHook.Text.Trim()
        if ($url -and $url -notmatch $hookPattern) {
            [void][System.Windows.Forms.MessageBox]::Show($dlg, "That doesn't look like a Discord webhook URL (https://discord.com/api/webhooks/...). Clear it to skip phone alerts.", "Quick setup", "OK", "Warning")
            return
        }
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
    }.GetNewClosure())

    Limit-ToScreen $dlg
    $result = $dlg.ShowDialog($form)
    $applied = ($result -eq [System.Windows.Forms.DialogResult]::OK)
    $done = New-Object System.Collections.Generic.List[string]
    $failed = New-Object System.Collections.Generic.List[string]
    if ($applied) {
        if ($chkWd.Enabled -and $chkWd.Checked) {
            try {
                if ($wdState -eq 'off') { Enable-ScheduledTask -TaskName $watchdogTaskName -ErrorAction Stop | Out-Null; $done.Add('watchdog turned on') }
                elseif ($wdState -eq 'missing') { Install-GatewayWatchdog; $done.Add('watchdog installed') }
            } catch { $failed.Add("Gateway watchdog: $($_.Exception.Message)") }
        }
        if ($chkSpeed.Enabled -and $chkSpeed.Checked) {
            try { [void](Set-GatewaySpeed 'Full'); $done.Add('full speed for the gateway') } catch { $failed.Add("Full speed for the gateway: $($_.Exception.Message)") }
        }
        try {
            if ($chkStart.Checked -ne (Get-StartupTaskEnabled)) { Set-StartupTask $chkStart.Checked; $done.Add("start with Windows $(if ($chkStart.Checked) { 'on' } else { 'off' })") }
        } catch { $failed.Add("Start with Windows: $($_.Exception.Message)") }
        if ($chkStart.Checked) { $script:trayMode = $true; $notifyIcon.Visible = $true }
        $script:updateNotify = $chkNotify.Checked
        $script:cfg.autoUpgrade = $chkAuto.Checked
        $script:cfg.autoUpgradeHour = $cmbHour.SelectedIndex
        if ($chkAuto.Checked) { $done.Add("overnight upgrades at $($cmbHour.SelectedItem)") }
        if ($txtHook.Text.Trim()) {
            try { Save-AlertConfig (Protect-Webhook $txtHook.Text.Trim()) $alertCfg.Events; $done.Add('phone alerts') }
            catch { $failed.Add("Phone alerts: $($_.Exception.Message)") }
        }
        if ($chkBackup.Enabled -and $chkBackup.Checked) {
            try { $bkCfg.enabled = $true; Save-BackupSettings $bkCfg; $done.Add('weekly backups') } catch { $failed.Add("Weekly backups: $($_.Exception.Message)") }
        }
        $want = $chkIssues.Checked
        $saved = Update-WatchedIssueFile ({
            param($l)
            $others = @($l | Where-Object { [int]$_.number -notin 211588, 170956 })
            if (-not $want) { return $others }
            $have = @($l | Where-Object { [int]$_.number -in 211588, 170956 })
            $haveNums = @($have | ForEach-Object { [int]$_.number })
            @($have) + @($defaultWatchedIssues | Where-Object { $_.number -notin $haveNums } | ForEach-Object { [pscustomobject]$_ }) + $others
        }.GetNewClosure())
        if (-not $saved) { $failed.Add("Watched issues: couldn't save the list (try again from the Issues link)") }
        elseif ($want -ne $watchingDefaults) { $done.Add("$(if ($want) { 'watching' } else { 'not watching' }) #211588 and #170956") }
        Log "Quick setup applied: $(if ($done.Count) { $done -join ', ' } else { 'nothing to change' })$(if ($failed.Count) { "; FAILED: $($failed -join '; ')" })"
    } else { Log "Quick setup: skipped" }
    $script:tourShownBefore = $true
    Save-Prefs
    $dlg.Dispose()
    Update-WatchdogButton
    Update-IssuesLink
    if ($failed.Count) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "Some of the setup didn't work:`n`n$($failed -join "`n")`n`nThe rest is done.", "Quick setup", "OK", "Warning")
    }
    if ($applied -and $chkDiag.Checked) { try { Show-DiagnoseDialog } catch { Log "SETUP DIAGNOSE ERROR: $($_.Exception.Message)" } }
    if ($applied -and $chkTour.Checked) { try { Show-Tour } catch { Log "SETUP TOUR ERROR: $($_.Exception.Message)" } }
}

$linkIssues.Add_Click({ try { Show-WatchedIssues } catch { Log "ISSUES ERROR: $($_.Exception.Message)" } })
$form.Add_Activated({ Update-IssuesLink })
$miIssues = New-Object System.Windows.Forms.ToolStripMenuItem("Watched OpenClaw issues...")
$miIssues.Add_Click({ try { Show-MainWindow; Show-WatchedIssues } catch { Log "ISSUES ERROR: $($_.Exception.Message)" } })
$trayMenu.Items.Insert($trayMenu.Items.IndexOf($miSettings) + 1, $miIssues)
$miSetup = New-Object System.Windows.Forms.ToolStripMenuItem("Quick setup...")
$miSetup.Add_Click({ try { Show-MainWindow; Show-QuickSetup } catch { Log "SETUP ERROR: $($_.Exception.Message)" } })
$trayMenu.Items.Insert($trayMenu.Items.IndexOf($miIssues) + 1, $miSetup)

# ---- Backups (v1.17.0) ---------------------------------------------------------------------------
# openclaw-backup.ps1 does the backing up, the restore test and the second copy. The watchdog starts
# it on schedule, so the tool needn't be open; this window shows the backups, sets the schedule, and
# runs one now. Restore is a job of this tool, because it has to stop the gateway.
$backupConfigFile = Join-Path $env:USERPROFILE '.openclaw\upgrade-tool-backup.json'
$backupStatusFile = Join-Path $env:USERPROFILE '.openclaw\upgrade-tool-backup-status.json'
function Get-BackupScript {
    foreach ($p in @((Join-Path $env:USERPROFILE '.openclaw\openclaw-backup.ps1'), (Join-Path $PSScriptRoot 'openclaw-backup.ps1'))) { if (Test-Path -LiteralPath $p -PathType Leaf) { return $p } }
    $null
}
# Same defaults as Get-BackupConfig in openclaw-backup.ps1 -- keep them in step.
function Get-BackupSettings {
    $c = [ordered]@{ enabled = $false; every = 'weekly'; day = 'Monday'; hour = 4; keep = 8; test = $true; copyTo = '' }
    try { $j = Get-Content -LiteralPath $backupConfigFile -Raw -ErrorAction Stop | ConvertFrom-Json; foreach ($k in @($c.Keys)) { if ($j.PSObject.Properties[$k] -and $null -ne $j.$k) { $c[$k] = $j.$k } } } catch {}
    $c
}
function Save-BackupSettings($c) {
    # The watchdog runs the copy next to itself.
    $live = Join-Path $env:USERPROFILE '.openclaw\openclaw-backup.ps1'
    if ($c.enabled -and -not (Test-Path -LiteralPath $live)) { Copy-Item -LiteralPath (Get-BackupScript) -Destination $live -ErrorAction Stop }
    ConvertTo-Json -InputObject ([pscustomobject]$c) | Set-Content -LiteralPath $backupConfigFile -Encoding UTF8 -ErrorAction Stop
}
function Get-BackupStatus { try { Get-Content -LiteralPath $backupStatusFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $null } }
function Format-Ago([datetime]$t) {
    $d = ((Get-Date).Date - $t.Date).Days
    if ($d -le 0) { 'today' } elseif ($d -eq 1) { 'yesterday' } else { "$d days ago" }
}
# A drive letter that Windows maps to a network folder isn't there for this tool (it runs elevated),
# so the folder's own address is used: T:\Backups -> \\nas\share\Backups.
function Resolve-MappedPath([string]$Path) {
    if ($Path -match '^([A-Za-z]):(.*)$') {
        $rest = $Matches[2]
        try { $r = (Get-ItemProperty -LiteralPath "HKCU:\Network\$($Matches[1])" -Name RemotePath -ErrorAction Stop).RemotePath; if ($r) { return $r.TrimEnd('\') + $rest } } catch {}
    }
    $Path
}

# Runs the backup script and passes its lines on as they come. What it lists comes in a file: a
# console's character set would garble names in it.
$backupRunSrc = @'
param($Script, $ArgLine, $OutFile)
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Script`" $ArgLine"
if ($OutFile) { $psi.Arguments += " -Out `"$OutFile`"" }
$psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
$p = [System.Diagnostics.Process]::Start($psi)
while ($null -ne ($l = $p.StandardOutput.ReadLine())) { $l }
$p.WaitForExit()
if ($OutFile) { if (Test-Path -LiteralPath $OutFile) { "__JSON__:" + [IO.File]::ReadAllText($OutFile); Remove-Item -LiteralPath $OutFile -Force } else { "__JSON__:" } }
'@

# Puts a backup back. The current state isn't deleted but moved to ~\.openclaw-before-restore-<time>,
# entry by entry (the folder itself can't be renamed: this tool or the watchdog may be running from
# it), and moved back if the gateway doesn't come up. With $ToVersion, OpenClaw itself goes back to that
# version too (a roll-back whose version can't read today's data), and both are undone together.
$restoreJobScriptText = "param(`$Archive, `$Script, `$TaskName, `$Workspace, `$StopOthers, `$ToVersion)`r`n" + $invokeOpenClawCommandSrc + $packageSwapSrc + $upgradeHistorySrc + $channelSrc + $pluginFitSrc + @'
function Out($m) { Write-Output $m }
$oc = Join-Path $env:USERPROFILE '.openclaw'
$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$stage = Join-Path $env:USERPROFILE "OpenClawRestore-$stamp"
$aside = Join-Path $env:USERPROFILE ".openclaw-before-restore-$stamp"
# $Archive can also be a folder that an earlier run set aside: its entries go back, and again on failure.
$folder = Test-Path -LiteralPath $Archive -PathType Container
$undone = if ($folder) { $Archive } else { Join-Path $stage '_undone' }
# This PC's own files, kept as they are if they exist: the gateway's launcher (it names this PC's
# Node.js), the watchdog and this tool, their settings and logs, installed plugin packages, and
# what OpenClaw rebuilds by itself.
$keep = '^(gateway\.(cmd|vbs)(\..*)?|gateway-watchdog\..*|openclaw-backup\.ps1|watchdog-state\.json|upgrade-tool-.*\.json|plugin-test\.json|scripts|logs|npm|tmp|cache|plugin-skills|completions|update-reports|update-check\.json.*)$'
function Remove-Tree([string]$Path) { if ($Path -and (Test-Path -LiteralPath $Path)) { & cmd.exe /c rd /s /q "\\?\$Path" 2>$null | Out-Null } }
function Get-Ver([string]$s) { if ($s -match '(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" } }
function Move-Entry([string]$From, [string]$To) {
    for ($n = 1; ; $n++) {
        try { if ([IO.Directory]::Exists($From)) { [IO.Directory]::Move($From, $To) } else { [IO.File]::Move($From, $To) }; return }
        catch { if ($n -ge 15) { throw "$(Split-Path $From -Leaf) can't be moved ($($_.Exception.InnerException.Message))" }; Start-Sleep -Seconds 1 }
    }
}
$done = New-Object System.Collections.ArrayList
function Undo-Restore {
    New-Item -ItemType Directory -Force -Path $undone | Out-Null
    for ($i = $done.Count - 1; $i -ge 0; $i--) {
        $d = $done[$i]; $live = Join-Path $oc $d.Name
        try {
            if ($d.Restored -and (Test-Path -LiteralPath $live)) { Move-Entry $live (Join-Path $undone $d.Name) }
            if ($d.Aside) { Move-Entry (Join-Path $aside $d.Name) $live }
        } catch { Out "  COULDN'T PUT BACK $($d.Name): $($_.Exception.Message). It's in $aside."; $script:undoFailed = $true }
    }
}
$fail = { param($why) Out "FAILED: $why"; Out 'Nothing was changed.'; Remove-Tree $stage; Out '__RESULT__:FAIL' }

$installed = ''
try { $installed = "$((Get-Content (Join-Path $env:APPDATA 'npm\node_modules\openclaw\package.json') -Raw -ErrorAction Stop | ConvertFrom-Json).version)" } catch {}
$was = $null
if ($folder) {
    $was = @(Get-SetAside (Split-Path $Archive -Leaf) | Where-Object { $_.Path -eq $Archive.TrimEnd('\') })[0]
    if (-not $was) { & $fail "$Archive isn't a folder that this tool set aside"; return }
    Out "Putting back what was set aside on $($was.At.ToString('MMM d, h:mm tt'))$(if ($was.Version) { ", from OpenClaw $($was.Version)" })."
    $u = [pscustomobject]@{ version = $was.Version; stateDir = $was.Path; stateSource = $oc; assets = @(); links = @(); workspaceDirs = @($was.Workspace | ForEach-Object { Join-Path $oc $_ }) }
    if (-not $ToVersion) { $n = Get-SetAsideNeeds $was; if ($n.Why) { & $fail "OpenClaw $installed can't read it: $($n.Why)."; return } }
} else {
    Out "Checking and unpacking $(Split-Path $Archive -Leaf)..."
    $json = Join-Path ([IO.Path]::GetTempPath()) "openclaw-restore-$stamp.json"
    $psi = New-Object System.Diagnostics.ProcessStartInfo "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File `"$Script`" -Unpack `"$Archive`" -To `"$stage`" -Out `"$json`""
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi); $p.WaitForExit()
    $u = $null
    if (Test-Path -LiteralPath $json) { $u = [IO.File]::ReadAllText($json) | ConvertFrom-Json; Remove-Item -LiteralPath $json -Force }
    if (-not $u -or -not $u.ok) { & $fail "this backup can't be restored: $(if ($u) { $u.error } else { 'it could not be read' })"; return }
    Out "  $($u.files) files, $($u.databasesChecked) databases checked. Made by OpenClaw $($u.version)."
}
if ("$($u.stateSource)".TrimEnd('\') -ne $oc) { & $fail "this backup is from another PC or Windows user ($($u.stateSource)), and its settings name those folders. OpenClaw's guide covers that move: docs.openclaw.ai/install/migrating"; return }
if ($ToVersion) {
    if ((Get-Ver $u.version) -and (Get-Ver $u.version) -gt (Get-Ver $ToVersion)) { & $fail "the backup is from OpenClaw $($u.version), newer than $ToVersion, which may not be able to read it."; return }
} elseif (-not $folder -and (Get-Ver $installed) -and (Get-Ver $u.version) -and (Get-Ver $u.version) -gt (Get-Ver $installed)) { & $fail "the backup is from OpenClaw $($u.version), newer than the $installed installed here, which can't read its databases. Upgrade OpenClaw first."; return }
# Settings, agents or workspaces configured outside .openclaw are in the backup, but not put back.
$outside = @($u.assets | Where-Object { $_.kind -notin 'state', 'managed skill' -and -not "$($_.source)\".StartsWith("$oc\", [StringComparison]::OrdinalIgnoreCase) })
$skipWs = @(); if (-not $Workspace) { $skipWs = @($u.workspaceDirs | Where-Object { "$_\".StartsWith("$oc\", [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { "$_".Substring($oc.Length + 1).Split('\')[0] } | Select-Object -Unique) }

$pkg = $null; $how = ''; $switched = $false; $begun = Get-Date; $chan = $(if ($ToVersion) { Start-ChannelStatus })
if ($ToVersion) {
    $pkg = Get-OpenClawPackage
    if (-not $pkg) { & $fail "OpenClaw wasn't installed here in the usual way (npm install -g), so its version can't be changed together with its data"; return }
    if (Test-KeptPackage $pkg $ToVersion) { $how = 'kept'; Out "OpenClaw $ToVersion is still on this PC from before: nothing to download." }
    else {
        $how = 'beside'; Out "Installing openclaw@$ToVersion next to the current $($pkg.Version) with npm. The gateway isn't touched meanwhile..."
        $ready = Complete-PackageInstall $pkg (Start-PackageInstall $pkg $ToVersion) $ToVersion
        if ($ready.Error) { $ready.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }; Remove-Folder $pkg.Next; & $fail "$($ready.Error)."; return }
        Out "  OpenClaw $($ready.Version) is ready ($(Format-Took $ready.Sec)), and it starts on this PC."
    }
    $why = Get-UnreadableReason (Get-SchemaSupport "$(if ($how -eq 'kept') { $pkg.Previous } else { $pkg.Next })\node_modules\openclaw") (Get-DatabaseFloors $u.stateDir)
    if ($why) { if ($how -eq 'beside') { Remove-Folder $pkg.Next }; & $fail "OpenClaw $ToVersion can't read $(if ($folder) { 'that data' } else { 'this backup' }) either: $why."; return }
}

Write-ChannelsBefore (Complete-ChannelStatus $chan 30)
Out "Pausing the gateway watchdog task so it can't interrupt this run..."
$weDisabledWatchdog = Suspend-GatewayWatchdog 'the restore of a backup'
$swapped = $false; $offlineFrom = Get-Date
try {
    Out 'Stopping the gateway (openclaw gateway stop --force)...'
    $stopR = Invoke-OpenClawCommand 'gateway stop --force' 60
    $stopR.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
    if (-not $stopR.Success) {
        Out "  (gateway stop --force reported exit $($stopR.ExitCode) -- falling back to Stop-ScheduledTask)"
        try { Stop-ScheduledTask -TaskName $TaskName } catch {}
    }
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline -and (Test-GatewayPort)) { Start-Sleep -Milliseconds 500 }
    if (Test-GatewayPort) { throw "the gateway didn't stop" }
    if ($StopOthers) { foreach ($s in @(Stop-OpenClawCliProcesses)) { Out "  Closed OpenClaw $s." } }
    Start-Sleep -Seconds 3

    if ($pkg) {
        Out "Putting OpenClaw $ToVersion in place of $($pkg.Version)..."
        $wasSupport = Get-SchemaSupport $pkg.Dir
        if ($how -eq 'kept') { Restore-KeptPackage $pkg }
        $why = Switch-Package $pkg
        if ($why) { throw $why }
        $switched = $true
        $said = "$((& openclaw --version) 2>&1 | Out-String)".Trim()
        if (-not $said.Contains($ToVersion)) { throw "OpenClaw $ToVersion doesn't start: $said" }
    }
    Out "Moving the current state to $aside and the $(if ($folder) { 'earlier one' } else { 'backup' }) into place..."
    New-Item -ItemType Directory -Force -Path $aside | Out-Null
    $kept = @()
    $entries = @(Get-ChildItem -LiteralPath $u.stateDir -Force | ForEach-Object { $_.Name } | Where-Object { $_ -ne '_about.json' })
    $has = { param($n) $x = Join-Path $oc $n; [IO.File]::Exists($x) -or [IO.Directory]::Exists($x) }
    # Written first: a PC that goes down half-way leaves a folder this tool can still put back.
    $about = [ordered]@{ version = $(if ($pkg) { $pkg.Version } else { $installed }); by = $(if ($pkg) { 'rollback' } else { 'restore' }); to = "$ToVersion"; bytes = 0
                         workspace = @(@($u.workspaceDirs | Where-Object { "$_\".StartsWith("$oc\", [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { "$_".Substring($oc.Length + 1).Split('\')[0] } | Select-Object -Unique))
                         added = @(@($entries | Where-Object { $_ -notin $skipWs -and -not (& $has $_) })) }
    $note = { [IO.File]::WriteAllText("$aside\_about.json", (ConvertTo-Json -InputObject $about -Depth 3)) }; & $note
    # What only came in with the earlier restore goes out again.
    foreach ($name in @($was.Added | Where-Object { $_ -and $_ -notin $entries -and $_ -notmatch $keep -and (& $has $_) })) {
        $d = [pscustomobject]@{ Name = $name; Aside = $false; Restored = $false }; [void]$done.Add($d); $swapped = $true
        Move-Entry (Join-Path $oc $name) (Join-Path $aside $name); $d.Aside = $true
    }
    foreach ($name in $entries) {
        $live = Join-Path $oc $name; $exists = & $has $name
        if ($exists -and ($name -match $keep -or $name -in $skipWs)) { $kept += $name; continue }
        $d = [pscustomobject]@{ Name = $name; Aside = $false; Restored = $false }
        [void]$done.Add($d); $swapped = $true
        if ($exists) { Move-Entry $live (Join-Path $aside $name); $d.Aside = $true }
        Move-Entry (Join-Path $u.stateDir $name) $live; $d.Restored = $true
    }
    Out "  Restored $(@($done | Where-Object { $_.Restored }).Count) items; kept this PC's own: $($kept -join ', ')"
    # Links to folders outside .openclaw (skills, mostly), as junctions: those need no special rights.
    $made = 0; $lost = @(); $prefix = "$(@($u.assets | Where-Object { $_.kind -eq 'state' })[0].path)/"
    foreach ($l in @($u.links | Where-Object { $_ })) {
        if (-not "$($l.entry)".StartsWith($prefix)) { continue }
        $rel = "$($l.entry)".Substring($prefix.Length) -replace '/', '\'
        if ($rel.Split('\')[0] -in $kept) { continue }
        $at = Join-Path $oc $rel; $to = "$($l.target)" -replace '/', '\'
        if (-not [IO.Path]::IsPathRooted($to)) { $to = [IO.Path]::GetFullPath((Join-Path (Split-Path $at) $to)) }
        if ([IO.Directory]::Exists($at) -or [IO.File]::Exists($at)) { continue }
        try {
            if (-not [IO.Directory]::Exists((Split-Path $at))) { New-Item -ItemType Directory -Force -Path (Split-Path $at) | Out-Null }
            if ([IO.Directory]::Exists($to)) { & cmd.exe /d /c mklink /J "$at" "$to" 2>&1 | Out-Null; if ($LASTEXITCODE) { throw 'mklink' }; $made++ }
            elseif ([IO.File]::Exists($to)) { New-Item -ItemType SymbolicLink -Path $at -Value $to -ErrorAction Stop | Out-Null; $made++ }
            else { $lost += $rel }
        } catch { $lost += $rel }
    }
    if ($made) { Out "  Linked $made folder(s) again." }
    if ($lost.Count) { Out "  Not linked, because what they point to is gone: $($lost -join ', ')" }

    Out "Running 'openclaw doctor --fix' to bring the restored state up to date (this can take several minutes)..."
    Invoke-OpenClawCommandPatient 'doctor --fix' 1200 3600 $StopOthers
    $dr = $script:PatientResult
    if (-not $dr.Success) { Out "  (doctor --fix reported exit $($dr.ExitCode) -- see above; starting the gateway anyway)" }
    Repair-Plugins $(if ($ToVersion) { $ToVersion } else { $installed }) | ForEach-Object { Out $_ }
    try { if ((Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop).State -eq 'Disabled') { Out '  Doctor left the gateway task disabled -- turning it back on.'; Enable-ScheduledTask -TaskName $TaskName | Out-Null } } catch { Out "  Could not check the task: $($_.Exception.Message)" }
    Start-GatewayTask $TaskName $offlineFrom
    Out 'Waiting for the gateway to listen on port 18789 (start-ups can take 10-20 minutes)...'
    Wait-GatewayPort 300 2700 $StopOthers
    if (-not $script:GatewayUp) { throw "the gateway didn't come up with the restored state" }
    $off = Format-Took ($script:PortUpAt - $offlineFrom).TotalSeconds
    Out "The gateway is up, with the restored state$(if ($pkg) { " and OpenClaw $ToVersion" }). It was offline for $off."
    if ($pkg) {
        $x = Clear-PackageLeftovers $pkg; if ($x) { Out $x }
        Write-UpgradeHistory @{ id = [guid]::NewGuid().ToString('N'); at = (Get-Date).ToString('s'); kind = $(if ((Get-Ver $ToVersion) -gt (Get-Ver $pkg.Version)) { 'upgrade' } else { 'rollback' }); from = $pkg.Version; to = $ToVersion; how = $how; data = $true; backup = $(if ($folder) { '' } else { $Archive }); aside = $aside; support = $wasSupport
                                up = $true; offlineSec = [math]::Round(($script:PortUpAt - $offlineFrom).TotalSeconds); totalSec = [math]::Round(((Get-Date) - $begun).TotalSeconds) }
    }
    Out "__OFFLINE__:$off"
    $size = Invoke-NodeScript @"
const fs = require('fs'), path = require('path'); let n = 0;
(function walk(d) { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isSymbolicLink()) continue; if (e.isDirectory()) walk(p); else try { n += fs.lstatSync(p).size; } catch {} } })(process.argv[2]);
console.log(n);
"@ @($aside)
    if ($size -match '^\d+$') { $about.bytes = [double]$size; try { & $note } catch {} }
    Out "What was there before is in $aside. The Backups window can put it back, or delete it once you're happy (it holds your credentials and chats)."
    if ($folder) {
        $rest = @(Get-ChildItem -LiteralPath $Archive -Force | Where-Object { $_.Name -ne '_about.json' } | ForEach-Object { $_.Name })
        if ($rest.Count) { Out "Not put back, and still in ${Archive}: $($rest -join ', ')." } else { Remove-Tree $Archive }
    }
    if ($outside.Count) { Out "NOT put back, because these are kept outside .openclaw: $(@($outside | ForEach-Object { "$($_.source)" }) -join ', '). Their backed-up copies are in $stage." }
    else { Remove-Tree $stage }
    Out '__RESULT__:OK'
} catch {
    Out "FAILED: $($_.Exception.Message)"
    $script:undoFailed = $false
    if ($swapped -or $switched) {
        Out "Putting $(if ($switched) { "OpenClaw $($pkg.Version) and " })the previous state back..."
        try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch {}
        $null = Invoke-OpenClawCommand 'gateway stop --force' 60
        Start-Sleep -Seconds 3
        Undo-Restore
        if ($switched) { $why = Undo-WholeSwitch $pkg; if ($why) { Out "  COULDN'T PUT OpenClaw $($pkg.Version) BACK: $why"; $script:undoFailed = $true } }
        if ($script:undoFailed) { Out "Some of it couldn't be put back -- see above. The rest is." } else { Out '  Everything is as it was before.'; Remove-Tree $aside }
    } else { Out 'Nothing was changed.'; Remove-Tree $aside }
    # The version that didn't get to run: a kept one stays kept, a downloaded one goes.
    if ($how -eq 'kept' -and (Test-Path -LiteralPath $pkg.Next) -and -not (Test-Path -LiteralPath $pkg.Previous)) { try { Move-Folder $pkg.Next $pkg.Previous } catch {} } elseif ($how -eq 'beside') { Remove-Folder $pkg.Next }
    if (-not $script:undoFailed) { Remove-Tree $stage }
    try { if ((Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop).State -eq 'Disabled') { Enable-ScheduledTask -TaskName $TaskName | Out-Null } } catch {}
    Out 'Starting the gateway again...'
    try { Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop } catch { Out "  Start-ScheduledTask reported: $($_.Exception.Message)" }
    Out '__RESULT__:FAIL'
} finally {
    if ($weDisabledWatchdog) { Out 'Re-enabling the gateway watchdog task...'; Resume-GatewayWatchdog }
}
'@

# With $ToVersion (data that the installed OpenClaw can't read), that version comes back too, and is watched like after an upgrade.
function Start-RestoreJob([string]$Archive, [bool]$Workspace, [string]$ToVersion = '') {
    $stopOthers = Confirm-OtherOpenClawProcesses "a restore"
    if ($null -eq $stopOthers) { return }
    if ($ToVersion) { Start-OpenClawJob 'upgrade' $ToVersion $stopOthers $false $Archive; return }
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = "Restoring a backup..."
    $lblStatus.ForeColor = $colorText
    $script:jobKind = "restore"
    Write-RunMarker "==== Restore started: $(Split-Path $Archive -Leaf) (workspace files: $Workspace) ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $restoreJobScriptText -ArgumentList @($Archive, (Get-BackupScript), $TaskName, $Workspace, $stopOthers)
    $script:timer.Start()
}

# What a restore does, before anything happens. Returns $null (cancelled) or whether to include the
# agent's workspace files.
function Confirm-Restore($Owner, $Backup, $Need = $null) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = "Restore OpenClaw"
    $d.ClientSize = New-Object System.Drawing.Size(520, 382)
    $d.StartPosition = "CenterParent"; $d.FormBorderStyle = "FixedDialog"; $d.MaximizeBox = $false; $d.MinimizeBox = $false
    $d.Font = New-Object System.Drawing.Font("Segoe UI", 9); $d.BackColor = $colorBg
    if ($form.Icon) { $d.Icon = $form.Icon }
    $at = [datetime]$Backup.At
    $h = New-Object System.Windows.Forms.Label; $h.Location = New-Object System.Drawing.Point(18, 14); $h.Size = New-Object System.Drawing.Size(484, 24)
    $h.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold); $h.Text = "Go back to $($at.ToString('dddd, MMM d, h:mm tt'))?"
    $t = New-Object System.Windows.Forms.Label; $t.Location = New-Object System.Drawing.Point(18, 46); $t.Size = New-Object System.Drawing.Size(484, 238)
    $t.Text = "OpenClaw's settings, credentials, chats and agents go back to how they were then ($(Format-Ago $at)). Anything newer is no longer in OpenClaw, but it isn't deleted: it's set aside, and this window can bring it back.`r`n`r`n" +
              "The gateway is offline meanwhile, usually 10 to 20 minutes. If it doesn't come back up, everything is put back as it is now.`r`n`r`n" +
              "Afterwards, some channels (WhatsApp above all) may need linking again, and approvals that were waiting then are waiting again. OpenClaw's version, this PC's Node.js, the watchdog and the logs stay as they are." +
              $(if ($Backup.Tested -eq $false) { "`r`n`r`nThis backup FAILED its restore test: $($Backup.Detail)." } elseif ($null -eq $Backup.Tested) { "`r`n`r`nThis backup hasn't been tested yet. It's checked first; if it's damaged, nothing changes." })
    $c = New-Object System.Windows.Forms.CheckBox; $c.Location = New-Object System.Drawing.Point(20, 292); $c.Size = New-Object System.Drawing.Size(482, 22)
    $c.Text = "Also put back the agent's workspace files (untick to keep today's)"; $c.Checked = $true
    if ("$($Backup.Kind)" -eq 'aside') {
        $ver = "$($Need.Version)"; $h.Text = "Bring back what was set aside on $($at.ToString('MMM d, h:mm tt'))?"
        $t.Text = "OpenClaw's settings, credentials, chats and agents go back to how they were until then ($(Format-Ago $at))$(if ($ver) { ", and OpenClaw itself to $ver. The one installed now can't read that data" }). What's there today isn't deleted: it's set aside in turn, and this window can bring it back.`r`n`r`n" +
                  "The gateway is offline meanwhile, usually 10 to 20 minutes. If it doesn't come back up, everything is put back as it is now.`r`n`r`n" +
                  "Afterwards, some channels (WhatsApp above all) may need linking again, and approvals that were waiting then are waiting again. This PC's Node.js, the watchdog and the logs stay as they are."
        $c.Visible = -not $ver -and [bool]@($Backup.Workspace | Where-Object { Test-Path -LiteralPath "$($Backup.Path)\$_" }).Count; $c.Checked = $c.Visible
    }
    $ok = New-Object System.Windows.Forms.Button; $ok.Location = New-Object System.Drawing.Point(306, 336); $ok.Size = New-Object System.Drawing.Size(95, 30); $ok.Text = "Restore"; $ok.DialogResult = "OK"
    $no = New-Object System.Windows.Forms.Button; $no.Location = New-Object System.Drawing.Point(407, 336); $no.Size = New-Object System.Drawing.Size(95, 30); $no.Text = "Cancel"; $no.DialogResult = "Cancel"
    $d.Controls.AddRange(@($h, $t, $c, $ok, $no)); Set-FlatButtonStyle $ok $true; Set-FlatButtonStyle $no
    $d.CancelButton = $no; $d.ActiveControl = $no
    $res = $(if ($d.ShowDialog($Owner) -eq [System.Windows.Forms.DialogResult]::OK) { $c.Checked } else { $null })
    $d.Dispose()
    $res
}

# Deletes folders that a restore or roll-back set aside, and nothing else.
$removeAsideSrc = @'
param($Paths)
$gone = 0
foreach ($p in $Paths) {
    if ((Split-Path $p) -ne $env:USERPROFILE -or (Split-Path $p -Leaf) -notmatch '^\.openclaw-before-restore-\d{4}-\d\d-\d\d_\d{6}$') { continue }
    & cmd.exe /d /c rd /s /q "\\?\$p" 2>$null | Out-Null
    if (Test-Path -LiteralPath $p) { "Couldn't delete all of ${p}: something in it is in use."; '__BACKUP__:fail'; return }
    $gone++
}
"Deleted $gone of $(@($Paths).Count)."
'__BACKUP__:gone'
'@

function Show-Backups {
    $script0 = Get-BackupScript
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Upgrade Tool for OpenClaw - Backups"
    $dlg.ClientSize = New-Object System.Drawing.Size(740, 560)
    $dlg.StartPosition = "CenterParent"; $dlg.FormBorderStyle = "FixedDialog"; $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9); $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }
    $gray = [System.Drawing.Color]::DimGray; $amber = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
    $small = New-Object System.Drawing.Font("Segoe UI", 8)
    $mk = {
        param($type, $parent, $x, $y, $w, $h, $text)
        $c = New-Object "System.Windows.Forms.$type"
        $c.Location = New-Object System.Drawing.Point($x, $y); $c.Size = New-Object System.Drawing.Size($w, $h)
        if ($null -ne $text) { $c.Text = $text }
        $parent.Controls.Add($c); $c
    }
    $lblTop = & $mk Label $dlg 15 12 710 34 "A backup holds everything OpenClaw needs to come back: settings, credentials, chats, agents and their workspaces. That also makes it private: keep it where only you can get at it."
    $lv = & $mk ListView $dlg 15 52 710 170 $null
    $lv.View = "Details"; $lv.FullRowSelect = $true; $lv.HideSelection = $false; $lv.MultiSelect = $true
    foreach ($c in @(@('Made', 230), @('Size', 70), @('Can be restored?', 150), @('Kept', 235))) { [void]$lv.Columns.Add($c[0], $c[1]) }
    $btnNow = & $mk Button $dlg 15 230 120 30 "&Back up now"
    $btnTest = & $mk Button $dlg 141 230 120 30 "&Test restore"
    $btnRestore = & $mk Button $dlg 267 230 110 30 "&Restore..."
    $btnDelete = & $mk Button $dlg 383 230 95 30 "&Delete..."
    $btnFolder = & $mk Button $dlg 484 230 110 30 "&Open folder"
    Set-FlatButtonStyle $btnNow $true; foreach ($b in @($btnTest, $btnRestore, $btnDelete, $btnFolder)) { Set-FlatButtonStyle $b }
    $lblRun = & $mk Label $dlg 15 268 710 34 ""
    $lblRun.AutoEllipsis = $true

    $cfg = Get-BackupSettings
    $g = & $mk GroupBox $dlg 12 306 716 196 "Automatic backups"
    $chkOn = & $mk CheckBox $g 14 24 150 22 "Back up OpenClaw"
    $cmbEvery = & $mk ComboBox $g 166 23 100 22 $null; $cmbEvery.DropDownStyle = "DropDownList"; [void]$cmbEvery.Items.AddRange(@('every week', 'every day'))
    $lblOn = & $mk Label $g 274 27 22 20 "on"
    $cmbDay = & $mk ComboBox $g 298 23 105 22 $null; $cmbDay.DropDownStyle = "DropDownList"
    foreach ($x in 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday') { [void]$cmbDay.Items.Add($x) }
    $lblAt = & $mk Label $g 411 27 18 20 "at"
    $cmbHour = & $mk ComboBox $g 432 23 80 22 $null; $cmbHour.DropDownStyle = "DropDownList"
    for ($i = 0; $i -lt 24; $i++) { [void]$cmbHour.Items.Add((Get-Date -Hour $i -Minute 0).ToString('h tt')) }
    $lblKeep = & $mk Label $g 32 57 88 20 "Keep the last"
    $numKeep = & $mk NumericUpDown $g 122 54 50 22 $null; $numKeep.Minimum = 2; $numKeep.Maximum = 60
    $lblKeep2 = & $mk Label $g 178 57 500 20 "backups; older ones are deleted once a new one is safely made"
    $chkTest = & $mk CheckBox $g 32 82 660 22 "Prove each one can be restored: unpack it into a temporary folder and open its databases"
    $lblCopy = & $mk Label $g 32 113 110 20 "Second copy in:"
    $txtCopy = & $mk TextBox $g 144 110 460 22 "$($cfg.copyTo)"
    $btnBrowse = & $mk Button $g 612 109 88 25 "Browse..."; Set-FlatButtonStyle $btnBrowse
    $lblCopyNote = & $mk Label $g 144 137 556 48 "Another drive, a USB stick, or a NAS folder such as \\nas\backups\openclaw. If this PC's drive dies, this is the copy that saves you. Copies aren't encrypted. If the folder is offline, it catches up at the next backup."
    $lblCopyNote.ForeColor = $gray; $lblCopyNote.Font = $small
    $chkOn.Checked = [bool]$cfg.enabled; $cmbEvery.SelectedIndex = $(if ("$($cfg.every)" -eq 'daily') { 1 } else { 0 })
    $cmbDay.SelectedItem = "$($cfg.day)"; if ($cmbDay.SelectedIndex -lt 0) { $cmbDay.SelectedIndex = 0 }
    $cmbHour.SelectedIndex = [math]::Min(23, [math]::Max(0, [int]$cfg.hour)); $numKeep.Value = [math]::Min(60, [math]::Max(2, [int]$cfg.keep)); $chkTest.Checked = [bool]$cfg.test
    $btnSave = & $mk Button $dlg 529 516 95 30 "Save"; $btnClose = & $mk Button $dlg 630 516 95 30 "Close"
    Set-FlatButtonStyle $btnSave $true; Set-FlatButtonStyle $btnClose
    $btnClose.DialogResult = "Cancel"; $dlg.CancelButton = $btnClose
    $lblNeed = & $mk Label $dlg 15 516 505 34 ""; $lblNeed.Font = $small; $lblNeed.ForeColor = $gray

    $st = @{ Run = $null; Next = 0; What = ''; Result = ''; Json = ''; Last = ''; Restore = $null; Msg = '' }
    $sync = {
        $on = $chkOn.Checked
        foreach ($c in @($cmbEvery, $lblAt, $cmbHour)) { $c.Enabled = $on }
        foreach ($c in @($cmbDay, $lblOn)) { $c.Enabled = $on -and $cmbEvery.SelectedIndex -eq 0 }
        $wdNote = $(if ($btnToggleWatchdog.Text -like '*not found*') { 'The gateway watchdog runs these, and it is not installed (see Quick setup in the tray menu).' } elseif ($script:watchdogDisabled) { 'The gateway watchdog runs these, and it is turned off.' } else { '' })
        $lblNeed.Text = $(if ($on -and $wdNote) { $wdNote } elseif ($on) { "Runs in the background while the gateway is up, even with this tool closed. A missed one runs as soon as it can." } else { "The number to keep, the test and the second copy also apply to Back up now." })
        $lblNeed.ForeColor = $(if ($on -and $wdNote) { $amber } else { $gray })
    }.GetNewClosure()
    $chkOn.Add_CheckedChanged($sync); $cmbEvery.Add_SelectedIndexChanged($sync); & $sync
    $buttons = {
        $busy = [bool]$st.Run -and $st.What -ne 'list'; $sel = $lv.SelectedItems.Count
        $btnNow.Enabled = -not $busy -and [bool]$script0
        $aside = $sel -eq 1 -and "$($lv.SelectedItems[0].Tag.Kind)" -eq 'aside'
        $btnTest.Enabled = -not $busy -and $sel -eq 1 -and -not $aside -and [bool]$script0
        $btnRestore.Enabled = -not $busy -and $sel -eq 1 -and ($aside -or [bool]$script0)
        $btnDelete.Enabled = -not $busy -and $sel -gt 0
    }.GetNewClosure()
    $lv.Add_SelectedIndexChanged($buttons)
    $say = { param($m, $color) $st.Msg = $m; $lblRun.Text = $m; $lblRun.ForeColor = $color }.GetNewClosure()
    $dlgTimer = New-Object System.Windows.Forms.Timer; $dlgTimer.Interval = 250
    $start = {
        param($what, $argLine, $json)
        $st.What = $what; $st.Next = 0; $st.Result = ''; $st.Json = ''
        $st.Run = Start-BackgroundScript -ScriptText $backupRunSrc -ArgumentList @($script0, $argLine, $(if ($json) { Join-Path ([IO.Path]::GetTempPath()) "ocb-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 6)).json" } else { '' }))
        & $buttons; $dlgTimer.Start()
    }.GetNewClosure()
    $fill = {
        param($j)
        $keepSel = @($lv.SelectedItems | ForEach-Object { $_.Tag.Name })
        $lv.BeginUpdate(); $lv.Items.Clear()
        foreach ($b in @(@($j.backups | Where-Object { $_ }) + @(Get-SetAside | Where-Object { $_ }) | Sort-Object { [datetime]$_.At } -Descending)) {
            $t = [datetime]$b.At
            if ("$($b.Kind)" -eq 'aside') {
                $it = New-Object System.Windows.Forms.ListViewItem("$($t.ToString('ddd MMM d, h:mm tt')) ($(Format-Ago $t))"); $it.Tag = $b; $it.ForeColor = $gray
                foreach ($x in $(if ($b.Bytes) { "{0:N0} MB" -f ($b.Bytes / 1MB) } else { '' }), 'yes, set aside', $(if (-not $b.Data) { 'workspace files that were set aside' } elseif ($b.Version) { "OpenClaw $($b.Version)'s data until then" } else { "OpenClaw's data until then" })) { [void]$it.SubItems.Add($x) }
                [void]$lv.Items.Add($it); if ($b.Name -in $keepSel) { $it.Selected = $true }
                continue
            }
            $it = New-Object System.Windows.Forms.ListViewItem("$($t.ToString('ddd MMM d, h:mm tt')) ($(Format-Ago $t))")
            [void]$it.SubItems.Add(("{0:N0} MB" -f ($b.Bytes / 1MB)))
            [void]$it.SubItems.Add($(if ($b.Tested -eq $true) { 'yes, tested' } elseif ($b.Tested -eq $false) { 'NO, test failed' } else { 'not tested yet' }))
            [void]$it.SubItems.Add($(if ("$($b.Where)" -eq 'both') { 'here and in the second folder' } elseif ("$($b.Where)" -eq 'second') { 'only in the second folder' } elseif ("$($cfg.copyTo)") { 'only here' } else { 'here (no second copy set up)' }))
            $it.Tag = $b
            if ($b.Tested -eq $false) { $it.ForeColor = [System.Drawing.Color]::DarkRed } elseif ($b.Tested -eq $true) { $it.ForeColor = [System.Drawing.Color]::DarkGreen }
            [void]$lv.Items.Add($it)
            if ($b.Name -in $keepSel) { $it.Selected = $true }
        }
        $lv.EndUpdate()
        if ($lv.Items.Count -and -not $lv.SelectedItems.Count) { $lv.Items[0].Selected = $true }
        if (-not $st.Msg) {
            $s = Get-BackupStatus
            $old = @($lv.Items | Where-Object { "$($_.Tag.Kind)" -eq 'aside' -and ([datetime]$_.Tag.At) -lt (Get-Date).AddDays(-14) })
            if (-not @($j.backups | Where-Object { $_ }).Count) { $lblRun.Text = "No backups yet."; $lblRun.ForeColor = $amber }
            elseif ($s -and "$($s.error)") { $lblRun.Text = "The last backup failed: $($s.error)"; $lblRun.ForeColor = [System.Drawing.Color]::DarkRed }
            elseif ("$($cfg.copyTo)" -and $j.secondReachable -eq $false) { $lblRun.Text = "Can't reach the second folder right now ($($cfg.copyTo))."; $lblRun.ForeColor = $amber }
            elseif ($old) { $lblRun.Text = "What was set aside on $(([datetime]$old[-1].Tag.At).ToString('MMM d')) is still here, with the credentials and chats of then. If all is well, you can delete it."; $lblRun.ForeColor = $gray }
            else { $lblRun.Text = "" }
        }
        & $buttons
    }.GetNewClosure()
    $dlgTimer.Add_Tick({
        try {
            $r = $st.Run; if (-not $r) { $dlgTimer.Stop(); return }
            $done = $r.Async.IsCompleted   # before reading, so nothing written in between is missed
            while ($st.Next -lt $r.Output.Count) {
                $l = "$($r.Output[$st.Next])"; $st.Next++
                if ($l -like '__BACKUP__:*') { $st.Result = $l.Substring(11) } elseif ($l -like '__JSON__:*') { $st.Json = $l.Substring(9) } elseif ($l.Trim()) { $st.Last = $l; & $say $l $colorText }
            }
            if (-not $done) { return }
            $dlgTimer.Stop()
            try { $r.PS.EndInvoke($r.Async) | Out-Null } catch {}
            $r.PS.Dispose(); $st.Run = $null
            if ($st.What -eq 'list') {
                if ($st.Json) { & $fill ($st.Json | ConvertFrom-Json) } else { $lblRun.Text = "Couldn't list the backups."; $lblRun.ForeColor = [System.Drawing.Color]::DarkRed }
                & $buttons; return
            }
            $now = Get-BackupSettings
            switch ("$($st.Result)") {
                'ok' { & $say $(if ($st.What -eq 'test') { $st.Last } else { "Backed up$(if ($now.test) { ', and it can be restored' }).$(if ("$($now.copyTo)") { ' The second copy is made too.' })" }) ([System.Drawing.Color]::DarkGreen) }
                'copyfail' { & $say "Backed up, but the second copy failed: $((Get-BackupStatus).copyError)." $amber }
                'gone' { & $say $st.Last ([System.Drawing.Color]::DarkGreen) }
                'busy' { & $say 'Another backup is running already (the watchdog may have started it). Try again in a few minutes.' $amber }
                'fail' { & $say $st.Last ([System.Drawing.Color]::DarkRed) }
                default { & $say "It stopped unexpectedly. The log is .openclaw\logs\backup.log." ([System.Drawing.Color]::DarkRed) }
            }
            Log "Backups window: $($st.What) -> $($st.Result)"
            Update-BackupStats
            & $start 'list' '-List' $true
        } catch { $dlgTimer.Stop(); $st.Run = $null; Log "BACKUPS TIMER ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    # Reads the settings on screen; returns $null (after saying why) if they can't be used.
    $read = {
        $to = Resolve-MappedPath $txtCopy.Text.Trim().Trim('"')
        if ($to) {
            $why = ''
            if (-not [IO.Path]::IsPathRooted($to) -or $to -match '^\\[^\\]') { $why = "The second folder needs a full path, like D:\Backups or \\nas\backups\openclaw." }
            else {
                $full = "$([IO.Path]::GetFullPath($to).TrimEnd('\'))\"
                if ($full -eq "$([IO.Path]::GetFullPath($backupDir).TrimEnd('\'))\") { $why = "That's the folder the backups are already in. A second copy only helps somewhere else." }
                elseif ($full.StartsWith("$(Join-Path $env:USERPROFILE '.openclaw')\", [StringComparison]::OrdinalIgnoreCase)) { $why = "The second folder can't be inside .openclaw: every backup would contain the ones before it." }
            }
            if ($why) { [void][System.Windows.Forms.MessageBox]::Show($dlg, $why, "Backups", "OK", "Warning"); return $null }
            if ([IO.Path]::GetPathRoot($to) -eq [IO.Path]::GetPathRoot($backupDir)) {
                $a = [System.Windows.Forms.MessageBox]::Show($dlg, "$to is on the same drive as the first copy, so it won't help if that drive fails.`n`nUse it anyway?", "Backups", "YesNo", "Question")
                if ($a -ne [System.Windows.Forms.DialogResult]::Yes) { return $null }
            } elseif (-not (Test-Path -LiteralPath $to -PathType Container)) {
                $a = [System.Windows.Forms.MessageBox]::Show($dlg, "Can't find $to right now.`n`nUse it anyway? Backups are copied there whenever it can be reached.", "Backups", "YesNo", "Question")
                if ($a -ne [System.Windows.Forms.DialogResult]::Yes) { return $null }
            }
        }
        [ordered]@{ enabled = $chkOn.Checked; every = $(if ($cmbEvery.SelectedIndex -eq 1) { 'daily' } else { 'weekly' }); day = "$($cmbDay.SelectedItem)"; hour = $cmbHour.SelectedIndex; keep = [int]$numKeep.Value; test = $chkTest.Checked; copyTo = "$to" }
    }.GetNewClosure()
    $save = {
        $n = & $read; if (-not $n) { return $false }
        try { Save-BackupSettings $n } catch { [void][System.Windows.Forms.MessageBox]::Show($dlg, "Couldn't save: $($_.Exception.Message)", "Backups", "OK", "Warning"); return $false }
        foreach ($k in @($n.Keys)) { $cfg[$k] = $n[$k] }
        $txtCopy.Text = $n.copyTo
        Log "Backup settings saved: on=$($n.enabled) $($n.every) $($n.day) $($n.hour):00 keep=$($n.keep) test=$($n.test) second=$([bool]$n.copyTo)"
        $true
    }.GetNewClosure()
    $btnSave.Add_Click({
        try {
            $was = [bool]$cfg.enabled
            if (-not (& $save)) { return }
            & $say $(if ($cfg.enabled -and -not $was) { "Saved. The first one starts within about 5 minutes, while the gateway is up." } else { "Saved." }) ([System.Drawing.Color]::DarkGreen)
            Update-BackupStats
            if (-not $st.Run) { & $start 'list' '-List' $true }
        } catch { Log "BACKUPS SAVE ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $btnBrowse.Add_Click({
        $fb = New-Object System.Windows.Forms.FolderBrowserDialog
        $fb.Description = "Folder for the second copy: another drive, a USB stick or a network folder"
        if ($txtCopy.Text -and (Test-Path -LiteralPath $txtCopy.Text)) { $fb.SelectedPath = $txtCopy.Text }
        if ($fb.ShowDialog($dlg) -eq [System.Windows.Forms.DialogResult]::OK) { $txtCopy.Text = $fb.SelectedPath }
        $fb.Dispose()
    }.GetNewClosure())
    $btnNow.Add_Click({ try { if (& $save) { & $say 'Starting...' $colorText; & $start 'backup' '' $false } } catch { Log "BACKUP NOW ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    $btnTest.Add_Click({ try { & $say 'Starting...' $colorText; & $start 'test' "-Test `"$($lv.SelectedItems[0].Tag.Path)`"" $false } catch { Log "BACKUP TEST ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    $btnFolder.Add_Click({ if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Force -Path $backupDir | Out-Null }; Start-Process explorer.exe "`"$backupDir`"" })
    $btnRestore.Add_Click({
        try {
            $b = $lv.SelectedItems[0].Tag
            $need = $(if ("$($b.Kind)" -eq 'aside') { Get-SetAsideNeeds $b } else { $null })
            if ($need -and $need.Why -and -not $need.Version) { [void][System.Windows.Forms.MessageBox]::Show($dlg, "The installed OpenClaw can't read that data: $($need.Why).`n`nUpgrade OpenClaw first.", "Backups", "OK", "Warning"); return }
            $ws = Confirm-Restore $dlg $b $need
            if ($null -eq $ws) { return }
            $st.Restore = @{ Path = $b.Path; Workspace = $ws; Version = "$($need.Version)" }
            $dlg.Close()
        } catch { Log "RESTORE CLICK ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $btnDelete.Add_Click({
        try {
            $sel = @($lv.SelectedItems | ForEach-Object { $_.Tag }); $all = ($sel.Count -eq $lv.Items.Count)
            $second = @($sel | Where-Object { "$($_.Where)" -eq 'both' }).Count; $asides = @($sel | Where-Object { "$($_.Kind)" -eq 'aside' })
            if ($asides.Count -and $asides.Count -lt $sel.Count) { [void][System.Windows.Forms.MessageBox]::Show($dlg, "Select either backups or what was set aside, not both.", "Backups", "OK", "Information"); return }
            if ($asides.Count) {
                $a = [System.Windows.Forms.MessageBox]::Show($dlg, "Delete what was set aside on $(@($asides | ForEach-Object { ([datetime]$_.At).ToString('MMM d, h:mm tt') }) -join ' and on ')? That's OpenClaw's data as it was until then: settings, credentials and chats. Newer ones aren't in it. This can't be undone.", "Backups", "YesNo", "Warning", "Button2")
                if ($a -ne [System.Windows.Forms.DialogResult]::Yes) { return }
                & $say 'Deleting...' $colorText; $st.What = 'delete'; $st.Next = 0; $st.Result = ''; $st.Json = ''
                $st.Run = Start-BackgroundScript -ScriptText $removeAsideSrc -ArgumentList @(, @($asides | ForEach-Object { $_.Path })); & $buttons; $dlgTimer.Start(); return
            }
            $q = "Delete $(if ($sel.Count -eq 1) { "the backup from $(([datetime]$sel[0].At).ToString('MMM d, h:mm tt'))" } else { "these $($sel.Count) backups" })? This can't be undone.$(if ($second) { "`n`nThe copies in the second folder stay." })$(if ($all) { "`n`nThese are all the backups listed." })"
            $a = [System.Windows.Forms.MessageBox]::Show($dlg, $q, "Backups", "YesNo", "Warning", "Button2")
            if ($a -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            $gone = 0
            foreach ($b in $sel) { try { Remove-Item -LiteralPath $b.Path -Force -ErrorAction Stop; $gone++; Log "Backup deleted: $($b.Path)" } catch { Log "Backup NOT deleted: $($b.Path): $($_.Exception.Message)" } }
            & $say "Deleted $gone of $($sel.Count)." $gray
            Update-BackupStats
            & $start 'list' '-List' $true
        } catch { Log "BACKUP DELETE ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $dlg.Add_Shown({
        if (-not $script0) { $lblRun.Text = "openclaw-backup.ps1 is missing: run this tool's installer again to make or restore backups."; $lblRun.ForeColor = [System.Drawing.Color]::DarkRed; & $buttons; return }
        $lblRun.Text = 'Looking for backups...'; $lblRun.ForeColor = $gray
        & $start 'list' '-List' $true
    }.GetNewClosure())
    $dlg.Add_FormClosed({ $dlgTimer.Stop(); $dlgTimer.Dispose() }.GetNewClosure())
    & $buttons
    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
    Update-BackupStats
    if ($st.Restore) { Start-RestoreJob $st.Restore.Path $st.Restore.Workspace $st.Restore.Version }
}
$btnBackups.Add_Click({ try { Show-Backups } catch { Log "BACKUPS ERROR: $($_.Exception.Message)" } })
$miBackups = New-Object System.Windows.Forms.ToolStripMenuItem("Backups...")
$miBackups.Add_Click({ try { Show-MainWindow; if (-not $script:bgRun) { Show-Backups } } catch { Log "BACKUPS ERROR: $($_.Exception.Message)" } })
$trayMenu.Items.Insert($trayMenu.Items.IndexOf($miSettings), $miBackups)

# ---- Upgrade Results (v1.13.0) -----------------------------------------------------------------
# Each OpenClaw version change: the week before it vs the days since. Worked out by the watchdog
# (gateway-watchdog.ps1 -ImpactOnly) so the numbers match its notification 3 days after a change.
$impactSrc = @'
param($Wd, $RunsLog)
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Wd`" -ImpactOnly -RunsLog `"$RunsLog`""
$psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
$p = [System.Diagnostics.Process]::Start($psi)
$o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch {}; [pscustomobject]@{ Json = ''; Err = 'timed out after 2 minutes' }; return }
[pscustomobject]@{ Json = $o.GetAwaiter().GetResult(); Err = $e.GetAwaiter().GetResult() }
'@

function Show-UpgradeImpact {
    $wd = Join-Path $env:USERPROFILE '.openclaw\gateway-watchdog.ps1'
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Upgrade Tool for OpenClaw - Upgrade results"
    $dlg.Size = New-Object System.Drawing.Size(820, 640)
    $dlg.MinimumSize = New-Object System.Drawing.Size(760, 500)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblTop = New-Object System.Windows.Forms.Label
    $lblTop.Location = New-Object System.Drawing.Point(15, 12)
    $lblTop.Size = New-Object System.Drawing.Size(775, 36)
    $lblTop.Anchor = "Top, Left, Right"
    $lblTop.Text = "Working it out from the watchdog's logs..."
    $dlg.Controls.Add($lblTop)

    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point(15, 52)
    $lv.Size = New-Object System.Drawing.Size(775, 210)
    $lv.Anchor = "Top, Left, Right"
    $lv.View = "Details"; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false
    [void]$lv.Columns.Add("Changed", 115)
    [void]$lv.Columns.Add("What changed", 300)
    [void]$lv.Columns.Add("Days since", 70)
    [void]$lv.Columns.Add("Result", 268)
    $dlg.Controls.Add($lv)

    $lblRange = New-Object System.Windows.Forms.Label
    $lblRange.Location = New-Object System.Drawing.Point(15, 268)
    $lblRange.Size = New-Object System.Drawing.Size(775, 52)
    $lblRange.Anchor = "Top, Left, Right"
    $lblRange.ForeColor = [System.Drawing.Color]::DimGray
    $dlg.Controls.Add($lblRange)

    $grid = New-Object System.Windows.Forms.ListView
    $grid.Location = New-Object System.Drawing.Point(15, 322)
    $grid.Size = New-Object System.Drawing.Size(775, 180)
    $grid.Anchor = "Top, Bottom, Left, Right"
    $grid.View = "Details"; $grid.FullRowSelect = $true; $grid.GridLines = $true; $grid.ShowItemToolTips = $true
    [void]$grid.Columns.Add("Measure", 140)
    [void]$grid.Columns.Add("Before", 150)
    [void]$grid.Columns.Add("Since the change", 150)
    [void]$grid.Columns.Add("", 300)
    $dlg.Controls.Add($grid)

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Location = New-Object System.Drawing.Point(15, 510)
    $lblNote.Size = New-Object System.Drawing.Size(650, 80)
    $lblNote.Anchor = "Left, Right, Bottom"
    $lblNote.ForeColor = [System.Drawing.Color]::DimGray
    $lblNote.Text = "Start-up time is the median start-up. Frozen time is how many seconds per hour the gateway's main thread was stalled. Errors come from OpenClaw's own log, whole days only. A change under 15% counts as about the same, and under 2 days after a change is too early to tell. 'PC not busy' leaves out the times other programs used 40% or more of the processor; a change that a busier PC can explain doesn't count. The watchdog also notifies you 3 days after each change."
    $dlg.Controls.Add($lblNote)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnNotes = New-Object System.Windows.Forms.Button
    $btnNotes.Location = New-Object System.Drawing.Point(675, 522)
    $btnNotes.Size = New-Object System.Drawing.Size(115, 30)
    $btnNotes.Anchor = "Right, Bottom"
    $btnNotes.Text = "Doctor's Notes"
    $btnNotes.Add_Click({ try { Show-DoctorNotes $dlg } catch { Log "NOTES ERROR: $($_.Exception.Message)" } }.GetNewClosure())
    $dlg.Controls.Add($btnNotes)
    $btnClose.Location = New-Object System.Drawing.Point(675, 560)
    $btnClose.Size = New-Object System.Drawing.Size(115, 30)
    $btnClose.Anchor = "Right, Bottom"
    $btnClose.Text = "Close"
    $btnClose.DialogResult = "Cancel"
    $dlg.Controls.Add($btnClose)
    $dlg.CancelButton = $btnClose
    Set-FlatButtonStyle $btnNotes; Set-FlatButtonStyle $btnClose

    $green = [System.Drawing.Color]::DarkGreen; $red = [System.Drawing.Color]::DarkRed
    $amber = [System.Drawing.Color]::FromArgb(255, 200, 100, 0); $gray = [System.Drawing.Color]::Gray
    $fmtT = { param($s) try { ([datetime]$s).ToString('MMM d h:mm tt') } catch { "$s" } }

    $lv.Add_SelectedIndexChanged({
      try {
        $grid.Items.Clear(); $lblRange.Text = ''
        if ($lv.SelectedItems.Count -eq 0) { return }
        $r = $lv.SelectedItems[0].Tag
        $b = $r.Before; $a = $r.After
        $lblRange.Text = ("Before: {0} to {1} ({2} days, {3} start-up(s)).  Since: {4} to {5} ({6} days, {7} start-up(s))." -f
            (& $fmtT $b.From), (& $fmtT $b.To), $b.Days, $b.Startups, (& $fmtT $a.From), (& $fmtT $a.To), $a.Days, $a.Startups)
        $x = @(Read-UpgradeHistory | Where-Object { $_.offlineSec -and "$($_.to)" -eq "$($r.Version)" -and [math]::Abs(([datetime]$_.at - [datetime]$r.At).TotalHours) -lt 3 })[-1]
        if ($x) { $lblRange.Text += "`r`nThe gateway was offline for $(Format-Took $x.offlineSec) for it$(if ($x.steps) { " (doctor --fix $(Format-Took $x.steps.doctor), start-up $(Format-Took $x.steps.start))" }).$(if ($x.steps.doctorSteps) { " Most of doctor's time: $(@($x.steps.doctorSteps | Select-Object -First 2 | ForEach-Object { "$($_.name) $(Format-Took $_.sec)" }) -join ', ')." })" }
        if ($r.Both) { $lblRange.Text += "`r`nMore than one thing changed within a day, so any of them could be the reason." }
        foreach ($row in $r.Rows) {
            $it = New-Object System.Windows.Forms.ListViewItem("$($row.Name)")
            [void]$it.SubItems.Add("$($row.Before)")
            [void]$it.SubItems.Add("$($row.After)")
            [void]$it.SubItems.Add("$($row.Change)")
            $it.ForeColor = $(if ($row.Score -gt 0) { $green } elseif ($row.Score -lt 0) { $red } elseif ($row.Change -eq 'not enough data') { $gray } else { $colorText })
            [void]$grid.Items.Add($it)
        }
        foreach ($x in @($r.NewErrors | Where-Object { $_ })) {
            $it = New-Object System.Windows.Forms.ListViewItem('New error')
            foreach ($c in 'never', "$($x.Count) times", "$($x.Msg)") { [void]$it.SubItems.Add($c) }
            $it.ForeColor = $amber; $it.ToolTipText = "$($x.Msg)"
            [void]$grid.Items.Add($it)
        }
      } catch { Log "IMPACT SELECT ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $st = @{ Run = $null }
    $dlgTimer = New-Object System.Windows.Forms.Timer
    $dlgTimer.Interval = 250
    $dlgTimer.Add_Tick({
      try {
        $run = $st.Run
        if (-not $run -or -not $run.Async.IsCompleted) { return }
        $dlgTimer.Stop()
        try { $run.PS.EndInvoke($run.Async) | Out-Null } catch { Log "IMPACT ERROR: $($_.Exception.Message)" }
        $res = @($run.Output) | Where-Object { $_ -isnot [string] } | Select-Object -Last 1
        $run.PS.Dispose(); $st.Run = $null
        $json = if ($res) { "$($res.Json)".Trim() } else { '' }
        if (-not $json.StartsWith('[')) {
            $lblTop.Text = "Couldn't work it out: $(if ($json) { $json } elseif ($res -and $res.Err) { "$($res.Err)".Trim() } else { 'no output from the watchdog script' })"
            $lblTop.ForeColor = $red
            Log "IMPACT ERROR: json='$json' err='$(if ($res) { $res.Err })'"
            return
        }
        $arr = ConvertFrom-Json $json
        $n = 0
        foreach ($r in $arr) {
            $n++
            $early = [double]$r.After.Days -lt 2
            $it = New-Object System.Windows.Forms.ListViewItem((& $fmtT $r.At))
            [void]$it.SubItems.Add($(if ("$($r.Change)") { "$($r.Change)" } elseif ($r.From) { "$($r.From) -> $($r.Version)" } else { "$($r.Version)" }))
            [void]$it.SubItems.Add(("{0:N1}" -f [double]$r.After.Days))
            $changed = @($r.Rows | Where-Object { $_.Score -ne 0 -or $_.Change -like '*, but the PC was*' } | ForEach-Object { "$($_.Name.ToLower()) $($_.Change)" })
            [void]$it.SubItems.Add("$($r.Verdict)$(if ($early) { ' (too early to tell)' })$(if ($changed) { ': ' + ($changed -join ', ') })")
            $it.ForeColor = $(if ($early) { $gray } elseif ($r.Verdict -eq 'better') { $green } elseif ($r.Verdict -eq 'worse') { $red } elseif ($r.Verdict -eq 'mixed') { $amber } else { $colorText })
            $it.Tag = $r
            [void]$lv.Items.Insert(0, $it)   # newest first
        }
        if ($n) {
            $lblTop.Text = "Each change of OpenClaw, Node.js or the gateway's speed ($n found), comparing the week before it with the days since (up to a week, or until the next change). Select one for the numbers."
            $lv.Items[0].Selected = $true
        } else {
            $lblTop.Text = "No OpenClaw version changes found yet. The watchdog notes each one (and so does this tool's upgrade log); results show up here after the next upgrade."
        }
      } catch { Log "IMPACT TIMER ERROR: $($_.Exception.Message)"; $dlgTimer.Stop(); $lblTop.Text = "Error: $($_.Exception.Message)" }
    }.GetNewClosure())

    $dlg.Add_Shown({
      try {
        if (-not (Test-Path -LiteralPath $wd -PathType Leaf) -or -not (Select-String -LiteralPath $wd -Pattern 'ImpactOnly' -SimpleMatch -Quiet)) {
            $lblTop.Text = "The watchdog script at $wd is missing or older than v1.13.0. Reinstall the watchdog (Settings, or the installer) to see upgrade results."
            $lblTop.ForeColor = $red
            return
        }
        $st.Run = Start-BackgroundScript -ScriptText $impactSrc -ArgumentList @($wd, $runLogFile)
        $dlgTimer.Start()
      } catch { Log "IMPACT START ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $dlg.Add_FormClosed({ $dlgTimer.Stop(); $dlgTimer.Dispose() }.GetNewClosure())

    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}

# ---- What Froze It (v1.19.0) -------------------------------------------------------------------
# The last 7 days' freezes with the reason for each, and the switch for the most common one.
function Show-FreezeCauses {
    $fz = Get-FreezeHistory 7
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Upgrade Tool for OpenClaw - What froze it"
    $dlg.Size = New-Object System.Drawing.Size(860, 660)
    $dlg.MinimumSize = New-Object System.Drawing.Size(720, 580)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }
    $mk = {
        param($type, $x, $y, $w, $h, $anchor, $text)
        $c = New-Object "System.Windows.Forms.$type"
        $c.Location = New-Object System.Drawing.Point($x, $y)
        $c.Size = New-Object System.Drawing.Size($w, $h)
        $c.Anchor = $anchor
        if ($null -ne $text) { $c.Text = $text }
        $dlg.Controls.Add($c)
        $c
    }
    $gray = [System.Drawing.Color]::Gray; $amber = [System.Drawing.Color]::FromArgb(255, 170, 60, 0)

    $lblTop = & $mk Label 15 12 815 20 "Top, Left, Right" $(if ($fz.Episodes.Count) { "Last 7 days: frozen $(Format-Minutes ($fz.Sec / 60)) in $($fz.Episodes.Count) stretch$(if ($fz.Episodes.Count -ne 1) { 'es' }) (45+ seconds of freezes in 5 minutes)" } else { "Last 7 days: no freezes worth explaining (45+ seconds in 5 minutes)" })
    $lblTop.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)

    $lblSpeed = & $mk Label 15 38 610 34 "Top, Left, Right" ''
    $btnSpeed = & $mk Button 640 38 190 28 "Top, Right" ''
    Set-FlatButtonStyle $btnSpeed
    $showSpeed = {
        $p = Get-GatewaySpeedState $TaskName
        $lblSpeed.Text = $p.Text; $lblSpeed.ForeColor = $(if ($p.Low) { $amber } else { $colorText })
        $btnSpeed.Text = $(if ($p.Kept) { "Back to Windows' way..." } else { 'Give it full speed...' })
        $btnSpeed.Tag = $(if ($p.Kept) { 'Background' } else { 'Full' }); $btnSpeed.Enabled = $p.Known
    }.GetNewClosure()
    & $showSpeed
    $btnSpeed.Add_Click({ try { if (Request-GatewaySpeed "$($btnSpeed.Tag)" $dlg) { & $showSpeed } } catch { Log "GATEWAY SPEED ERROR: $($_.Exception.Message)" } }.GetNewClosure())

    $lvWhy = & $mk ListView 15 78 815 146 "Top, Left, Right" $null
    $lvWhy.View = "Details"; $lvWhy.FullRowSelect = $true; $lvWhy.HeaderStyle = "Nonclickable"
    foreach ($c in @(@('Reason', 220), @('Frozen', 80), @('Share', 60), @('Mostly', 430))) { [void]$lvWhy.Columns.Add($c[0], $c[1]) }
    foreach ($r in $fz.Reasons) {
        $it = New-Object System.Windows.Forms.ListViewItem($r.Name)
        [void]$it.SubItems.Add((Format-Minutes ($r.Sec / 60)))
        [void]$it.SubItems.Add(("{0:N0}%" -f (100 * $r.Sec / $fz.Sec)))
        [void]$it.SubItems.Add($(if ($r.Who) { $r.Who -join ', ' } elseif (-not $r.Code) { 'from before the watchdog looked into it (v1.19.0)' } else { '' }))
        if (-not $r.Code) { $it.ForeColor = $gray }
        [void]$lvWhy.Items.Add($it)
    }

    $lv = & $mk ListView 15 232 815 218 "Top, Bottom, Left, Right" $null
    $lv.View = "Details"; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false
    foreach ($c in @(@('When', 190), @('Frozen', 80), @('Reason', 190), @('Details', 330))) { [void]$lv.Columns.Add($c[0], $c[1]) }
    foreach ($e in @($fz.Episodes | Sort-Object Start -Descending)) {
        $it = New-Object System.Windows.Forms.ListViewItem("$($e.Start.ToString('ddd MMM d, h:mm')) - $($e.End.ToString('h:mm tt'))")
        [void]$it.SubItems.Add((Format-Minutes ($e.Sec / 60)))
        [void]$it.SubItems.Add((Get-FreezeName $e.Code))
        [void]$it.SubItems.Add($e.Text)
        if (-not $e.Code) { $it.ForeColor = $gray }
        $it.Tag = $e
        [void]$lv.Items.Add($it)
    }

    $txt = & $mk TextBox 15 458 815 104 "Bottom, Left, Right" ''
    $txt.Multiline = $true; $txt.ReadOnly = $true; $txt.ScrollBars = "Vertical"; $txt.BackColor = [System.Drawing.Color]::White
    $lv.Add_SelectedIndexChanged({
      try {
        if ($lv.SelectedItems.Count -eq 0) { $txt.Text = ''; return }
        $e = $lv.SelectedItems[0].Tag; $l = @("Frozen $(Format-Minutes ($e.Sec / 60)) between $($e.Start.ToString('h:mm tt')) and $($e.End.ToString('h:mm tt')).", ''); $last = $null
        foreach ($r in $e.Runs) {
            $t = $(if ($r.Text) { $r.Text } else { "The reason wasn't recorded." })
            if ($t -ne $last) { $l += "$($r.T.ToString('h:mm tt')): frozen $([math]::Round($r.Sec)) s of the last 5 min. $t"; $last = $t }
        }
        $txt.Text = $l -join "`r`n"
      } catch { Log "WHAT FROZE IT SELECT ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $lblNote = & $mk Label 15 574 430 36 "Bottom, Left, Right" "The watchdog works the reason out within 5 minutes of a freeze."
    $lblNote.ForeColor = [System.Drawing.Color]::DimGray
    # Only a processor with fast and slow cores has something to find out.
    if ([OCTool.Speed]::SlowCores()) {
        $btnTest = & $mk Button 473 576 115 28 "Bottom, Right" "Test This PC"
        Set-FlatButtonStyle $btnTest
        $toolTip.SetToolTip($btnTest, 'Measures which cores Windows gives a background program here, and what full speed changes. Takes about 15 seconds.')
        $note = $lblNote.Text; $st = @{ Run = $null }; $testTimer = New-Object System.Windows.Forms.Timer; $testTimer.Interval = 400
        $testTimer.Add_Tick({
          try {
            if (-not $st.Run -or -not $st.Run.Async.IsCompleted) { return }
            $testTimer.Stop(); $run = $st.Run; $st.Run = $null
            try { $run.PS.EndInvoke($run.Async) | Out-Null } catch {}
            $o = @($run.Output)[-1]; $run.PS.Dispose()
            $btnTest.Enabled = $true; $lblNote.Text = $note
            if ($o -is [string] -or -not $o) { Log "SPEED TEST ERROR: $o"; [void][System.Windows.Forms.MessageBox]::Show($dlg, "The test didn't work: $o", "Speed test", "OK", "Warning"); return }
            $m = Format-SpeedTest $o; Log "Speed test: $m"; & $showSpeed; $s = Get-GatewaySpeedState $TaskName
            if ([double]$o.asIs.fast -lt 50) { $m += " How much more depends on what else is running at the time.`n`n" + $(if ($s.Kept) { 'The gateway already runs at full speed.' } else { "OpenClaw's gateway is a background program like that. 'Give it full speed' changes it." }) }
            [void][System.Windows.Forms.MessageBox]::Show($dlg, $m, "Speed test", "OK", "Information")
          } catch { Log "SPEED TEST ERROR: $($_.Exception.Message)"; $btnTest.Enabled = $true }
        }.GetNewClosure())
        $btnTest.Add_Click({
            $btnTest.Enabled = $false; $lblNote.Text = 'Testing: about 15 seconds...'
            $st.Run = Start-BackgroundScript -ScriptText ("param(`$Beside)`r`n" + $watchdogCallSrc + "`r`ntry { Invoke-WatchdogScript '-SpeedTest' '`$SpeedTest' `$Beside } catch { `$_.Exception.Message }") -ArgumentList @($PSScriptRoot)
            $testTimer.Start()
        }.GetNewClosure())
        $dlg.Add_FormClosed({ $testTimer.Dispose() }.GetNewClosure())
    }
    $btnDig = & $mk Button 594 576 115 28 "Bottom, Right" "Daily Digests"
    $btnDig.Add_Click({ try { Show-DigestViewer } catch { Log "DIGEST VIEWER ERROR: $($_.Exception.Message)" } })
    $btnClose = & $mk Button 715 576 115 28 "Bottom, Right" "Close"
    $btnClose.DialogResult = "Cancel"; $dlg.CancelButton = $btnClose
    Set-FlatButtonStyle $btnDig; Set-FlatButtonStyle $btnClose
    if ($lv.Items.Count) { $lv.Items[0].Selected = $true }
    else { $txt.Text = $(if (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.openclaw\logs\stall-history.csv')) { 'Nothing to show. That is a good sign.' } else { "The watchdog hasn't recorded anything yet. It needs to be installed and turned on." }) }

    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
}

# ---- Plugin Times (v1.13.0) --------------------------------------------------------------------
# How long each plugin takes to load at gateway start-up (from the watchdog's daily digests), and a
# test that turns one plugin off, restarts the gateway and times the start-up without it.
# Plugins load side by side, so the plugins that finish together with the slowest one are often
# just waiting behind it (2026-12-17: duckduckgo, discord and xai all "took" ~204 s, held up by
# discord's 6,000 files) -- the per-plugin numbers point at suspects, the test proves it.
$pluginTestFile = Join-Path $env:USERPROFILE '.openclaw\plugin-test.json'

function Get-PluginTimes([int]$LastStarts = 10) {
    $dir = Join-Path $env:USERPROFILE '.openclaw\logs\daily'
    $starts = New-Object System.Collections.ArrayList
    if (Test-Path -LiteralPath $dir -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'openclaw-*.json' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 30)) {
            try { $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json } catch { continue }
            foreach ($s in @($j.starts)) { if ($s -and $s.ready) { [void]$starts.Add($s) } }
        }
    }
    $recent = @($starts | Sort-Object { [string]$_.ready } -Descending | Select-Object -First $LastStarts)
    $per = @{}; $full = 0
    foreach ($s in $recent) {
        $map = @{}
        if ($s.PSObject.Properties['allPlugins'] -and $s.allPlugins) {
            $full++
            foreach ($p in $s.allPlugins.PSObject.Properties) { $map[$p.Name] = [double]$p.Value }
        } else {
            foreach ($p in @($s.plugins)) { if ($p -and $p.name) { $map["$($p.name)"] = [double]$p.sec } }
        }
        foreach ($k in $map.Keys) {
            if (-not $per.ContainsKey($k)) { $per[$k] = New-Object System.Collections.ArrayList }
            [void]$per[$k].Add($map[$k])
        }
    }
    $rows = @(foreach ($k in $per.Keys) {
        $v = @($per[$k] | Sort-Object)
        $med = if ($v.Count % 2) { $v[[math]::Floor($v.Count / 2)] } else { ($v[$v.Count / 2 - 1] + $v[$v.Count / 2]) / 2 }
        [pscustomobject]@{ Id = $k; Median = [double]$med; Max = [double]$v[-1]; Seen = $v.Count }
    })
    $secs = @($recent | Select-Object -First 5 | ForEach-Object { [double]$_.seconds } | Sort-Object)
    $typ = $null
    if ($secs.Count) { $typ = if ($secs.Count % 2) { $secs[[math]::Floor($secs.Count / 2)] } else { ($secs[$secs.Count / 2 - 1] + $secs[$secs.Count / 2]) / 2 } }
    [pscustomobject]@{ Starts = $recent; Rows = @($rows | Sort-Object Median -Descending); FullData = $full; TypicalSec = $typ; TypicalN = $secs.Count }
}

function Format-StartSec($s) { if ($null -eq $s -or "$s" -eq '') { '-' } elseif ([double]$s -lt 60) { "{0:N1} s" -f [double]$s } else { "{0}m {1:00}s" -f [math]::Floor([double]$s / 60), ([math]::Round([double]$s) % 60) } }

function Get-PluginTests {
    try { if (Test-Path -LiteralPath $pluginTestFile -PathType Leaf) { return @((Get-Content -LiteralPath $pluginTestFile -Raw | ConvertFrom-Json).tests) } } catch {}
    @()
}
function Save-PluginTests($tests) {
    $keep = @($tests | Select-Object -Last 20)
    Set-Content -LiteralPath $pluginTestFile -Value (ConvertTo-Json -InputObject ([ordered]@{ tests = $keep }) -Depth 4) -Encoding UTF8
}

# One background job for both directions: turn the plugin off/on, restart the gateway, wait for
# OpenClaw to log the end of its start-up, and report how long it took (__STARTUP__:<sec>|<top 3>).
$pluginJobScriptText = "param(`$PluginId, `$Action)`r`n" + $invokeOpenClawCommandSrc + @'
function Out($m) { Write-Output $m }
$verb = if ($Action -eq 'on') { 'enable' } else { 'disable' }
Out "Turning the '$PluginId' plugin $Action ('openclaw plugins $verb $PluginId')..."
$r = Invoke-OpenClawCommand "plugins $verb $PluginId" 180
$r.Output -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { Out "  $_" }
if (-not $r.Success) {
    Out "Couldn't turn it $Action (exit code $($r.ExitCode)). Nothing else was changed."
    Out "__RESULT__:FAIL"
    return
}
Out "__PLUGINSTATE__:changed"
Out "Pausing the gateway watchdog so it doesn't restart the gateway mid-test..."
$weDisabledWatchdog = Suspend-GatewayWatchdog 'the plugin test'
try {
    $restartAt = Get-Date
    Out "Restarting the gateway ('openclaw gateway restart')..."
    $r = Invoke-OpenClawCommand "gateway restart" 300
    $r.Output -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { Out "  $_" }
    Out "Waiting for the gateway to listen on port 18789..."
    Wait-GatewayPort 300 2400 $false
    if (-not $script:GatewayUp) { Out "The gateway didn't come back up -- see above."; Out "__RESULT__:FAIL"; return }
    Out "Gateway is listening. Waiting for OpenClaw to log the end of its start-up..."
    $deadline = (Get-Date).AddMinutes(30); $found = $null; $lastNote = Get-Date
    while (-not $found -and (Get-Date) -lt $deadline) {
        $f = Get-ChildItem "$env:USERPROFILE\.openclaw\tmp\openclaw" -Filter 'openclaw-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($f) {
            $plugins = @{}
            foreach ($line in @(Get-Content -LiteralPath $f.FullName -Tail 4000 -ErrorAction SilentlyContinue)) {
                if ($line -notmatch '"date":"([^"]+)"') { continue }
                try { $t = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal').ToLocalTime() } catch { continue }
                if ($t -lt $restartAt) { continue }
                if ($line.Contains('"1":"loading configuration')) { $plugins = @{}; continue }
                if ($line -match 'plugins\.gateway-load\.plugin\.([\w.-]+) .*?loadAndRegisterMs=([\d.]+)') { $plugins[$Matches[1]] = [double]$Matches[2] / 1000; continue }
                if ($line -match '"1":"startup phase: ready [\d.]+ms total=([\d.]+)ms') { $found = [pscustomobject]@{ Sec = [double]$Matches[1] / 1000; Plugins = $plugins } }
            }
        }
        if (-not $found) {
            if (((Get-Date) - $lastNote).TotalSeconds -ge 60) { $lastNote = Get-Date; Out ("  ...still starting ({0:N0} min since the restart)" -f ((Get-Date) - $restartAt).TotalMinutes) }
            Start-Sleep -Seconds 10
        }
    }
    if ($found) {
        $top = @($found.Plugins.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { "{0} {1:N0} s" -f $_.Key, $_.Value }) -join ', '
        Out ("Start-up took {0}m {1:00}s{2}." -f [math]::Floor($found.Sec / 60), ([math]::Round($found.Sec) % 60), $(if ($top) { " (slowest plugins: $top)" } else { '' }))
        Out "__STARTUP__:$([math]::Round($found.Sec))|$top"
    } else {
        Out "The gateway is up, but OpenClaw's log didn't show the end of its start-up within 30 minutes, so there's no time to report."
    }
    Out "__RESULT__:OK"
} finally {
    if ($weDisabledWatchdog) { Out "Turning the gateway watchdog back on..."; Resume-GatewayWatchdog }
}
'@

function Start-PluginJob([string]$Id, [string]$Action) {
    $pt = Get-PluginTimes
    $tests = @(Get-PluginTests)
    $tests += [pscustomobject]@{ plugin = $Id; action = $Action; startedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
                                 baselineSec = $pt.TypicalSec; baselineN = $pt.TypicalN; resultSec = $null; slowest = ''; changed = $false; done = $false }
    Save-PluginTests $tests
    $script:pluginJob = [pscustomobject]@{ Id = $Id; Action = $Action; Base = $pt.TypicalSec; BaseN = $pt.TypicalN }
    $script:pluginJobStartup = $null; $script:pluginJobChanged = $false
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = $(if ($Action -eq 'off') { "Plugin test: timing a start-up without $Id..." } else { "Plugin test: turning $Id back on..." })
    $lblStatus.ForeColor = $colorText
    $script:jobKind = "plugintest"
    Write-RunMarker "==== Plugin test started: $Id $Action ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $pluginJobScriptText -ArgumentList @($Id, $Action)
    $script:timer.Start()   # the main window's job timer (not a dialog's)
}

# Called when the plugin job finishes: record the result, show it, and (after a test) offer to
# turn the plugin back on -- a test must never leave a plugin off without saying so.
function Complete-PluginJob {
    $j = $script:pluginJob; $script:pluginJob = $null
    if (-not $j) { return }
    $sec = $null; $slow = ''
    if ($script:pluginJobStartup -and $script:pluginJobStartup -match '^(\d+)\|(.*)$') { $sec = [double]$Matches[1]; $slow = $Matches[2] }
    $changed = [bool]$script:pluginJobChanged
    try {
        $tests = @(Get-PluginTests)
        if ($tests.Count) {
            $t = $tests[-1]
            if ($t.plugin -eq $j.Id -and $t.action -eq $j.Action -and -not $t.done) {
                $t.resultSec = $sec; $t.slowest = $slow; $t.changed = $changed; $t.done = $true
                Save-PluginTests $tests
            }
        }
    } catch { Log "PLUGIN TEST SAVE ERROR: $($_.Exception.Message)" }
    Log "Plugin test: $($j.Id) $($j.Action) changed=$changed startup=$sec base=$($j.Base)"
    if (-not $changed) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "Couldn't turn $($j.Id) $($j.Action) -- nothing was changed. The log has OpenClaw's message.", "Plugin test", "OK", "Warning")
        return
    }
    if ($j.Action -eq 'off') {
        $res = if ($null -ne $sec) {
            $line = "Gateway start-up without $($j.Id): $(Format-StartSec $sec)."
            if ($null -ne $j.Base) {
                $d = [double]$j.Base - $sec
                $line += "`nTypical with it on: $(Format-StartSec $j.Base) (median of the last $($j.BaseN) start-ups)."
                $line += "`n" + $(if ([math]::Abs($d) -lt [math]::Max(30, 0.15 * [double]$j.Base)) { "About the same -- $($j.Id) isn't what makes start-ups slow." }
                                  elseif ($d -gt 0) { "$(Format-StartSec $d) faster without it." } else { "$(Format-StartSec (-$d)) slower without it -- start-ups vary; this one wasn't held up by $($j.Id)." })
            }
            if ($slow) { $line += "`nSlowest plugins this time: $slow." }
            $line
        } else { "The gateway restarted with $($j.Id) off, but its start-up time couldn't be read from OpenClaw's log -- see the log." }
        $ans = [System.Windows.Forms.MessageBox]::Show($form, "$res`n`n$($j.Id) is OFF now. Turn it back on? That restarts the gateway again.`n`nYes: turn it back on now.`nNo: keep it off for now (turn it back on any time from Plugin Times).", "Plugin test result", "YesNo", "Question")
        if ($ans -eq 'Yes') { Start-PluginJob $j.Id 'on' }
        else { Append-Log "$($j.Id) is still OFF. Turn it back on from Plugin Times when you want it." }
    } else {
        [void][System.Windows.Forms.MessageBox]::Show($form, "$($j.Id) is back on.$(if ($null -ne $sec) { " Start-up with it: $(Format-StartSec $sec)." })", "Plugin test", "OK", "Information")
    }
}

function Show-PluginTimes {
    $pt = Get-PluginTimes
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "OpenClaw Plugin Times"
    $dlg.Size = New-Object System.Drawing.Size(860, 640)
    $dlg.MinimumSize = New-Object System.Drawing.Size(700, 480)
    $dlg.StartPosition = "CenterParent"
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblTop = New-Object System.Windows.Forms.Label
    $lblTop.Location = New-Object System.Drawing.Point(15, 12)
    $lblTop.Size = New-Object System.Drawing.Size(815, 20)
    $lblTop.Anchor = "Top, Left, Right"
    $lblTop.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
    $last = @($pt.Starts)[0]
    $lblTop.Text = $(if ($last) { "Last start-up: $(Format-StartSec $last.seconds) ($(([datetime]$last.ready).ToString('MMM d h:mm tt'))). Typical: $(Format-StartSec $pt.TypicalSec) (median of the last $($pt.TypicalN))." }
                     else { "No gateway start-ups recorded yet. The watchdog records each one (upgrade tool v1.11.0 and later)." })
    $dlg.Controls.Add($lblTop)

    $lblWhy = New-Object System.Windows.Forms.Label
    $lblWhy.Location = New-Object System.Drawing.Point(15, 36)
    $lblWhy.Size = New-Object System.Drawing.Size(815, 34)
    $lblWhy.Anchor = "Top, Left, Right"
    $lblWhy.ForeColor = [System.Drawing.Color]::DimGray
    $lblWhy.Text = "Plugins load side by side, so plugins that finish together with the slowest one are often just waiting behind it. The real measure is a start-up without it: select a plugin and click Test."
    $dlg.Controls.Add($lblWhy)

    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point(15, 74)
    $lv.Size = New-Object System.Drawing.Size(815, 400)
    $lv.Anchor = "Top, Bottom, Left, Right"
    $lv.View = "Details"; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false
    [void]$lv.Columns.Add("Plugin", 170)
    [void]$lv.Columns.Add("On", 45)
    [void]$lv.Columns.Add("Source", 95)
    [void]$lv.Columns.Add("Typical load", 90)
    [void]$lv.Columns.Add("Slowest", 80)
    [void]$lv.Columns.Add("Start-ups", 70)
    [void]$lv.Columns.Add("Last test", 240)
    $dlg.Controls.Add($lv)

    $lblFoot = New-Object System.Windows.Forms.Label
    $lblFoot.Location = New-Object System.Drawing.Point(15, 480)
    $lblFoot.Size = New-Object System.Drawing.Size(815, 48)
    $lblFoot.Anchor = "Left, Right, Bottom"
    $lblFoot.ForeColor = [System.Drawing.Color]::DimGray
    $lblFoot.Text = "From the last $(@($pt.Starts).Count) start-up(s) in the watchdog's daily digests." + $(if ($pt.FullData -lt @($pt.Starts).Count) { " Before upgrade tool v1.13.0 only the 5 slowest plugins of each start-up were kept, so other plugins show '-' until the next start-up." } else { '' }) + " Checking which plugins are on..."
    $dlg.Controls.Add($lblFoot)

    $btnTest = New-Object System.Windows.Forms.Button
    $btnTest.Location = New-Object System.Drawing.Point(15, 540)
    $btnTest.Size = New-Object System.Drawing.Size(300, 30)
    $btnTest.Anchor = "Left, Bottom"
    $btnTest.Text = "Test start-up without it..."
    $btnTest.Enabled = $false
    $dlg.Controls.Add($btnTest)
    Set-FlatButtonStyle $btnTest -Primary $true

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Location = New-Object System.Drawing.Point(735, 540)
    $btnClose.Size = New-Object System.Drawing.Size(95, 30)
    $btnClose.Anchor = "Right, Bottom"
    $btnClose.Text = "Close"
    $btnClose.DialogResult = "Cancel"
    $dlg.Controls.Add($btnClose)
    $dlg.CancelButton = $btnClose
    Set-FlatButtonStyle $btnClose

    $st = @{ Run = $null; Info = @{}; Listed = $false }
    $lastTests = @{}
    foreach ($t in @(Get-PluginTests)) { if ($t.done -and $t.action -eq 'off') { $lastTests["$($t.plugin)"] = $t } }
    $testText = {
        param($t)
        if (-not $t) { return '' }
        $when = try { ([datetime]$t.startedAt).ToString('MMM d') } catch { '' }
        if ($null -eq $t.resultSec -or "$($t.resultSec)" -eq '') { return "$when -- no time measured" }
        "$when -- $(Format-StartSec $t.resultSec) without it$(if ($null -ne $t.baselineSec -and "$($t.baselineSec)" -ne '') { " (typical $(Format-StartSec $t.baselineSec))" })"
    }.GetNewClosure()

    $fill = {
        $sel = if ($lv.SelectedItems.Count) { $lv.SelectedItems[0].Tag.Id } else { $null }
        $lv.BeginUpdate()
        $lv.Items.Clear()
        $seen = @{}
        $rows = New-Object System.Collections.ArrayList
        foreach ($r in $pt.Rows) { [void]$rows.Add($r); $seen[$r.Id] = $true }
        # Plugins that are on but never showed up in the timings (loaded in under the digest's cut-off).
        foreach ($k in @($st.Info.Keys | Sort-Object)) { if (-not $seen[$k] -and $st.Info[$k].Enabled) { [void]$rows.Add([pscustomobject]@{ Id = $k; Median = $null; Max = $null; Seen = 0 }) } }
        # Plugins that are off (e.g. mid-test) -- listed so they can be turned back on.
        foreach ($k in @($st.Info.Keys | Sort-Object)) { if (-not $seen[$k] -and -not $st.Info[$k].Enabled -and $lastTests[$k]) { [void]$rows.Add([pscustomobject]@{ Id = $k; Median = $null; Max = $null; Seen = 0 }) } }
        foreach ($r in $rows) {
            $info = $st.Info[$r.Id]
            $it = New-Object System.Windows.Forms.ListViewItem($r.Id)
            [void]$it.SubItems.Add($(if (-not $st.Listed) { '...' } elseif (-not $info) { '?' } elseif ($info.Enabled) { 'on' } else { 'OFF' }))
            [void]$it.SubItems.Add($(if ($info) { $(if ($info.Origin -eq 'bundled') { 'built in' } elseif ($info.Origin) { 'installed' } else { '' }) } else { '' }))
            [void]$it.SubItems.Add((Format-StartSec $r.Median))
            [void]$it.SubItems.Add((Format-StartSec $r.Max))
            [void]$it.SubItems.Add($(if ($r.Seen) { "$($r.Seen)" } else { '-' }))
            [void]$it.SubItems.Add((& $testText $lastTests[$r.Id]))
            if ($info -and -not $info.Enabled) { $it.ForeColor = [System.Drawing.Color]::DarkRed }
            elseif ($null -ne $r.Median -and $null -ne $pt.TypicalSec -and $r.Median -ge 0.25 * [double]$pt.TypicalSec) { $it.ForeColor = [System.Drawing.Color]::FromArgb(255, 170, 60, 0) }
            $it.Tag = [pscustomobject]@{ Id = $r.Id; Info = $info }
            [void]$lv.Items.Add($it)
            if ($sel -and $r.Id -eq $sel) { $it.Selected = $true }
        }
        $lv.EndUpdate()
    }.GetNewClosure()

    $onSel = {
        if ($lv.SelectedItems.Count -eq 0 -or -not $st.Listed) { $btnTest.Enabled = $false; $btnTest.Text = "Test start-up without it..."; return }
        $tag = $lv.SelectedItems[0].Tag
        if ($tag.Info -and -not $tag.Info.Enabled) { $btnTest.Text = "Turn $($tag.Id) back on..."; $btnTest.Enabled = $true }
        elseif ($tag.Info) { $btnTest.Text = "Test start-up without $($tag.Id)..."; $btnTest.Enabled = $true }
        else { $btnTest.Text = "Test start-up without it..."; $btnTest.Enabled = $false }
    }.GetNewClosure()
    $lv.Add_SelectedIndexChanged({ try { & $onSel } catch { Log "PLUGIN TIMES SELECT ERROR: $($_.Exception.Message)" } }.GetNewClosure())

    $btnTest.Add_Click({
      try {
        if ($lv.SelectedItems.Count -eq 0) { return }
        $tag = $lv.SelectedItems[0].Tag
        $id = $tag.Id
        if ($tag.Info -and -not $tag.Info.Enabled) {
            $ok = [System.Windows.Forms.MessageBox]::Show($dlg, "Turn the $id plugin back on?`n`nThis runs 'openclaw plugins enable $id' and restarts the gateway. The gateway is offline until it has started again (recently about $(Format-StartSec $pt.TypicalSec)).", "Turn plugin back on", "OKCancel", "Question")
            if ($ok -ne 'OK') { return }
            $dlg.Tag = "on|$id"; $dlg.Close(); return
        }
        $what = if ($id -eq 'discord') { " For Discord, messages to your bot won't reach OpenClaw while it's off." } else { '' }
        $msg = "Test a gateway start-up without the $id plugin?`n`n" +
               "1. Turns $id off ('openclaw plugins disable $id').`n" +
               "2. Restarts the gateway and times the start-up. The gateway is offline until it's up again$(if ($null -ne $pt.TypicalSec) { " (recently about $(Format-StartSec $pt.TypicalSec))" }).`n" +
               "3. Shows the result and asks whether to turn $id back on (another restart) or keep it off.`n`n" +
               "While $id is off, whatever it provides stops working.$what The watchdog is paused during the test."
        $ok = [System.Windows.Forms.MessageBox]::Show($dlg, $msg, "Test start-up without $id", "OKCancel", "Question")
        if ($ok -ne 'OK') { return }
        $dlg.Tag = "off|$id"; $dlg.Close()
      } catch { Log "PLUGIN TEST CLICK ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $dlgTimer = New-Object System.Windows.Forms.Timer
    $dlgTimer.Interval = 250
    $dlgTimer.Add_Tick({
      try {
        $run = $st.Run
        if (-not $run -or -not $run.Async.IsCompleted) { return }
        $dlgTimer.Stop()
        try { $run.PS.EndInvoke($run.Async) | Out-Null } catch {}
        $res = @($run.Output) | Where-Object { $_ -isnot [string] } | Select-Object -Last 1
        $run.PS.Dispose(); $st.Run = $null
        $txt = if ($res) { "$($res.Output)" } else { '' }
        $i = $txt.IndexOf('{')
        $plugins = $null
        if ($i -ge 0) { try { $plugins = ($txt.Substring($i) | ConvertFrom-Json).plugins } catch { Log "PLUGIN LIST PARSE ERROR: $($_.Exception.Message)" } }
        if ($plugins) {
            foreach ($p in @($plugins)) { $st.Info["$($p.id)"] = [pscustomobject]@{ Enabled = [bool]$p.enabled; Origin = "$($p.origin)"; Name = "$($p.name)" } }
            $st.Listed = $true
            $on = @($plugins | Where-Object { $_.enabled }).Count
            $lblFoot.Text = $lblFoot.Text -replace ' Checking which plugins are on\.\.\.$', " $on of $(@($plugins).Count) plugins are on."
        } else {
            $lblFoot.Text = $lblFoot.Text -replace ' Checking which plugins are on\.\.\.$', " Couldn't list OpenClaw's plugins ('openclaw plugins list' failed), so testing is off."
        }
        & $fill
        & $onSel
      } catch { Log "PLUGIN TIMES TIMER ERROR: $($_.Exception.Message)"; $dlgTimer.Stop() }
    }.GetNewClosure())

    $dlg.Add_Shown({
      try {
        & $fill
        $st.Run = Start-BackgroundScript -ScriptText ($invokeOpenClawCommandSrc + "`r`n[pscustomobject]@{ Output = (Invoke-OpenClawCommand 'plugins list --json' 90).Output }`r`n") -ArgumentList @()
        $dlgTimer.Start()
      } catch { Log "PLUGIN TIMES START ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())
    $dlg.Add_FormClosed({ $dlgTimer.Stop(); $dlgTimer.Dispose() }.GetNewClosure())

    Limit-ToScreen $dlg
    [void]$dlg.ShowDialog($form)
    $tagOut = "$($dlg.Tag)"
    $dlg.Dispose()
    if ($tagOut -match '^(on|off)\|(.+)$') { Start-PluginJob $Matches[2] $Matches[1] }
}

$btnDiagnose.Add_Click({ try { Show-DiagnoseDialog } catch { Log "DIAGNOSE ERROR: $($_.Exception.Message)" } })
$linkSecurity.Add_Click({ try { Show-DiagnoseDialog 'security' } catch { Log "SECURITY CHECK ERROR: $($_.Exception.Message)" } })
$btnReport.Add_Click({ try { Show-UpstreamReport } catch { Log "REPORT ERROR: $($_.Exception.Message)" } })
$linkNode.Add_LinkClicked({ try { if ($linkNode.Enabled) { Show-NodeUpdate } } catch { Log "NODE UPDATE ERROR: $($_.Exception.Message)" } })
$btnPluginTimes.Add_Click({ try { Show-PluginTimes } catch { Log "PLUGIN TIMES ERROR: $($_.Exception.Message)" } })

$btnUpgrade.Add_Click({
  try {
    if ($script:openClawMissing -or $script:openClawNew) { Show-InstallOpenClaw; return }
    $to = Get-UpgradeTarget; $cv = ConvertTo-PlainVersion $lblCurrent.Text; $lv = ConvertTo-PlainVersion $script:lineVersion
    if ($to -eq 'extended-stable' -and $cv -and $lv -and $cv -gt $lv) {
        [System.Windows.Forms.MessageBox]::Show("There's nothing to upgrade to right now.`n`nThis PC goes with OpenClaw's extended-stable releases. The newest of those is $lv, and you already have $cv. The tool tells you once extended-stable has passed it.`n`nTo go to $lv now, which is a step back, use Rollback. To get the newest release instead, change it in Settings.", "Upgrade", "OK", "Information") | Out-Null
        return
    }
    $pf = Show-PreflightDialog -Target $to -Action "Upgrade"
    if (-not $pf) { return }
    Start-OpenClawJob 'upgrade' $pf.Target $pf.StopOthers $false
  } catch {
    Log "UPGRADE CLICK ERROR: $($_.Exception.Message)"
    Set-Busy $false; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

$btnUpdatePlugins.Add_Click({
  try {
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = "Updating plugins..."
    $script:jobKind = "plugins"
    Write-RunMarker "==== Update Plugins started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $pluginsScriptText -ArgumentList @($TaskName)
    $script:timer.Start()
  } catch {
    Log "PLUGINS CLICK ERROR: $($_.Exception.Message)"
    Set-Busy $false; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

$btnRunDoctor.Add_Click({
  try {
    $stopOthers = Confirm-OtherOpenClawProcesses "doctor --fix"
    if ($null -eq $stopOthers) { return }
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = "Running doctor..."
    $script:jobKind = "doctor"
    Write-RunMarker "==== Run Doctor started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $doctorScriptText -ArgumentList @($TaskName, $stopOthers)
    $script:timer.Start()
  } catch {
    Log "DOCTOR CLICK ERROR: $($_.Exception.Message)"
    Set-Busy $false; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

$btnRestartGateway.Add_Click({
  try {
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = "Restarting gateway..."
    $script:jobKind = "restart"
    Write-RunMarker "==== Restart Gateway started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $restartScriptText -ArgumentList @()
    $script:timer.Start()
  } catch {
    Log "RESTART CLICK ERROR: $($_.Exception.Message)"
    Set-Busy $false; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

# Small modal dialog asking for a target version. Uses DialogResult + AcceptButton/CancelButton
# rather than custom Click handlers, which sidesteps the GetNewClosure() requirement entirely --
# no local variables need to survive into a handler invoked after this function returns.
function Show-RollbackDialog([string]$CurrentVersionText) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Rollback OpenClaw"
    $dlg.Size = New-Object System.Drawing.Size(420, 270)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $dlg.BackColor = $colorBg
    if ($form.Icon) { $dlg.Icon = $form.Icon }

    $lblCur = New-Object System.Windows.Forms.Label
    $lblCur.Location = New-Object System.Drawing.Point(15, 15)
    $lblCur.Size = New-Object System.Drawing.Size(380, 20)
    $lblCur.Text = $CurrentVersionText
    $dlg.Controls.Add($lblCur)

    $lblWarn = New-Object System.Windows.Forms.Label
    $lblWarn.Location = New-Object System.Drawing.Point(15, 40)
    $lblWarn.Size = New-Object System.Drawing.Size(385, 75)
    $lblWarn.Text = "Puts this version in place of the current one, and runs doctor --fix. The next window shows the steps first. Some older versions can't read today's data; then OpenClaw's data from before the upgrade comes back with it, from its backup."
    $dlg.Controls.Add($lblWarn)

    $lblTarget = New-Object System.Windows.Forms.Label
    $lblTarget.Location = New-Object System.Drawing.Point(15, 124)
    $lblTarget.Size = New-Object System.Drawing.Size(130, 20)
    $lblTarget.Text = "Target version:"
    $dlg.Controls.Add($lblTarget)

    # Editable combo, not a plain dropdown: pre-fills with real published versions (newest
    # first) so there's something to pick from instead of guessing a version string from
    # memory, but still accepts free-typed text if the npm lookup is slow/offline or the
    # version you want isn't in the last 15.
    $cmbTarget = New-Object System.Windows.Forms.ComboBox
    $cmbTarget.Location = New-Object System.Drawing.Point(145, 121)
    $cmbTarget.Size = New-Object System.Drawing.Size(150, 20)
    $cmbTarget.DropDownStyle = "DropDown"
    $dlg.Controls.Add($cmbTarget)

    $lblFetching = New-Object System.Windows.Forms.Label
    $lblFetching.Location = New-Object System.Drawing.Point(15, 146)
    $lblFetching.Size = New-Object System.Drawing.Size(385, 18)
    $lblFetching.ForeColor = [System.Drawing.Color]::Gray
    $lblFetching.Font = New-Object System.Drawing.Font("Segoe UI", 8)
    $lblFetching.Text = "loading versions..."
    $dlg.Controls.Add($lblFetching)
    # The version an upgrade by this tool replaced is still here: filled in, since that's usually the one wanted.
    $keptNote = ''
    try {
        $k = "$((Get-Content -LiteralPath "$env:APPDATA\npm\.openclaw-previous\kept.json" -Raw -ErrorAction Stop | ConvertFrom-Json).version)"
        if ($k -match '^\d') { $keptNote = "$k is still on this PC: going back to it needs no download."; $cmbTarget.Text = $k }
    } catch {}

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Location = New-Object System.Drawing.Point(215, 190)
    $btnOk.Size = New-Object System.Drawing.Size(80, 28)
    $btnOk.Text = "Rollback"
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Location = New-Object System.Drawing.Point(300, 190)
    $btnCancel.Size = New-Object System.Drawing.Size(80, 28)
    $btnCancel.Text = "Cancel"
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($btnCancel)

    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel
    # In the background: up to v1.20.0 this window stood still for it, and Cancel had to wait too (up to 10 seconds).
    $ask = @{ Run = $null }
    $askTimer = New-Object System.Windows.Forms.Timer
    $askTimer.Interval = 200
    $askTimer.Add_Tick({
        if (-not $ask.Run.Async.IsCompleted) { return }
        $askTimer.Stop()
        try {
            $ask.Run.PS.EndInvoke($ask.Run.Async) | Out-Null
            $versions = @("$(@($ask.Run.Output) -join '')" | ConvertFrom-Json | ForEach-Object { $_ } | Where-Object { $_ })
            foreach ($v in @($versions | Select-Object -Last 15 | Sort-Object { [version]($_ -replace '[^\d\.].*$','') } -Descending)) { [void]$cmbTarget.Items.Add($v) }
        } catch { Log "VERSION LIST: $($_.Exception.Message)" }
        $lblFetching.Text = $(if ($keptNote) { $keptNote } elseif ($cmbTarget.Items.Count) { '' } else { "(type it: npm's list couldn't be read)" })
    }.GetNewClosure())
    $dlg.Add_Shown({
        $cmbTarget.Focus() | Out-Null
        $ask.Run = Start-BackgroundScript -ScriptText 'try { (& npm.cmd view openclaw versions --json --fetch-timeout=10000 --fetch-retries=0 2>$null) -join "" } catch {}'
        $askTimer.Start()
    }.GetNewClosure())
    $dlg.Add_FormClosed({ $askTimer.Dispose(); if ($ask.Run -and -not $ask.Run.Async.IsCompleted) { try { [void]$ask.Run.PS.BeginStop($null, $null) } catch {} } }.GetNewClosure())

    $result = $dlg.ShowDialog()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK -and $cmbTarget.Text.Trim()) {
        return $cmbTarget.Text.Trim()
    }
    return $null
}

$btnRollback.Add_Click({
  try {
    $picked = Show-RollbackDialog -CurrentVersionText $lblCurrent.Text
    if (-not $picked) { return }
    # The pre-flight window is the confirmation: it spells out the backup + stop + install +
    # doctor --fix + restart sequence, and warns when the target is a downgrade.
    $pf = Show-PreflightDialog -Target $picked -Action "Rollback"
    if (-not $pf) { return }
    Start-OpenClawJob 'rollback' $pf.Target $pf.StopOthers $false $pf.DataFrom
  } catch {
    Log "ROLLBACK CLICK ERROR: $($_.Exception.Message)"
    Set-Busy $false; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

# Runs off the UI thread: `openclaw dashboard` can take 15s+ under gateway DB load, which froze
# the window when it ran inline. Has its own timer rather than the shared job timer because that
# one echoes every output line into the on-screen log, and this output carries a live auth token
# -- the runspace emits only the final browserUrl (or a failure marker), never the raw response.
$portalScriptText = $openClawProcSrc + @'

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "cmd.exe"
$psi.Arguments = "/c openclaw dashboard --no-open --json"
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.CreateNoWindow = $true
$p = New-Object System.Diagnostics.Process
$p.StartInfo = $psi
$started = Get-Date
$p.Start() | Out-Null
$outTask = $p.StandardOutput.ReadToEndAsync()
$errTask = $p.StandardError.ReadToEndAsync()
if (-not $p.WaitForExit(60000)) {
    $null = Stop-ProcessTreeSince $p.Id $started
    try { Start-Process taskkill -ArgumentList "/T","/F","/PID",$p.Id -NoNewWindow -ErrorAction SilentlyContinue } catch {}
    "__PORTAL__:TIMEOUT"
    return
}
$null = Stop-ProcessTreeSince $p.Id $started
$info = $null
foreach ($line in ($outTask.GetAwaiter().GetResult() -split "`r?`n")) {
    if ($line.TrimStart().StartsWith("{")) {
        try { $info = $line | ConvertFrom-Json; break } catch {}
    }
}
if ($info -and $info.browserUrl) { "__PORTAL__:URL:$($info.browserUrl)" } else { "__PORTAL__:FAIL" }
'@

$script:portalRun = $null
$portalTimer = New-Object System.Windows.Forms.Timer
$portalTimer.Interval = 300
$portalTimer.Add_Tick({
  try {
    if (-not $script:portalRun) { return }
    if (-not $script:portalRun.Async.IsCompleted) {
        $secs = [int]((Get-Date) - $script:portalStarted).TotalSeconds
        $lblStatus.Text = "Opening portal... ${secs}s (OpenClaw often takes about 20s)"
        return
    }
    $portalTimer.Stop()
    if (-not $script:bgRun) { Set-Busy $false }
    $result = ""
    try { $script:portalRun.PS.EndInvoke($script:portalRun.Async) | Out-Null } catch {}
    foreach ($o in $script:portalRun.Output) { if ("$o" -like "__PORTAL__:*") { $result = "$o" } }
    $script:portalRun.PS.Dispose()
    $script:portalRun = $null
    if ($result -like "__PORTAL__:URL:*") {
        Start-Process $result.Substring("__PORTAL__:URL:".Length)
        $lblStatus.Text = "Portal opened in your browser."
        $lblStatus.ForeColor = [System.Drawing.Color]::Green
    } elseif ($result -eq "__PORTAL__:TIMEOUT") {
        Log "OPEN PORTAL: dashboard command timed out after 60s"
        $lblStatus.Text = "Portal request timed out -- gateway may be overloaded."
        $lblStatus.ForeColor = [System.Drawing.Color]::Red
    } else {
        $lblStatus.Text = "Could not get a portal URL -- is the gateway up?"
        $lblStatus.ForeColor = [System.Drawing.Color]::Red
    }
  } catch {
    Log "OPEN PORTAL ERROR: $($_.Exception.Message)"
    $lblStatus.Text = "Could not open portal -- see log."
    $lblStatus.ForeColor = [System.Drawing.Color]::Red
    $script:portalRun = $null
    $portalTimer.Stop()
    if (-not $script:bgRun) { Set-Busy $false }
  }
  if (-not $script:bgRun) { $btnOpenPortal.Enabled = $true }
})

$btnOpenPortal.Add_Click({
  try {
    if ($script:portalRun) { return }
    # With no gateway to talk to, `openclaw dashboard` runs OpenClaw locally and takes its state
    # lock, which then keeps the gateway from starting (real incident) -- so don't run it at all.
    if (-not (Test-GatewayPort)) {
        $lblStatus.Text = "Gateway isn't running -- start it with Restart Gateway, then try again."
        $lblStatus.ForeColor = [System.Drawing.Color]::DarkOrange
        Log "Open Portal skipped: nothing listening on 18789"
        return
    }
    $btnOpenPortal.Enabled = $false
    $lblStatus.Text = "Opening portal..."
    $lblStatus.ForeColor = [System.Drawing.Color]::Black
    Set-Busy $true $false
    $script:portalStarted = Get-Date
    $script:portalRun = Start-BackgroundScript -ScriptText $portalScriptText -ArgumentList @()
    $portalTimer.Start()
  } catch {
    Log "OPEN PORTAL ERROR: $($_.Exception.Message)"
    $lblStatus.Text = "Could not open portal -- see log."
    $lblStatus.ForeColor = [System.Drawing.Color]::Red
    $script:portalRun = $null
    $btnOpenPortal.Enabled = $true
  }
})

$btnClearCache.Add_Click({
  try {
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "Clear npm's package cache and known-safe OpenClaw leftover files?`n`n- npm cache clean --force`n- old *.bak / migration-backup files under ~\.openclaw`n- old copies of OpenClaw that its own updates left behind (older than a week)`n- the previous OpenClaw version this tool keeps for a quick roll-back (rolling back then downloads it again)`n`nNothing touching live config, sessions, or credentials.",
        "Confirm Clear Cache", "YesNo", "Warning")
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Disable-ActionButtons
    $txtLog.Clear()
    Set-Busy $true
    $lblStatus.Text = "Clearing cache..."
    $script:jobKind = "cache"
    Write-RunMarker "==== Clear Cache started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $clearCacheScriptText -ArgumentList @()
    $script:timer.Start()
  } catch {
    Log "CLEAR CACHE CLICK ERROR: $($_.Exception.Message)"
    Set-Busy $false; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

$timer.Add_Tick({
  try {
    if (-not $script:bgRun) { return }
    $verb = switch ($script:jobKind) {
        "upgrade" { "Upgrade" }
        "plugins" { "Plugin update" }
        "doctor"  { "Doctor" }
        "restart" { "Gateway restart" }
        "rollback" { "Rollback" }
        "cache"   { "Clear Cache" }
        "plugintest" { "Plugin test" }
        "node"    { "Node.js update" }
        "restore" { "Restore" }
        "install" { "Installation" }
        default   { "Job" }
    }
    $out = $script:bgRun.Output
    while ($script:bgRun.NextIndex -lt $out.Count) {
        $line = "$($out[$script:bgRun.NextIndex])"
        $script:bgRun.NextIndex++
        if ($line -like "__RESULT__:*") { $script:jobResult = $line.Substring(11) }
        if ($line -like "FAILED: *") { $script:jobWhy = $line.Substring(8) }
        if ($line -like "__OFFLINE__:*") {
            $script:jobOffline = $line.Substring(12)
        } elseif ($line -like "__CHANNELS__:*") {
            $script:jobChannels = $line.Substring(13)
        } elseif ($line -eq "__RESULT__:OK") {
            $lblStatus.Text = "$verb complete$(if ($script:jobOffline -and $script:jobKind -in 'upgrade', 'rollback') { " (gateway offline for $($script:jobOffline))" })."
            $lblStatus.ForeColor = [System.Drawing.Color]::Green
        } elseif ($line -eq "__RESULT__:FAIL") {
            $lblStatus.Text = "$verb failed -- see log."
            $lblStatus.ForeColor = [System.Drawing.Color]::Red
        } elseif ($line -like "__STARTUP__:*") {
            $script:pluginJobStartup = $line.Substring(12)
        } elseif ($line -eq "__PLUGINSTATE__:changed") {
            $script:pluginJobChanged = $true
        } elseif ($line -eq "__RESULT__:TIMEOUT") {
            $lblStatus.Text = "Installed, but gateway health unconfirmed -- see log."
            $lblStatus.ForeColor = [System.Drawing.Color]::Orange
        } else {
            Append-Log $line
        }
    }
    if ($script:bgRun.Async.IsCompleted) {
        try { $script:bgRun.PS.EndInvoke($script:bgRun.Async) | Out-Null }
        catch {
            Append-Log "ERROR: $($_.Exception.Message)"
            Write-RunMarker "ERROR: $($_.Exception.Message)"
        }
        if ($script:bgRun.PS.HadErrors) {
            foreach ($e in $script:bgRun.PS.Streams.Error) {
                Append-Log "ERROR: $e"
                Write-RunMarker "ERROR: $e"
            }
        }
        $script:bgRun.PS.Dispose()
        $script:timer.Stop()
        Set-Busy $false
        $script:bgRun = $null
        Enable-ActionButtons
        if ($lblStatus.Text -like "Upgrading*" -or $lblStatus.Text -like "Installing OpenClaw*" -or $lblStatus.Text -like "Restoring a backup*" -or $lblStatus.Text -like "Updating plugins*" -or $lblStatus.Text -like "Running doctor*" -or $lblStatus.Text -like "Restarting gateway*" -or $lblStatus.Text -like "Rolling back*" -or $lblStatus.Text -like "Clearing cache*" -or $lblStatus.Text -like "Plugin test:*" -or $lblStatus.Text -like "Updating Node.js*") {
            $lblStatus.Text = "Job ended unexpectedly -- see log."
            $lblStatus.ForeColor = [System.Drawing.Color]::Red
        }
        $newNotes = 0
        if ($script:jobKind -in 'upgrade', 'rollback', 'doctor', 'restore' -and $script:jobResult -in 'OK', 'TIMEOUT') { try { $newNotes = [int](@(Write-DoctorNotes)[-1]) } catch { Log "NOTES ERROR: $($_.Exception.Message)" } }
        Write-RunMarker "==== $verb finished: $($lblStatus.Text) ===="
        if ($script:jobResult -in 'OK', 'TIMEOUT') { Clear-CutOff $script:jobKind }
        Update-UptimeLink
        Update-GatewayStatus
        Update-BackupStats
        Update-WatchdogButton
        if ($script:jobKind -in "upgrade", "rollback") {
            Start-VersionCheck
            Complete-OpenClawJob
        }
        Show-JobFinishedNotice $verb "$($lblStatus.Text)$(if ($newNotes) { " Doctor left $newNotes new note$(if ($newNotes -gt 1) { 's' }) for you: see Upgrade Results." })" ($lblStatus.ForeColor -eq [System.Drawing.Color]::Green)
        if ($script:jobKind -in "node", "install") { try { $script:nodeInfo = $null; Start-NodeCheck } catch {} }
        if ($script:jobKind -eq "install") {
            Start-VersionCheck
            # On to the next step: OpenClaw's own setup.
            if ($script:jobResult -eq 'OK' -and $form.Visible) { [void]$form.BeginInvoke([Action]{ try { Show-InstallOpenClaw } catch { Log "INSTALL WINDOW ERROR: $($_.Exception.Message)" } }) }
        }
        if ($script:jobKind -eq "plugintest") { try { Complete-PluginJob } catch { Log "PLUGIN TEST RESULT ERROR: $($_.Exception.Message)" } }
    }
  } catch {
    Log "TIMER TICK ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    Log "$($_.ScriptStackTrace)"
    # Recover rather than leave the UI stuck mid-job with buttons disabled forever.
    $script:timer.Stop()
    Set-Busy $false
    if ($script:bgRun) { try { $script:bgRun.PS.Dispose() } catch {} }
    $script:bgRun = $null
    Enable-ActionButtons
    $lblStatus.Text = "Internal error -- see upgrade-gui.log."
    $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

# Not enough room for the main window: a shorter log, and what's below it moves up.
$tooTall = [math]::Min($form.Height - (Get-ScreenRoom).Height, 165)
if ($tooTall -gt 0) {
    foreach ($c in @($form.Controls | Where-Object { $_.Top -gt $txtLog.Top })) { $c.Top -= $tooTall }
    $txtLog.Height -= $tooTall; $form.Height -= $tooTall
}
if ($Tray) { $form.Opacity = 0; $form.ShowInTaskbar = $false }
Log "Form built. Calling Application.Run (window should appear now)"
[System.Windows.Forms.Application]::Run($form)
Log "Application.Run returned (window closed)"

} catch {
    Log "FATAL ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    Log "$($_.ScriptStackTrace)"
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show("The Unofficial Upgrade Tool for OpenClaw failed to start:`n`n$($_.Exception.Message)`n`nSee $logFile for details.", "Upgrade Tool for OpenClaw - Error", "OK", "Error")
    } catch {}
}
