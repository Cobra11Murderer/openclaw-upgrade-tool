<#
  OpenClaw Upgrade - GUI wrapper around the same logic as upgrade.ps1.
  Double-click upgrade-gui.vbs to launch (hides the console, self-elevates via UAC).
#>

param(
    [string]$Version  = "latest",
    [string]$TaskName = "OpenClaw Gateway"
)

$logFile = "$PSScriptRoot\upgrade-gui.log"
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
Log "Assemblies loaded"

# --- Build the window -------------------------------------------------------------------
$toolVersion = "1.5.3"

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
        $btn.BackColor = $colorAccent
        $btn.ForeColor = [System.Drawing.Color]::White
        $btn.FlatAppearance.BorderColor = $colorAccent
        $btn.Add_MouseEnter({ $btn.BackColor = $colorAccentHover }.GetNewClosure())
        $btn.Add_MouseLeave({ $btn.BackColor = $colorAccent }.GetNewClosure())
    } else {
        $btn.BackColor = $colorButtonBg
        $btn.ForeColor = $colorText
        $btn.FlatAppearance.BorderColor = $colorButtonBorder
        $btn.Add_MouseEnter({ $btn.BackColor = $colorButtonHover }.GetNewClosure())
        $btn.Add_MouseLeave({ $btn.BackColor = $colorButtonBg }.GetNewClosure())
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "OpenClaw Upgrade"
$form.Size = New-Object System.Drawing.Size(560, 654)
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
    }
} catch { Log "Could not restore window position: $($_.Exception.Message)" }
$form.Add_FormClosing({
    try {
        [PSCustomObject]@{ x = $form.Location.X; y = $form.Location.Y; tourShown = $true } | ConvertTo-Json | Set-Content -Path $prefsFile
    } catch {}
}.GetNewClosure())

$toolTip = New-Object System.Windows.Forms.ToolTip
$toolTip.AutoPopDelay = 15000
$toolTip.InitialDelay = 400
$toolTip.ReshowDelay = 200

$lblGateway = New-Object System.Windows.Forms.Label
$lblGateway.Location = New-Object System.Drawing.Point(15, 15)
$lblGateway.Size = New-Object System.Drawing.Size(450, 20)
$lblGateway.Text = "Gateway: checking..."
$lblGateway.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($lblGateway)

$btnRefreshGateway = New-Object System.Windows.Forms.Button
$btnRefreshGateway.Location = New-Object System.Drawing.Point(470, 11)
$btnRefreshGateway.Size = New-Object System.Drawing.Size(65, 24)
$btnRefreshGateway.Text = "&Refresh"
$form.Controls.Add($btnRefreshGateway)
$toolTip.SetToolTip($btnRefreshGateway, "Re-check gateway status and watchdog state right now, instead of waiting for the next 10s auto-refresh.")

$lblWatchdog = New-Object System.Windows.Forms.Label
$lblWatchdog.Location = New-Object System.Drawing.Point(15, 36)
$lblWatchdog.Size = New-Object System.Drawing.Size(360, 20)
$lblWatchdog.Text = "Last watchdog event: checking..."
$lblWatchdog.ForeColor = [System.Drawing.Color]::DimGray
$form.Controls.Add($lblWatchdog)

$btnToggleWatchdog = New-Object System.Windows.Forms.Button
$btnToggleWatchdog.Location = New-Object System.Drawing.Point(385, 32)
$btnToggleWatchdog.Size = New-Object System.Drawing.Size(150, 24)
$btnToggleWatchdog.Text = "Watchdog: ..."
$btnToggleWatchdog.Enabled = $false
$form.Controls.Add($btnToggleWatchdog)
$toolTip.SetToolTip($btnToggleWatchdog, "Manually enable or disable the external auto-restart watchdog. Every action below pauses and resumes it automatically -- this is for leaving it off on purpose.")

$lblCurrent = New-Object System.Windows.Forms.Label
$lblCurrent.Location = New-Object System.Drawing.Point(15, 64)
$lblCurrent.Size = New-Object System.Drawing.Size(520, 20)
$lblCurrent.Text = "Current version: checking..."
$form.Controls.Add($lblCurrent)

$lblLatest = New-Object System.Windows.Forms.Label
$lblLatest.Location = New-Object System.Drawing.Point(15, 87)
$lblLatest.Size = New-Object System.Drawing.Size(360, 20)
$lblLatest.Text = "Latest on npm: checking..."
$form.Controls.Add($lblLatest)

$linkWhatsNew = New-Object System.Windows.Forms.LinkLabel
$linkWhatsNew.Location = New-Object System.Drawing.Point(385, 87)
$linkWhatsNew.Size = New-Object System.Drawing.Size(150, 20)
$linkWhatsNew.TextAlign = "MiddleRight"
$linkWhatsNew.Text = "What's new?"
$linkWhatsNew.Visible = $false
$form.Controls.Add($linkWhatsNew)

$lblBackups = New-Object System.Windows.Forms.Label
$lblBackups.Location = New-Object System.Drawing.Point(15, 110)
$lblBackups.Size = New-Object System.Drawing.Size(360, 20)
$lblBackups.Text = "Backups: checking..."
$form.Controls.Add($lblBackups)

$btnClearBackups = New-Object System.Windows.Forms.Button
$btnClearBackups.Location = New-Object System.Drawing.Point(385, 106)
$btnClearBackups.Size = New-Object System.Drawing.Size(150, 24)
$btnClearBackups.Text = "Clear &Backups"
$form.Controls.Add($btnClearBackups)
$toolTip.SetToolTip($btnClearBackups, "Delete every file in $env:USERPROFILE\OpenClawBackups. Asks for confirmation first. Does not touch your live config.")

$btnUpgrade = New-Object System.Windows.Forms.Button
$btnUpgrade.Location = New-Object System.Drawing.Point(15, 140)
$btnUpgrade.Size = New-Object System.Drawing.Size(160, 32)
$btnUpgrade.Text = "&Upgrade Now"
$btnUpgrade.Enabled = $false
$form.Controls.Add($btnUpgrade)
$toolTip.SetToolTip($btnUpgrade, "Back up, stop the gateway, install the target version via npm, run doctor --fix, then restart and wait for it to come back up.")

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
$toolTip.SetToolTip($btnViewCrashes, "Browse ~\.openclaw\logs\stability\*.json crash bundles -- error and slowest startup phases for each one.")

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

# Flat styling + hover color for every button on the main window, applied from one place --
# Upgrade Now alone gets the accent/primary treatment since it's the main action, everything
# else gets the same neutral flat style so the window doesn't turn into a wall of equally
# "loud" buttons.
foreach ($b in @($btnRefreshGateway, $btnToggleWatchdog, $btnClearBackups, $btnUpdatePlugins,
                 $btnRunDoctor, $btnViewLog, $btnViewCrashes, $btnRestartGateway, $btnRollback,
                 $btnOpenPortal, $btnClearCache)) {
    Set-FlatButtonStyle $b
}
Set-FlatButtonStyle $btnUpgrade -Primary $true

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Location = New-Object System.Drawing.Point(15, 254)
$progress.Size = New-Object System.Drawing.Size(520, 22)
$progress.Style = "Marquee"
$progress.MarqueeAnimationSpeed = 0
$form.Controls.Add($progress)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(15, 284)
$txtLog.Size = New-Object System.Drawing.Size(520, 265)
$txtLog.Multiline = $true
$txtLog.ScrollBars = "Vertical"
$txtLog.ReadOnly = $true
$txtLog.BackColor = [System.Drawing.Color]::Black
$txtLog.ForeColor = [System.Drawing.Color]::LightGray
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 9)
$form.Controls.Add($txtLog)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Location = New-Object System.Drawing.Point(15, 555)
$lblStatus.Size = New-Object System.Drawing.Size(520, 20)
$lblStatus.Text = "Ready."
$form.Controls.Add($lblStatus)

$sep = New-Object System.Windows.Forms.Label
$sep.Location = New-Object System.Drawing.Point(15, 578)
$sep.Size = New-Object System.Drawing.Size(520, 2)
$sep.BorderStyle = "Fixed3D"
$form.Controls.Add($sep)

$lblVersionFooter = New-Object System.Windows.Forms.Label
$lblVersionFooter.Location = New-Object System.Drawing.Point(15, 585)
$lblVersionFooter.Size = New-Object System.Drawing.Size(50, 20)
$lblVersionFooter.Text = "v$toolVersion"
$lblVersionFooter.ForeColor = [System.Drawing.Color]::Gray
$lblVersionFooter.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($lblVersionFooter)

$linkAbout = New-Object System.Windows.Forms.LinkLabel
$linkAbout.Location = New-Object System.Drawing.Point(70, 585)
$linkAbout.Size = New-Object System.Drawing.Size(50, 20)
$linkAbout.Text = "About"
$linkAbout.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkAbout)

$linkTour = New-Object System.Windows.Forms.LinkLabel
$linkTour.Location = New-Object System.Drawing.Point(125, 585)
$linkTour.Size = New-Object System.Drawing.Size(90, 20)
$linkTour.Text = "Take a Tour"
$linkTour.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkTour)

$linkCheckUpdate = New-Object System.Windows.Forms.LinkLabel
$linkCheckUpdate.Location = New-Object System.Drawing.Point(355, 585)
$linkCheckUpdate.Size = New-Object System.Drawing.Size(180, 20)
$linkCheckUpdate.Text = "Check for updates"
$linkCheckUpdate.TextAlign = "MiddleRight"
$linkCheckUpdate.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$form.Controls.Add($linkCheckUpdate)

$linkAbout.Add_Click({
    [System.Windows.Forms.MessageBox]::Show(
        "OpenClaw Upgrade Tool`nVersion $toolVersion`n`nA one-click upgrade/maintenance GUI for a local OpenClaw gateway on Windows.`n`nhttps://github.com/Cobra11Murderer/openclaw-upgrade-tool`n`nPress F5 to refresh status, Esc to close.",
        "About OpenClaw Upgrade Tool", "OK", "Information") | Out-Null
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
    try { if (Test-Path "$PSScriptRoot\app.ico") { $dlg.Icon = New-Object System.Drawing.Icon("$PSScriptRoot\app.ico") } } catch {}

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
        @{ Control = $btnUpgrade;      Title = "Upgrade Now";      Text = "The main action: a real backup, graceful stop, npm install, doctor --fix, restart, and a wait to confirm the gateway actually comes back up." }
        @{ Control = $btnRollback;     Title = "Rollback";         Text = "Picked a bad version? This runs the exact same safe sequence as Upgrade Now, targeting any previous published version instead." }
        @{ Control = $btnViewCrashes;  Title = "Recent Crashes";   Text = "Browse past crash bundles with their error and slowest startup phases. From here you can also export a diagnostics bundle to share when asking for help." }
        @{ Control = $btnOpenPortal;   Title = "Open Portal";      Text = "Jumps straight to the gateway's own web Control UI, already signed in with a short-lived token -- no manual login." }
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
    $logForm.Text = "OpenClaw Watchdog Log (live)"
    $logForm.Size = New-Object System.Drawing.Size(760, 520)
    $logForm.StartPosition = "CenterScreen"
    $logForm.Font = New-Object System.Drawing.Font("Segoe UI", 9)

    $logStatus = New-Object System.Windows.Forms.Label
    $logStatus.Dock = "Top"
    $logStatus.Height = 24
    $logStatus.Padding = New-Object System.Windows.Forms.Padding(8, 4, 0, 0)
    $logStatus.Text = "Watching: ..."
    $logForm.Controls.Add($logStatus)

    $btnCopyLog = New-Object System.Windows.Forms.Button
    $btnCopyLog.Text = "Copy All"
    $btnCopyLog.Size = New-Object System.Drawing.Size(90, 22)
    $btnCopyLog.Anchor = "Top,Right"
    $logForm.Controls.Add($btnCopyLog)
    $btnCopyLog.Location = New-Object System.Drawing.Point(($logForm.ClientSize.Width - $btnCopyLog.Width - 8), 1)
    $btnCopyLog.BringToFront()

    $logBox = New-Object System.Windows.Forms.TextBox
    $logBox.Multiline = $true
    $logBox.ScrollBars = "Vertical"
    $logBox.ReadOnly = $true
    $logBox.Dock = "Fill"
    $logBox.BackColor = [System.Drawing.Color]::Black
    $logBox.ForeColor = [System.Drawing.Color]::LightGreen
    $logBox.Font = New-Object System.Drawing.Font("Consolas", 9)
    $logForm.Controls.Add($logBox)
    $logStatus.BringToFront()
    $btnCopyLog.BringToFront()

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
    $crashForm.Text = "OpenClaw Recent Crashes"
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

    $detailBox = New-Object System.Windows.Forms.TextBox
    $detailBox.Multiline = $true
    $detailBox.ScrollBars = "Vertical"
    $detailBox.ReadOnly = $true
    $detailBox.Dock = "Fill"
    $detailBox.BackColor = [System.Drawing.Color]::Black
    $detailBox.ForeColor = [System.Drawing.Color]::LightGray
    $detailBox.Font = New-Object System.Drawing.Font("Consolas", 9)
    $split.Panel2.Controls.Add($detailBox)

    $btnCopyDetail.Add_Click({
        try {
            if ($detailBox.TextLength -gt 0) {
                [System.Windows.Forms.Clipboard]::SetText($detailBox.Text)
            }
        } catch { Log "COPY DETAIL ERROR: $($_.Exception.Message)" }
    }.GetNewClosure())

    $stabilityDir = "$env:USERPROFILE\.openclaw\logs\stability"
    # Parallel list, indexed the same as $listBox.Items -- simpler and collision-proof vs.
    # keying a hashtable by the display label, which isn't guaranteed unique to the minute.
    $filePaths = New-Object 'System.Collections.Generic.List[string]'

    $loadList = {
        $listBox.Items.Clear()
        $filePaths.Clear()
        $detailBox.Text = ""
        if (-not (Test-Path $stabilityDir)) {
            $detailBox.Text = "No stability folder found at:`r`n$stabilityDir`r`n`r`nThat's a good sign -- it means no crash has ever been logged."
            return
        }
        $files = Get-ChildItem $stabilityDir -Filter "*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
        if (-not $files -or $files.Count -eq 0) {
            $detailBox.Text = "No crash bundles found in:`r`n$stabilityDir`r`n`r`nThat's a good sign."
            return
        }
        foreach ($f in $files) {
            $reason = ($f.Name -replace '^openclaw-stability-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z-\d+-', '') -replace '\.json$', ''
            [void]$listBox.Items.Add("$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))  $reason")
            $filePaths.Add($f.FullName)
        }
        $detailBox.Text = "$($files.Count) crash bundle(s) found. Select one on the left for details."
    }.GetNewClosure()

    $showDetail = {
        $idx = $listBox.SelectedIndex
        if ($idx -lt 0 -or $idx -ge $filePaths.Count) { return }
        $path = $filePaths[$idx]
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

            $desktop = [Environment]::GetFolderPath("Desktop")
            $zipPath = Join-Path $desktop "openclaw-diagnostics-$stamp.zip"
            [System.IO.Compression.ZipFile]::CreateFromDirectory($stageDir, $zipPath)
            Remove-Item $stageDir -Recurse -Force -ErrorAction SilentlyContinue

            [System.Windows.Forms.MessageBox]::Show(
                "Diagnostics bundle created:`n$zipPath`n`nContains: this month's watchdog log, this tool's own logs, and all crash bundles. Nothing from openclaw.json, credentials, or sessions is included.",
                "Export Diagnostics", "OK", "Information") | Out-Null
        } catch {
            Log "EXPORT DIAGNOSTICS ERROR: $($_.Exception.Message)"
            [System.Windows.Forms.MessageBox]::Show("Could not create the diagnostics bundle: $($_.Exception.Message)", "Export Diagnostics", "OK", "Error") | Out-Null
        }
    }.GetNewClosure())
    $crashForm.Add_Shown({ $loadList.Invoke() }.GetNewClosure())

    $crashForm.Show() | Out-Null
}

$btnViewCrashes.Add_Click({
    try { Show-CrashViewer } catch { Log "VIEW CRASHES ERROR: $($_.Exception.Message)" }
})

# Runs a command with CreateNoWindow so it never flashes its own console window.
# Goes through powershell.exe -Command (not cmd.exe /c): on this machine both `npm` and
# `openclaw` resolve to .ps1 scripts (npm.ps1 under C:\tools\node-26.12.1, openclaw.ps1 in
# the npm global folder) which cmd.exe cannot execute at all -- it silently falls through to
# a different, unrelated binary on PATH instead, which is why this returned npm's generic
# usage text ("npm <command>") rather than the real version.
# Real incident: ReadToEnd() here has NO timeout of its own, and it's called BEFORE
# WaitForExit(15000) -- so that 15s figure was never actually enforced on the read, only on
# whatever came after it, which nothing did. This call runs synchronously in the Shown handler
# on the UI thread, so when `openclaw`/`npm` hit the known "prints real output then a node
# grandchild keeps stdout open" bug (documented and worked around everywhere else in this file
# via Invoke-OpenClawCommand's async-read + taskkill pattern), this one just hung forever with
# zero protection -- confirmed live: the window froze solid, "Not Responding", immediately after
# "Shown event fired" and before "Shown handler completed" ever printed. Fixed to use the same
# async-read + bounded-timeout + taskkill pattern as Invoke-OpenClawCommand.
function Invoke-Silent([string]$commandLine, [int]$timeoutSec = 15) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -NonInteractive -Command `"$commandLine`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $started = Get-Date
    $p.Start() | Out-Null
    # Only for openclaw commands (the cleanup enumerates every process, ~0.3s): clean up whatever
    # the command left behind -- see Stop-ProcessTreeSince.
    $cleanup = ($commandLine -match 'openclaw') -and [bool](Get-Command Stop-ProcessTreeSince -ErrorAction SilentlyContinue)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($timeoutSec * 1000)) {
        if ($cleanup) { $null = Stop-ProcessTreeSince $p.Id $started }
        # THE REAL BUG, confirmed live from repeated multi-minute-to-80-minute hangs with no
        # exception ever logged: -Wait here blocks until taskkill ITSELF finishes, and Windows
        # can take a very long time to actually tear down a process stuck in a kernel-level I/O
        # wait (e.g. `npm view ...`'s real network call hanging) -- this was reintroducing an
        # unbounded block on the UI thread right inside the code meant to bound it. Fire-and-
        # forget the kill instead; we don't need to wait for it to finish to return control.
        try { Start-Process taskkill -ArgumentList "/T","/F","/PID",$p.Id -NoNewWindow -ErrorAction SilentlyContinue } catch {}
        return "(timed out after ${timeoutSec}s)"
    }
    if ($cleanup) { $null = Stop-ProcessTreeSince $p.Id $started }
    return $outTask.GetAwaiter().GetResult()
}

# Checks the GitHub repo's latest release tag against $toolVersion. Runs through Invoke-Silent
# (its own process, bounded timeout) rather than a direct Invoke-RestMethod on the UI thread --
# same reasoning as every other network/subprocess call in this file: a hung or slow network
# call must never be able to freeze the window.
function Test-ToolUpdateAvailable {
    $cmd = "(Invoke-RestMethod -Uri 'https://api.github.com/repos/Cobra11Murderer/openclaw-upgrade-tool/releases/latest' -Headers @{'User-Agent'='OpenClawUpgradeTool'} -TimeoutSec 8).tag_name"
    $raw = (Invoke-Silent $cmd 12).Trim()
    if ($raw -match '^v?(\d+\.\d+\.\d+)$') {
        return $Matches[1]
    }
    return $null
}

$linkCheckUpdate.Add_Click({
    try {
        $linkCheckUpdate.Enabled = $false
        $linkCheckUpdate.Text = "Checking..."
        [System.Windows.Forms.Application]::DoEvents()
        $latestTag = Test-ToolUpdateAvailable
        if (-not $latestTag) {
            [System.Windows.Forms.MessageBox]::Show("Couldn't check for updates (offline, or GitHub didn't respond in time).", "Check for Updates", "OK", "Warning") | Out-Null
        } elseif ($latestTag -eq $toolVersion) {
            [System.Windows.Forms.MessageBox]::Show("You're on the latest version (v$toolVersion).", "Check for Updates", "OK", "Information") | Out-Null
        } else {
            $openIt = [System.Windows.Forms.MessageBox]::Show(
                "A newer version is available: v$latestTag (you have v$toolVersion).`n`nOpen the release page to download it?",
                "Update Available", "YesNo", "Information")
            if ($openIt -eq [System.Windows.Forms.DialogResult]::Yes) {
                Start-Process "https://github.com/Cobra11Murderer/openclaw-upgrade-tool/releases/latest"
            }
        }
    } catch {
        Log "UPDATE CHECK ERROR: $($_.Exception.Message)"
    } finally {
        $linkCheckUpdate.Text = "Check for updates"
        $linkCheckUpdate.Enabled = $true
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
    $listening = Test-PortOpen -ComputerName "127.0.0.1" -Port 18789 -TimeoutMs 800
    if ($listening) {
        $lblGateway.Text = [char]0x25CF + "  Gateway: UP  (listening on 127.0.0.1:18789)"
        $lblGateway.ForeColor = [System.Drawing.Color]::DarkGreen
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

    $watchdogPath = "$env:USERPROFILE\.openclaw\logs\watchdog-$(Get-Date -Format yyyy-MM).log"
    if (Test-Path $watchdogPath) {
        $last = Get-Content $watchdogPath -Tail 1 -ErrorAction SilentlyContinue
        $lblWatchdog.Text = if ($last) { "Last watchdog event: $last" } else { "Last watchdog event: (log empty)" }
    } else {
        $lblWatchdog.Text = "Last watchdog event: (no watchdog log found)"
    }
}

# Deliberately NOT called from the 10s $statusTimer: Get-ScheduledTask is the same kind of
# WMI-backed call that bit us with Get-NetTCPConnection earlier in this file. Only refreshed on
# Shown, Refresh, and after a job finishes -- same cadence as Update-BackupStats.
function Update-WatchdogButton {
    try {
        $t = Get-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop
        if ($t.State -eq "Disabled") {
            $btnToggleWatchdog.Text = [char]0x25CF + " &Watchdog: OFF (enable)"
            $btnToggleWatchdog.ForeColor = [System.Drawing.Color]::DarkRed
            $script:watchdogDisabled = $true
        } else {
            $btnToggleWatchdog.Text = [char]0x25CF + " &Watchdog: ON (disable)"
            $btnToggleWatchdog.ForeColor = [System.Drawing.Color]::DarkGreen
            $script:watchdogDisabled = $false
        }
    } catch {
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
    # in this file (the Invoke-Silent timeout, the taskkill -Wait) was real but was never the
    # actual blocker for THIS symptom. Now verifies it's genuinely a directory first, and if
    # something else is sitting at that path, reports that clearly instead of ever calling
    # Get-ChildItem on it.
    Log "  SUBSTEP: Update-BackupStats checking path type"
    if (Test-Path $backupDir -PathType Container) {
        Log "  SUBSTEP: Get-ChildItem backupDir starting"
        $files = Get-ChildItem $backupDir -File -Recurse -ErrorAction SilentlyContinue
        Log "  SUBSTEP: Get-ChildItem backupDir returned ($($files.Count) files)"
        if ($files.Count -gt 0) {
            $sizeMb = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1)
            $lblBackups.Text = "Backups: $($files.Count) file(s), $sizeMb MB"
        } else {
            $lblBackups.Text = "Backups: none yet"
        }
    } elseif (Test-Path $backupDir) {
        $lblBackups.Text = "Backups: ERROR -- $backupDir exists but is a file, not a folder"
    } else {
        $lblBackups.Text = "Backups: none yet"
    }
    Log "  SUBSTEP: Update-BackupStats done"
}

$btnClearBackups.Add_Click({
  try {
    if (-not (Test-Path $backupDir)) {
        [System.Windows.Forms.MessageBox]::Show("No backups folder yet -- nothing to clear.", "Clear Backups", "OK", "Information") | Out-Null
        return
    }
    $files = Get-ChildItem $backupDir -File -Recurse -ErrorAction SilentlyContinue
    if ($files.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("Backup folder is already empty.", "Clear Backups", "OK", "Information") | Out-Null
        return
    }
    $sizeMb = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1)
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "Delete all $($files.Count) backup file(s) ($sizeMb MB) in:`n$backupDir`n`nThis cannot be undone.",
        "Clear Backups", "YesNo", "Warning")
    if ($confirm -eq [System.Windows.Forms.DialogResult]::Yes) {
        Get-ChildItem $backupDir -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        Update-BackupStats
        Append-Log "[$(Get-Date -Format 'HH:mm:ss')] Cleared all backups in $backupDir"
    }
  } catch { Log "CLEAR BACKUPS ERROR: $($_.Exception.Message)" }
})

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
})
$statusTimer.Start()

# --- Version check on load ---------------------------------------------------------------
# The whole body is wrapped in one try/catch: an exception thrown inside a WinForms event
# handler is NOT caught by the outer try/catch around Application.Run (that only guards
# synchronous code on the same call stack) -- confirmed live, the process vanished entirely
# right after "Shown event fired" with no further log line at all, consistent with an unhandled
# exception in this handler taking down the whole process via .NET's default UI-thread
# unhandled-exception policy. Every event handler in this script needs this same guard; a crash
# here must never again disappear with zero trace.
# Version checks run off the UI thread: done inline they froze the freshly opened window for
# ~3s on every launch (openclaw --version plus npm view, back to back). Both commands start at
# once here, so the wait is the slower of the two rather than their sum.
$versionScriptText = $openClawProcSrc + @'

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
$deadline = (Get-Date).AddSeconds(20)
$cur = Start-Cmd "openclaw --version"
$latest = Start-Cmd "npm view openclaw version"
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
    $versionTimer.Start()
}

function ConvertTo-PlainVersion([string]$text) {
    if ($text -match '(\d+)\.(\d+)\.(\d+)') { return [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" }
    return $null
}

# Banner: when npm has something newer than what's installed, say so on the Latest line, name the
# version on the Upgrade button, and offer the release notes; otherwise confirm it's current.
function Update-UpdateBanner([string]$curText, [string]$latestText) {
    $curV = ConvertTo-PlainVersion $curText
    $latestV = ConvertTo-PlainVersion $latestText
    $script:latestVersion = $null
    if ($curV -and $latestV -and $latestV -gt $curV) {
        $script:latestVersion = "$latestV"
        $lblLatest.Text = "Latest on npm: $latestV  -- update available"
        $lblLatest.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 100, 0)
        $lblLatest.Font = New-Object System.Drawing.Font($lblLatest.Font, [System.Drawing.FontStyle]::Bold)
        $linkWhatsNew.Visible = $true
        if ($Version -eq "latest") { $btnUpgrade.Text = "&Upgrade to $latestV" }
    } elseif ($curV -and $latestV) {
        $lblLatest.Text = "Latest on npm: $latestV  (you're up to date)"
        $lblLatest.ForeColor = [System.Drawing.Color]::Green
        $lblLatest.Font = New-Object System.Drawing.Font($lblLatest.Font, [System.Drawing.FontStyle]::Regular)
        $btnUpgrade.Text = "&Upgrade Now"
    }
}

$versionTimer.Add_Tick({
  try {
    if (-not $script:versionRun -or -not $script:versionRun.Async.IsCompleted) { return }
    $versionTimer.Stop()
    try { $script:versionRun.PS.EndInvoke($script:versionRun.Async) | Out-Null } catch {}
    $cur = ""; $latest = ""
    foreach ($o in $script:versionRun.Output) {
        $s = "$o"
        if ($s -like "__CUR__:*") { $cur = $s.Substring(8) }
        elseif ($s -like "__LATEST__:*") { $latest = $s.Substring(11) }
    }
    $script:versionRun.PS.Dispose()
    $script:versionRun = $null
    Log "STEP: version check returned: current=[$cur] latest=[$latest]"
    $lblCurrent.Text = $(if ($cur) { "Current version: $cur" } else { "Current version: (could not detect -- is openclaw on PATH?)" })
    $lblLatest.Text = $(if ($latest) { "Latest on npm: $latest" } else { "Latest on npm: (could not check -- offline?)" })
    Update-UpdateBanner $cur $latest
  } catch {
    Log "VERSION CHECK ERROR: $($_.Exception.Message)"
    $script:versionRun = $null
  }
})

# Upgrades and rollbacks run for minutes, so a Windows notification says when one ends -- only
# when this window isn't the one in front, since otherwise the status line already shows it.
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$notifyIcon.Text = "OpenClaw Upgrade Tool"
$notifyIcon.Icon = $(if ($form.Icon) { $form.Icon } else { [System.Drawing.SystemIcons]::Application })
$notifyIcon.Add_BalloonTipClicked({
    $notifyIcon.Visible = $false
    if ($form.WindowState -eq "Minimized") { $form.WindowState = "Normal" }
    $form.Activate()
})
$notifyIcon.Add_BalloonTipClosed({ $notifyIcon.Visible = $false })
$form.Add_FormClosed({ $notifyIcon.Visible = $false; $notifyIcon.Dispose() })

function Show-JobFinishedNotice([string]$verb, [string]$statusText, [bool]$ok) {
    try {
        if ([System.Windows.Forms.Form]::ActiveForm -eq $form) { return }
        $notifyIcon.Visible = $true
        $tipIcon = $(if ($ok) { [System.Windows.Forms.ToolTipIcon]::Info } else { [System.Windows.Forms.ToolTipIcon]::Warning })
        $notifyIcon.ShowBalloonTip(8000, "OpenClaw: $verb finished", $statusText, $tipIcon)
    } catch {
        Log "NOTIFY ERROR: $($_.Exception.Message)"
    }
}

$linkWhatsNew.Add_Click({
    if ($script:latestVersion) { Start-Process "https://github.com/openclaw/openclaw/releases/tag/v$($script:latestVersion)" }
})

$form.Add_Shown({
    try {
        Log "Shown event fired -- window should now be visible"
        $form.Activate()
        $form.BringToFront()
        Log "STEP: calling Update-GatewayStatus"
        Update-GatewayStatus
        Log "STEP: Update-GatewayStatus returned"
        Log "STEP: calling Update-BackupStats"
        Update-BackupStats
        Log "STEP: Update-BackupStats returned"
        Update-WatchdogButton
        if ($script:watchdogDisabled) {
            # The exact scenario that caused a real 144-minute outage: the watchdog got manually
            # disabled, forgotten, and nothing was left trying to recover the gateway. The
            # orange gateway-label warning is persistent, but a popup right on launch is the one
            # thing hard enough to miss that it's worth interrupting for.
            [System.Windows.Forms.MessageBox]::Show(
                "The OpenClaw Gateway Watchdog is currently disabled.`n`nIf the gateway goes down, nothing will automatically bring it back up.`n`nClick 'Watchdog: OFF (enable)' to turn it back on, unless you're leaving it off on purpose.",
                "Watchdog is off", "OK", "Warning") | Out-Null
        }
        Start-VersionCheck
        $btnUpgrade.Enabled = $true
        $btnUpdatePlugins.Enabled = $true
        $btnRunDoctor.Enabled = $true
        $btnRestartGateway.Enabled = $true
        $btnRollback.Enabled = $true
        $btnOpenPortal.Enabled = $true
        $btnClearCache.Enabled = $true
        $btnToggleWatchdog.Enabled = $true
        if (-not $script:tourShownBefore) {
            try { Show-Tour } catch { Log "AUTO-TOUR ERROR: $($_.Exception.Message)" }
        }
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
        $btnToggleWatchdog.Enabled = $true
    }
})

# Background work runs in an in-process Runspace (PowerShell SDK), not Start-Job: confirmed
# live that Start-Job's child process hangs the instant it tries to spawn cmd.exe itself (even
# a harmless --dry-run never returned), something specific to that job/process boundary. A
# Runspace stays in this already-elevated, already-console-hidden process and doesn't have
# that problem -- same mechanism as Invoke-Silent above, just off the UI thread so the window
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
    [PSCustomObject]@{ PS = $ps; Async = $asyncResult; Output = $outputCollection; NextIndex = 0 }
}

# Finds OpenClaw CLI/TUI processes this tool didn't start (e.g. an `openclaw tui` agent seat, a
# `message send` from another script). Real incident: an agent seat's TUI, started before an
# upgrade and relaunching itself every 30s, kept the old version holding OpenClaw's database --
# npm couldn't replace its native module, doctor's migration stalled until it was killed at its
# timeout, and the restarted gateway sat blocked for an hour. CLI entry points run openclaw.mjs;
# the gateway itself runs dist\index.js and is never matched. Anything descended from this
# process (version checks, the portal lookup, the job's own commands) is excluded. Defined once
# as text so both the UI (dot-sourced below) and every job Runspace get the same copy.
$openClawProcSrc = @'
function Get-OpenClawCliProcesses {
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $parent = @{}
    foreach ($p in $all) { $parent[[int]$p.ProcessId] = [int]$p.ParentProcessId }
    foreach ($p in $all) {
        if ($p.Name -ne 'node.exe' -or "$($p.CommandLine)" -notmatch 'openclaw\.mjs') { continue }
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
function Test-GatewayProcessAlive {
    [bool](Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { "$($_.CommandLine)" -match 'index\.js"?\s+gateway' })
}
'@
. ([scriptblock]::Create($openClawProcSrc))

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
        # unbounded block if the target is stuck in a kernel-level I/O wait -- see Invoke-Silent
        # above for the live incident that found this (there it froze the GUI; here it would
        # just make a background job's own timeout take much longer than advertised).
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
function Suspend-GatewayWatchdog {
    try {
        $t = Get-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop
        if ($t.State -ne "Disabled") {
            Disable-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop | Out-Null
            return $true
        }
    } catch {}
    return $false
}
function Resume-GatewayWatchdog {
    try { Enable-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -ErrorAction Stop | Out-Null } catch {}
}
'@ + $openClawProcSrc + @'

# Like Invoke-OpenClawCommand, but for steps that can legitimately run a long database migration
# (doctor --fix). Real incident: doctor was force-killed at a fixed 20 min while it held OpenClaw's
# offline-maintenance lock, leaving the migration half done; the gateway then had to redo it and
# took another ~28 min. Past $softSec this keeps waiting (with a note every minute) instead of
# killing it, up to $hardSec. With $StopOthers it also closes, every 15s, any other OpenClaw CLI/TUI
# process that starts up -- an auto-relaunching agent seat grabbing the database is exactly what
# stalled that migration in the first place. Writes progress lines to the output stream, so call
# it on its own line (not `$x = ...`) and read the result from $script:PatientResult.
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
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $lastNote = $start
    while (-not $p.WaitForExit(15000)) {
        $el = ((Get-Date) - $start).TotalSeconds
        if ($StopOthers) {
            foreach ($s in @(Stop-OpenClawCliProcesses)) { Write-Output "  Closed OpenClaw $s -- it would block the database migration." }
        }
        if ($el -ge $hardSec) {
            $null = Stop-ProcessTreeSince $p.Id $start
            try { Start-Process taskkill -ArgumentList "/T","/F","/PID",$p.Id -NoNewWindow -ErrorAction SilentlyContinue } catch {}
            $script:PatientResult = [PSCustomObject]@{ Success = $false; Output = "TIMED OUT after $([int]($hardSec/60)) min (process tree killed)"; ExitCode = -1 }
            return
        }
        if (((Get-Date) - $lastNote).TotalSeconds -ge 60) {
            $lastNote = Get-Date
            $msg = "  ...still running ($([int]($el/60)) min)"
            if ($el -ge $softSec) { $msg += " -- longer than usual; OpenClaw is most likely still migrating its database, so this keeps waiting (up to $([int]($hardSec/60)) min) rather than interrupting it" }
            Write-Output $msg
        }
    }
    $null = Stop-ProcessTreeSince $p.Id $start
    $out = $outTask.GetAwaiter().GetResult()
    $err = $errTask.GetAwaiter().GetResult()
    $script:PatientResult = [PSCustomObject]@{ Success = ($p.ExitCode -eq 0); Output = ($out + $err); ExitCode = $p.ExitCode }
}

# Polls for the gateway port. Up to $softSec it behaves like the old fixed 5-minute wait; past that
# it keeps waiting as long as a gateway process is actually alive (it's almost always finishing an
# offline database migration -- confirmed live: ~28 min after an interrupted doctor run) up to
# $hardSec, and only gives up early if no gateway process exists at all. Result in $script:GatewayUp.
function Wait-GatewayPort([int]$softSec, [int]$hardSec, [bool]$StopOthers) {
    $start = Get-Date
    $lastNote = $start
    $script:GatewayUp = $false
    while ($true) {
        if (Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction SilentlyContinue) { $script:GatewayUp = $true; return }
        $el = ((Get-Date) - $start).TotalSeconds
        if ($el -ge $hardSec) { return }
        if ($StopOthers) {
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
            Start-Sleep -Seconds 5
            Write-Output "  ...still waiting ($([int]((Get-Date) - $start).TotalSeconds)s elapsed)"
        }
    }
}
'@

# --- The actual upgrade script (runs in its own Runspace) ------------------------------------
# param(...) must be the very first statement in the script for PowerShell to treat it as the
# script's parameter block -- prepending the Invoke-OpenClawCommand function text before it (as
# a prior version of this file did) makes PowerShell parse `param` as a literal command instead,
# silently leaving every parameter unbound (confirmed live: ran with $TaskName empty).
$upgradeScriptText = @'
param($Version, $TaskName, $BackupDir, $StopOthers)
'@ + $invokeOpenClawCommandSrc + @'
$StopOthers = [bool]$StopOthers

function Out($m) { Write-Output $m }

Out "Pausing the gateway watchdog task so it can't interrupt this run..."
$weDisabledWatchdog = Suspend-GatewayWatchdog
Out $(if ($weDisabledWatchdog) { "  paused." } else { "  already off, or couldn't be reached -- leaving as-is." })

try {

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
$r = Invoke-OpenClawCommand "backup create --output `"$BackupDir`" --verify" 600
$r.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
if (-not $r.Success) {
    Out "WARNING: backup create did not report success (exit $($r.ExitCode)) -- continuing anyway, see above"
} else {
    Out "  Backup OK -> $BackupDir"
}

Out "Also snapshotting openclaw.json directly (belt and suspenders)..."
$configPath = "$env:USERPROFILE\.openclaw\openclaw.json"
if (Test-Path $configPath) {
    $backupPath = "$configPath.pre-upgrade-$(Get-Date -Format yyyy-MM-dd_HHmmss)"
    Copy-Item $configPath $backupPath -Force
    Out "  -> $backupPath"
}

# Stop-ScheduledTask kills the process but doesn't go through OpenClaw's own graceful shutdown,
# so its internal "state ownership" lease can stay marked held by the now-dead PID (confirmed
# live: a later `plugins update` refused with "requires exclusive offline state ownership"
# after a Stop-ScheduledTask-only stop). `gateway stop --force` is the real graceful stop.
Out "Stopping the gateway (openclaw gateway stop --force)..."
$stopR = Invoke-OpenClawCommand "gateway stop --force" 60
$stopR.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
if (-not $stopR.Success) {
    Out "  (gateway stop --force reported exit $($stopR.ExitCode) -- falling back to Stop-ScheduledTask)"
    try { Stop-ScheduledTask -TaskName $TaskName; Out "  stopped." }
    catch { Out "  (stop reported: $($_.Exception.Message) -- continuing)" }
}

Out "Waiting for port 18789 to go quiet..."
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    $conn = Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction SilentlyContinue
    if (-not $conn) { break }
    Start-Sleep -Seconds 2
}
Start-Sleep -Seconds 5
Out "  proceeding."

# Old-version CLI/TUI processes keep their native modules loaded (npm then can't replace them:
# "EPERM ... fs-safe-native.node") and keep the database open for the migration below.
if ($StopOthers) {
    foreach ($s in @(Stop-OpenClawCliProcesses)) { Out "  Closed OpenClaw $s so the install and migration aren't blocked." }
} else {
    $others = @(Get-OpenClawCliProcesses)
    if ($others.Count) { Out "  NOTE: $($others.Count) other OpenClaw process(es) still running ($(($others | ForEach-Object { "'$($_.Kind)' PID $($_.Id)" }) -join ', ')) -- they can stall the migration." }
}

Out "Installing openclaw@$Version (npm, this can take a minute or two)..."
$npmOut = & npm install -g --allow-scripts=openclaw "openclaw@$Version" 2>&1
$npmOut | ForEach-Object { Out "  $_" }
if ($LASTEXITCODE -ne 0) {
    Out "FAILED: npm install exited $LASTEXITCODE"
    Out "Gateway was left stopped. Start it manually: Start-ScheduledTask -TaskName `"$TaskName`""
    Out "__RESULT__:FAIL"
    return
}

$newVersion = (& openclaw --version) 2>&1 | Out-String
Out "Installed: $($newVersion.Trim())"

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
$drFix.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
if (-not $drFix.Success) {
    Out "  (doctor --fix reported exit $($drFix.ExitCode) -- see above; continuing to start the gateway anyway)"
}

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

Out "Starting scheduled task '$TaskName'..."
try { Start-ScheduledTask -TaskName $TaskName }
catch { Out "  Start-ScheduledTask reported: $($_.Exception.Message)" }
Out "Polling port 18789 (cold starts on this machine have taken several minutes)..."

Wait-GatewayPort 300 2700 $StopOthers
$up = $script:GatewayUp

if ($up) {
    Out "Gateway is listening on 18789. Upgrade complete."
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
$weDisabledWatchdog = Suspend-GatewayWatchdog
Out $(if ($weDisabledWatchdog) { "  paused." } else { "  already off, or couldn't be reached -- leaving as-is." })

try {

# plugins update is offline-only: "requires exclusive offline state ownership" -- it refuses
# outright while the gateway holds the state dir, so stop it first, same as a core upgrade.
# Must be a graceful `gateway stop --force`, not just Stop-ScheduledTask: confirmed live that a
# Stop-ScheduledTask-only stop still leaves plugins update refusing with the same ownership
# error, because the task kill doesn't release OpenClaw's own internal lease cleanly.
Out "Stopping the gateway (openclaw gateway stop --force)..."
$stopR = Invoke-OpenClawCommand "gateway stop --force" 60
$stopR.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }
if (-not $stopR.Success) {
    Out "  (gateway stop --force reported exit $($stopR.ExitCode) -- falling back to Stop-ScheduledTask)"
    try { Stop-ScheduledTask -TaskName $TaskName; Out "  stopped." }
    catch { Out "  (stop reported: $($_.Exception.Message) -- continuing)" }
}

Out "Waiting for port 18789 to go quiet..."
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    $conn = Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction SilentlyContinue
    if (-not $conn) { break }
    Start-Sleep -Seconds 2
}
Start-Sleep -Seconds 5
Out "  proceeding."

Out "Updating all tracked plugins and hook packs..."
$r = Invoke-OpenClawCommand "plugins update --all --accept-capabilities --acknowledge-install-policy-warning" 300
$r.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }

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
$weDisabledWatchdog = Suspend-GatewayWatchdog
Out $(if ($weDisabledWatchdog) { "  paused." } else { "  already off, or couldn't be reached -- leaving as-is." })

try {

if ($StopOthers) {
    foreach ($s in @(Stop-OpenClawCliProcesses)) { Out "Closed OpenClaw $s so it can't block doctor's migration." }
}
Out "Running 'openclaw doctor --fix' (this can take several minutes)..."
Invoke-OpenClawCommandPatient "doctor --fix" 1200 3600 $StopOthers
$r = $script:PatientResult
$r.Output -split "`r?`n" | Where-Object { $_ } | ForEach-Object { Out "  $_" }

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

$conn = Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction SilentlyContinue
if (-not $conn) {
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
$weDisabledWatchdog = Suspend-GatewayWatchdog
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
            Remove-Item $t.FullName -Recurse -Force -ErrorAction Stop
        } catch {
            Out "  Could not remove $($t.FullName): $($_.Exception.Message)"
        }
    }
    Out "  Cleanup complete."
}

Out "__RESULT__:OK"
'@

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
    $btnToggleWatchdog.Enabled = $false
}
function Enable-ActionButtons {
    $btnUpgrade.Enabled = $true
    $btnUpdatePlugins.Enabled = $true
    $btnRunDoctor.Enabled = $true
    $btnRestartGateway.Enabled = $true
    $btnRollback.Enabled = $true
    $btnOpenPortal.Enabled = $true
    $btnClearCache.Enabled = $true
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

$btnUpgrade.Add_Click({
  try {
    $stopOthers = Confirm-OtherOpenClawProcesses "the upgrade"
    if ($null -eq $stopOthers) { return }
    Disable-ActionButtons
    $txtLog.Clear()
    $progress.MarqueeAnimationSpeed = 30
    $lblStatus.Text = "Upgrading..."
    $script:jobKind = "upgrade"
    Write-RunMarker "==== Upgrade Now started (target: $Version) ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $upgradeScriptText -ArgumentList @($Version, $TaskName, $backupDir, $stopOthers)
    $timer.Start()
  } catch {
    Log "UPGRADE CLICK ERROR: $($_.Exception.Message)"
    $progress.MarqueeAnimationSpeed = 0; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

$btnUpdatePlugins.Add_Click({
  try {
    Disable-ActionButtons
    $txtLog.Clear()
    $progress.MarqueeAnimationSpeed = 30
    $lblStatus.Text = "Updating plugins..."
    $script:jobKind = "plugins"
    Write-RunMarker "==== Update Plugins started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $pluginsScriptText -ArgumentList @($TaskName)
    $timer.Start()
  } catch {
    Log "PLUGINS CLICK ERROR: $($_.Exception.Message)"
    $progress.MarqueeAnimationSpeed = 0; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

$btnRunDoctor.Add_Click({
  try {
    $stopOthers = Confirm-OtherOpenClawProcesses "doctor --fix"
    if ($null -eq $stopOthers) { return }
    Disable-ActionButtons
    $txtLog.Clear()
    $progress.MarqueeAnimationSpeed = 30
    $lblStatus.Text = "Running doctor..."
    $script:jobKind = "doctor"
    Write-RunMarker "==== Run Doctor started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $doctorScriptText -ArgumentList @($TaskName, $stopOthers)
    $timer.Start()
  } catch {
    Log "DOCTOR CLICK ERROR: $($_.Exception.Message)"
    $progress.MarqueeAnimationSpeed = 0; Enable-ActionButtons
    $lblStatus.Text = "Could not start -- see log."; $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

$btnRestartGateway.Add_Click({
  try {
    Disable-ActionButtons
    $txtLog.Clear()
    $progress.MarqueeAnimationSpeed = 30
    $lblStatus.Text = "Restarting gateway..."
    $script:jobKind = "restart"
    Write-RunMarker "==== Restart Gateway started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $restartScriptText -ArgumentList @()
    $timer.Start()
  } catch {
    Log "RESTART CLICK ERROR: $($_.Exception.Message)"
    $progress.MarqueeAnimationSpeed = 0; Enable-ActionButtons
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
    try { if (Test-Path "$PSScriptRoot\app.ico") { $dlg.Icon = New-Object System.Drawing.Icon("$PSScriptRoot\app.ico") } } catch {}

    $lblCur = New-Object System.Windows.Forms.Label
    $lblCur.Location = New-Object System.Drawing.Point(15, 15)
    $lblCur.Size = New-Object System.Drawing.Size(380, 20)
    $lblCur.Text = $CurrentVersionText
    $dlg.Controls.Add($lblCur)

    $lblWarn = New-Object System.Windows.Forms.Label
    $lblWarn.Location = New-Object System.Drawing.Point(15, 40)
    $lblWarn.Size = New-Object System.Drawing.Size(385, 75)
    $lblWarn.Text = "Runs the same sequence as Upgrade Now (real backup first, graceful stop, doctor --fix, restart) targeting this version instead of latest. OpenClaw guards against some unsafe downgrades itself and may refuse -- this is less tested than upgrading forward."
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
    $lblFetching.Size = New-Object System.Drawing.Size(280, 18)
    $lblFetching.ForeColor = [System.Drawing.Color]::Gray
    $lblFetching.Font = New-Object System.Drawing.Font("Segoe UI", 8)
    $lblFetching.Text = "loading versions..."
    $dlg.Controls.Add($lblFetching)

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
    $dlg.Add_Shown({
        $cmbTarget.Focus() | Out-Null
        [System.Windows.Forms.Application]::DoEvents()
        try {
            # Same Invoke-Silent pattern as every other network call in this file: bounded
            # timeout, own process, can never freeze this dialog even if npm is slow/offline.
            $raw = (Invoke-Silent "npm view openclaw versions --json" 10).Trim()
            $versions = $raw | ConvertFrom-Json
            if ($versions -and $versions.Count -gt 0) {
                $recent = $versions | Select-Object -Last 15 | Where-Object { $_ } | Sort-Object { [version]($_ -replace '[^\d\.].*$','') } -Descending
                foreach ($v in $recent) { [void]$cmbTarget.Items.Add($v) }
                $lblFetching.Text = ""
            } else {
                $lblFetching.Text = "(type manually)"
            }
        } catch {
            $lblFetching.Text = "(type manually)"
        }
    }.GetNewClosure())

    $result = $dlg.ShowDialog()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK -and $cmbTarget.Text.Trim()) {
        return $cmbTarget.Text.Trim()
    }
    return $null
}

$btnRollback.Add_Click({
  try {
    $target = Show-RollbackDialog -CurrentVersionText $lblCurrent.Text
    if (-not $target) { return }
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "Install openclaw@$target over the current version?`n`nThis runs the same backup + stop + install + doctor --fix + restart sequence as Upgrade Now, just targeting $target instead of latest.",
        "Confirm Rollback", "YesNo", "Warning")
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $stopOthers = Confirm-OtherOpenClawProcesses "the rollback"
    if ($null -eq $stopOthers) { return }
    Disable-ActionButtons
    $txtLog.Clear()
    $progress.MarqueeAnimationSpeed = 30
    $lblStatus.Text = "Rolling back to $target..."
    $script:jobKind = "rollback"
    Write-RunMarker "==== Rollback to $target started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $upgradeScriptText -ArgumentList @($target, $TaskName, $backupDir, $stopOthers)
    $timer.Start()
  } catch {
    Log "ROLLBACK CLICK ERROR: $($_.Exception.Message)"
    $progress.MarqueeAnimationSpeed = 0; Enable-ActionButtons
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
    if (-not $script:bgRun) { $progress.MarqueeAnimationSpeed = 0 }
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
    if (-not $script:bgRun) { $progress.MarqueeAnimationSpeed = 0 }
  }
  if (-not $script:bgRun) { $btnOpenPortal.Enabled = $true }
})

$btnOpenPortal.Add_Click({
  try {
    if ($script:portalRun) { return }
    # With no gateway to talk to, `openclaw dashboard` runs OpenClaw locally and takes its state
    # lock, which then keeps the gateway from starting (real incident) -- so don't run it at all.
    if (-not (Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction SilentlyContinue)) {
        $lblStatus.Text = "Gateway isn't running -- start it with Restart Gateway, then try again."
        $lblStatus.ForeColor = [System.Drawing.Color]::DarkOrange
        Log "Open Portal skipped: nothing listening on 18789"
        return
    }
    $btnOpenPortal.Enabled = $false
    $lblStatus.Text = "Opening portal..."
    $lblStatus.ForeColor = [System.Drawing.Color]::Black
    $progress.MarqueeAnimationSpeed = 30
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
        "Clear npm's package cache and known-safe OpenClaw leftover files?`n`n- npm cache clean --force`n- old *.bak / migration-backup files under ~\.openclaw`n- retained npm update-runtime and package-backup leftover folders`n`nNothing touching live config, sessions, or credentials.",
        "Confirm Clear Cache", "YesNo", "Warning")
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Disable-ActionButtons
    $txtLog.Clear()
    $progress.MarqueeAnimationSpeed = 30
    $lblStatus.Text = "Clearing cache..."
    $script:jobKind = "cache"
    Write-RunMarker "==== Clear Cache started ===="
    $script:bgRun = Start-BackgroundScript -ScriptText $clearCacheScriptText -ArgumentList @()
    $timer.Start()
  } catch {
    Log "CLEAR CACHE CLICK ERROR: $($_.Exception.Message)"
    $progress.MarqueeAnimationSpeed = 0; Enable-ActionButtons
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
        default   { "Job" }
    }
    $out = $script:bgRun.Output
    while ($script:bgRun.NextIndex -lt $out.Count) {
        $line = "$($out[$script:bgRun.NextIndex])"
        $script:bgRun.NextIndex++
        if ($line -eq "__RESULT__:OK") {
            $lblStatus.Text = "$verb complete."
            $lblStatus.ForeColor = [System.Drawing.Color]::Green
        } elseif ($line -eq "__RESULT__:FAIL") {
            $lblStatus.Text = "$verb failed -- see log."
            $lblStatus.ForeColor = [System.Drawing.Color]::Red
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
        $timer.Stop()
        $progress.MarqueeAnimationSpeed = 0
        $script:bgRun = $null
        Enable-ActionButtons
        if ($lblStatus.Text -like "Upgrading*" -or $lblStatus.Text -like "Updating plugins*" -or $lblStatus.Text -like "Running doctor*" -or $lblStatus.Text -like "Restarting gateway*" -or $lblStatus.Text -like "Rolling back*" -or $lblStatus.Text -like "Clearing cache*") {
            $lblStatus.Text = "Job ended unexpectedly -- see log."
            $lblStatus.ForeColor = [System.Drawing.Color]::Red
        }
        Write-RunMarker "==== $verb finished: $($lblStatus.Text) ===="
        Update-GatewayStatus
        Update-BackupStats
        Update-WatchdogButton
        if ($script:jobKind -in "upgrade", "rollback") { Start-VersionCheck }
        Show-JobFinishedNotice $verb $lblStatus.Text ($lblStatus.ForeColor -eq [System.Drawing.Color]::Green)
    }
  } catch {
    Log "TIMER TICK ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    Log "$($_.ScriptStackTrace)"
    # Recover rather than leave the UI stuck mid-job with buttons disabled forever.
    $timer.Stop()
    $progress.MarqueeAnimationSpeed = 0
    if ($script:bgRun) { try { $script:bgRun.PS.Dispose() } catch {} }
    $script:bgRun = $null
    Enable-ActionButtons
    $lblStatus.Text = "Internal error -- see upgrade-gui.log."
    $lblStatus.ForeColor = [System.Drawing.Color]::Red
  }
})

Log "Form built. Calling Application.Run (window should appear now)"
[System.Windows.Forms.Application]::Run($form)
Log "Application.Run returned (window closed)"

} catch {
    Log "FATAL ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    Log "$($_.ScriptStackTrace)"
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show("OpenClaw Upgrade GUI failed to start:`n`n$($_.Exception.Message)`n`nSee $logFile for details.", "OpenClaw Upgrade - Error", "OK", "Error")
    } catch {}
}
