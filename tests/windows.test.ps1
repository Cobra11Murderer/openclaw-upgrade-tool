# Opens every window of the upgrade tool, on a Windows desktop of its own that nobody sees, so nothing pops up or takes
# the keyboard. Each one must open without an error, show all of its text at its normal and at its smallest size, and
# close with Esc; also on a small screen (a 1080p laptop at 150%). The copies get a home folder, port and task names of their
# own, and no internet (the tool must work without). A third copy runs on a PC without OpenClaw, and installs one from
# stand-ins of nodejs.org and npm.
. "$PSScriptRoot\lib.ps1"
$hook = @'
function Get-AllControls($c) { foreach ($x in $c.Controls) { $x; Get-AllControls $x } }
function Get-Misfits($d) {
    foreach ($x in @(Get-AllControls $d)) {
        if (-not $x.Visible -or -not $x.Parent) { continue }; $what = "$($x.GetType().Name) '$($x.Text -replace '\s+', ' ')'"; $in = $x.Parent.ClientSize
        if (-not ($x.Parent -is [System.Windows.Forms.ScrollableControl] -and $x.Parent.AutoScroll) -and ($x.Right -gt $in.Width + 1 -or $x.Bottom -gt $in.Height + 1 -or $x.Left -lt -1 -or $x.Top -lt -1)) { "$what is cut off" }
        if ($x.Text -and (($x -is [System.Windows.Forms.Label] -and -not $x.AutoEllipsis) -or $x -is [System.Windows.Forms.Button])) {
            $m = [System.Windows.Forms.TextRenderer]::MeasureText($x.Text, $x.Font, (New-Object System.Drawing.Size($x.Width, 0)), [System.Windows.Forms.TextFormatFlags]::WordBreak)
            if ($m.Height -gt $x.Height + 2) { "$what needs $($m.Height) of $($x.Height) pixels" }
        }
    }
    $b = @(Get-AllControls $d | Where-Object { $_.Visible -and $_.Text }); $say = { param($c) "$($c.GetType().Name) '$($c.Text.Substring(0, [math]::Min(40, $c.Text.Length)) -replace '\s+', ' ')'" }
    for ($i = 0; $i -lt $b.Count; $i++) { for ($k = $i + 1; $k -lt $b.Count; $k++) { if ($b[$i].Parent -eq $b[$k].Parent -and $b[$i].Bounds.IntersectsWith($b[$k].Bounds)) { "$(& $say $b[$i]) and $(& $say $b[$k]) lie on each other" } } }
}
function Save-Shot($f, [string]$name) { $q = New-Object System.Drawing.Bitmap($f.Width, $f.Height); $f.DrawToBitmap($q, (New-Object System.Drawing.Rectangle(0, 0, $f.Width, $f.Height))); $q.Save("$PSScriptRoot\$name.png"); $q.Dispose() }
Add-Type -Namespace OcutTest -Name Keys -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool PostMessage(System.IntPtr h, int m, System.IntPtr w, System.IntPtr l);
public delegate bool Each(System.IntPtr h, System.IntPtr l);
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool EnumThreadWindows(uint t, Each f, System.IntPtr l);
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool EnumChildWindows(System.IntPtr h, Each f, System.IntPtr l);
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool IsWindowVisible(System.IntPtr h);
[System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool IsWindowEnabled(System.IntPtr h);
[System.Runtime.InteropServices.DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] static extern int GetWindowText(System.IntPtr h, System.Text.StringBuilder s, int n);
static string Text(System.IntPtr h) { var s = new System.Text.StringBuilder(300); GetWindowText(h, s, 300); return s.ToString(); }
public static string Open() { var o = new System.Text.StringBuilder(); EnumThreadWindows(GetCurrentThreadId(), delegate(System.IntPtr h, System.IntPtr l) { if (IsWindowVisible(h)) { o.Append(" [" + Text(h) + (IsWindowEnabled(h) ? "" : ", off")); int n = 0; EnumChildWindows(h, delegate(System.IntPtr c, System.IntPtr m) { if (n < 4 && Text(c) != "") { n++; o.Append(" / " + Text(c)); } return true; }, System.IntPtr.Zero); o.Append("]"); } return true; }, System.IntPtr.Zero); return o.ToString().Replace("\n", " ").Replace("\r", ""); }'
function Send-Esc($f) { $c = $f; while ($c.ActiveControl) { $c = $c.ActiveControl }; [void][OcutTest.Keys]::PostMessage($c.Handle, 0x100, [IntPtr]27, [IntPtr]1) }
$tw = @{ Last = (Get-Date); Esc = 0; List = @($env:OCUT_WINDOWS -split ' ;; ' | ForEach-Object { ($_ -split ' :: ')[0] }); Do = @($env:OCUT_WINDOWS -split ' ;; ' | ForEach-Object { ($_ -split ' :: ')[1] }); Steps = 0; At = -1; Wait = 6; Form = $null; Since = $null; Small = $false; New = [bool]$env:OCUT_NEW_PC; Clicked = $false }
$testTimer = New-Object System.Windows.Forms.Timer; $testTimer.Interval = 200
$testTimer.Add_Tick({
  # Nothing in the window's own thread may take long: it stands still meanwhile.
  $gap = ((Get-Date) - $tw.Last).TotalSeconds; if ($gap -gt 1.5) { Log ("STILL {0:N1} s at {1}" -f $gap, $(if ($tw.At -lt 0) { 'the start' } else { $tw.List[$tw.At] })) }
  try {
    if ($tw.Wait-- -gt 0) { return }; $tw.Wait = 0
    if ($tw.At -lt 0) { if (-not $btnDiagnose.Enabled) { return }; if ($tw.New -and $btnUpgrade.Text -notlike '*Install*') { return }; Log "MAIN $($lblGateway.Text) | $($lblCurrent.Text) | $($btnUpgrade.Text) | $(@($btnUpgrade, $btnUpdatePlugins, $btnRunDoctor, $btnRestartGateway, $btnRollback, $btnDiagnose, $btnBackups | ForEach-Object { [int]$_.Enabled }) -join '')"; foreach ($x in @(Get-Misfits $form)) { Log "WINDOW Main window: $x" }; if ($form.Height -gt (Get-ScreenRoom).Height) { Log 'WINDOW Main window: too tall' }; Save-Shot $form 'Main'; Log 'WINDOW Main window: done'; $tw.At = 0; $tw.Since = $null }
    if ($tw.At -ge $tw.List.Count) { $testTimer.Stop(); Log "LATEST $($lblLatest.Text) | $($linkSecurity.Text)"; foreach ($x in @(Get-Misfits $form)) { Log "WINDOW Main window: $x" }; Log 'WINDOWS all done'; [Environment]::Exit(0) }
    $name = $tw.List[$tw.At]
    if (-not $tw.Since) { $tw.Since = Get-Date; $tw.Form = $null; $tw.Small = $false; [void]$form.BeginInvoke([Action]{ try { & ([scriptblock]::Create($tw.Do[$tw.At])) } catch { Log "WINDOW $($tw.List[$tw.At]): ERROR $($_.Exception.Message)" } }); $tw.Wait = 2; return }
    $d = @([System.Windows.Forms.Application]::OpenForms | Where-Object { $_ -ne $form -and $_.Visible })[-1]; $sec = ((Get-Date) - $tw.Since).TotalSeconds
    if (-not $d -and $tw.Esc) { Log "WINDOW ${name}: done"; $tw.Esc = 0; $tw.At++; $tw.Since = $null; $tw.Wait = 1; return }
    if (-not $d) { if ($sec -gt 20) { Log "WINDOW ${name}: ERROR never opened"; $tw.At++; $tw.Since = $null }; return }
    $busy = @(Get-AllControls $d | Where-Object { $_.Visible -and $_ -isnot [System.Windows.Forms.Button] -and $_.Text -match '(?m)^\s*(Working it out|Loading|Reading|Checking|Looking|Asking|Running)\b[^\r\n]*\.\.\.(\s|$)|\.\.\.(still checking|running)|-- checking\.\.\.' }).Count
    if ($busy -and $sec -lt 45) { return }; if ($busy) { Log "WINDOW ${name}: still at work after 45 seconds" }
    if ($tw.Esc) { if ((Get-Date) -lt $tw.Esc) { return }; Log "WINDOW ${name}: Esc doesn't close it ('$($d.Text)', at $($d.ActiveControl); open: $([OcutTest.Keys]::Open()))"; $tw.Esc = (Get-Date).AddSeconds(3); $d.Close(); return }
    if ($name -eq 'Security' -and -not $tw.Small -and -not $tw.Clicked) {
        $c = @(Get-AllControls $d); $lv = @($c | Where-Object { $_ -is [System.Windows.Forms.ListView] })[0]; if (-not $lv.Items.Count -and $sec -lt 45) { return }; $it = @($lv.Items | Where-Object { $_.Tag.Key })[0]
        if ($it) { $tw.Clicked = $true; $lv.SelectedItems.Clear(); $it.Selected = $true; $b = @($c | Where-Object { $_.Text -eq 'Hide This' })[0]; Log "HIDE $($it.Tag.Finding) | $($b.Visible) $($b.Enabled)"; $b.PerformClick(); $tw.Since = Get-Date; $tw.Wait = 3; return }
    }
    if ($name -in 'Diagnose', 'Security' -and -not $tw.Small) { $lv = @(Get-AllControls $d | Where-Object { $_ -is [System.Windows.Forms.ListView] })[0]; if (-not $lv.Items.Count -and $sec -lt 45) { return }; foreach ($it in $lv.Items) { $lv.SelectedItems.Clear(); $it.Selected = $true; Log "ROW $(@($it.SubItems | ForEach-Object { $_.Text }) -join ' | ') | $(@(Get-AllControls $d | Where-Object { $_ -is [System.Windows.Forms.Button] })[0].Text)" }; $lv.Items[0].Selected = $true }
    if ($name -eq 'Notes' -and -not $tw.Small) {
        $c = @(Get-AllControls $d); $lv = @($c | Where-Object { $_ -is [System.Windows.Forms.ListView] })[0]; $k = @($c | Where-Object { $_ -is [System.Windows.Forms.CheckBox] })[0]; $b = @($c | Where-Object { $_.Text -eq 'Hide This Note' })[0]
        $b.PerformClick(); $one = $lv.Items.Count; $k.Checked = $true; $all = $lv.Items.Count; $lv.SelectedItems.Clear(); @($lv.Items | Where-Object { $_.Text -eq 'Hidden' })[0].Selected = $true
        $says = $b.Text; $b.PerformClick(); $k.Checked = $false; Log "NOTES: $one left after hiding one, $all with it, '$says', then $($lv.Items.Count)"
    }
    if ($name -like '*Install' -and -not $tw.Small) {
        $b = @(Get-AllControls $d | Where-Object { $_ -is [System.Windows.Forms.Button] })[0]; if (-not $b.Enabled) { return }
        Log "INSTALL $($b.Text) | $(@(Get-AllControls $d | Where-Object { $_ -is [System.Windows.Forms.Label] -and $_.Text.Length -eq 1 } | ForEach-Object { [int][char]$_.Text }) -join ' ')"
        # The button closes the window, and it comes back by itself when the job is done: two minutes at most.
        if ($name -eq 'DoInstall' -and -not $tw.Clicked) { $tw.Clicked = $true; $tw.Since = (Get-Date).AddSeconds(100); $b.PerformClick(); return }
    }
    if ($name -eq 'Tour') {
        $tw.Steps++; foreach ($x in @(Get-Misfits $d)) { Log "WINDOW Tour, step $($tw.Steps): $x" }; Save-Shot $d "Tour$($tw.Steps)"
        $next = @(Get-AllControls $d | Where-Object { $_ -is [System.Windows.Forms.Button] -and $_.Text -match '^(Next >|Done)$' })[0]; if ($next.Text -eq 'Done') { Log "TOUR of $($tw.Steps) steps"; $tw.Esc = (Get-Date).AddSeconds(3) }; $next.PerformClick(); return
    }
    if (-not $tw.Small) {
        foreach ($x in @(Get-Misfits $d)) { Log "WINDOW ${name}: $x" }; Save-Shot $d $name; $tw.Small = $true
        $room = Get-ScreenRoom; if ($d.Height -gt $room.Height) { Log "WINDOW ${name}: $($d.Height) pixels high, on a screen with $($room.Height)" }
        if ($d.MinimumSize.Width) { $d.Size = $d.MinimumSize; $tw.Wait = 1; return }
    } elseif ($d.MinimumSize.Width) { foreach ($x in @(Get-Misfits $d)) { Log "WINDOW ${name} at its smallest: $x" }; Save-Shot $d ($name + '-small') }
    $tw.Esc = (Get-Date).AddSeconds(3); Send-Esc $d
  } catch { Log "WINDOW $($tw.List[$tw.At]): ERROR $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"; $tw.At++; $tw.Since = $null }
  finally { $tw.Last = Get-Date }
})
$form.Add_Shown({ $testTimer.Start() })
'@
Invoke-Tests {
    if ($PSVersionTable.PSVersion.Major -gt 5) { Check 'the tool only ever runs under Windows PowerShell, which has done this test' $true; return }
    Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public static class HiddenDesktop {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct SI { public int cb; public string r, desktop, title; public int x, y, w, h, cx, cy, fill, flags; public short show, r2; public IntPtr r3, i, o, e; }
    [StructLayout(LayoutKind.Sequential)] struct PI { public IntPtr p, t; public int pid, tid; }
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateDesktop(string n, IntPtr d, IntPtr m, int f, uint a, IntPtr s);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr h);
    [DllImport("user32.dll")] static extern bool EnumDesktopWindows(IntPtr d, EnumProc f, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateProcess(string a, StringBuilder c, IntPtr p, IntPtr t, bool i, uint f, IntPtr e, string d, ref SI s, out PI o);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    static IntPtr desk;
    public static int Start(string name, string cmd, string dir) {
        if (desk == IntPtr.Zero) desk = CreateDesktop(name, IntPtr.Zero, IntPtr.Zero, 0, 0x10000000, IntPtr.Zero); if (desk == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        SI s = new SI(); s.cb = Marshal.SizeOf(typeof(SI)); s.desktop = name; PI p;
        if (!CreateProcess(null, new StringBuilder(cmd), IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero, dir, ref s, out p)) throw new System.ComponentModel.Win32Exception();
        CloseHandle(p.t); CloseHandle(p.p); return p.pid;
    }
    public static string[] Titles() { List<string> l = new List<string>(); EnumDesktopWindows(desk, delegate(IntPtr h, IntPtr x) { if (IsWindowVisible(h)) { StringBuilder s = new StringBuilder(200); GetWindowText(h, s, 200); if (s.Length > 0) l.Add(s.ToString()); } return true; }, IntPtr.Zero); return l.ToArray(); }
    public static void Close() { if (desk != IntPtr.Zero) { CloseDesktop(desk); desk = IntPtr.Zero; } }
}
'@
    $port = 18935; $h = New-TestHome 'windows' '2026.12.19'; Initialize-Watchdog; [void](Start-Server $port); $n = Get-Date; $logs = "$h\.openclaw\logs"
    # Something to show in each of them.
    $stamp = { param([double]$DaysAgo) $n.AddDays(-$DaysAgo).ToString('yyyy-MM-dd HH:mm:ss') }
    Set-Content $script:wdLog "[$(& $stamp 6)] VERSION: OpenClaw 2026.12.16 -> 2026.12.17", "[$(& $stamp 3)] DOWN: gateway unreachable at http://127.0.0.1:$port/, down for 0.0 min", "[$(& $stamp 2.99)] RECOVERED: gateway responding again (was down since $($n.AddDays(-3).ToString('MM/dd/yyyy HH:mm:ss')))", "[$(& $stamp 2.2)] VERSION: OpenClaw 2026.12.17 -> 2026.12.19"
    New-Item -ItemType Directory -Force "$logs\daily" | Out-Null
    foreach ($a in 5, 4, 3, 1, 0) { $q = $n.Date.AddDays(-$a); $top = @(@{ msg = 'An error that has always been there'; count = 6 }); if ($a -lt 2) { $top += @{ msg = 'A new kind of error with quite a long text, so that it takes up more than the width of its column in the list of results'; count = 7 } }
        Save-Json @{ date = $q.ToString('yyyy-MM-dd'); firstAt = $q.ToString('s'); lastAt = $q.AddHours(20).ToString('s'); lines = 900; logBytes = 90000; stalls = @{ count = 9; totalSec = 300; longestSec = 40; byHourSec = @(1..24) }; hotTotalSec = 60; hotSpots = @(@{ frame = 'prepareArchive in session-store.mjs'; sec = 40; pct = 66 }); starts = @(@{ ready = $q.AddHours(3).ToString('s'); seconds = 190; plugins = @(@{ name = 'discord'; sec = 60 }); allPlugins = @{ discord = 60; browser = 20 } }); errors = @{ count = 13; warnCount = 40; kinds = $top.Count; top = $top } } "$logs\daily\openclaw-$($q.ToString('yyyy-MM-dd')).json" }
    $s = @('time,stallSec5'); for ($i = 0; $i -lt 1400; $i++) { $s += "$($n.AddMinutes(-5 * (1400 - $i)).ToString('yyyy-MM-ddTHH:mm')),$(if ($i % 90 -lt 6) { 120 } else { 4 })" }; Set-Content "$logs\stall-history.csv" $s
    Set-Content "$logs\startup-history.csv" 'time,seconds', "$($n.AddDays(-4).ToString('s')),190", "$($n.AddDays(-2.1).ToString('s')),240", "$($n.AddDays(-0.5).ToString('s')),230"
    Set-Content "$logs\upgrade-history.jsonl" (ConvertTo-Json -Compress -Depth 4 @{ id = 'a'; at = $n.AddDays(-2.2).ToString('s'); kind = 'upgrade'; from = '2026.12.17'; to = '2026.12.19'; backup = ''; up = $true; offlineSec = 402; steps = @{ doctor = 190; start = 171 } })
    $m = "$h\.openclaw\npm\projects\discord-1\node_modules\@openclaw\discord"; New-Item -ItemType Directory -Force $m | Out-Null   # a plugin for a newer OpenClaw
    Set-Content "$h\.openclaw\npm\projects\discord-1\package.json" '{"dependencies":{"@openclaw/discord":"x"}}'; Set-Content "$h\.openclaw\npm\projects\discord-1\package-lock.json" '{}'
    Set-Content "$m\openclaw.plugin.json" '{"id":"discord","name":"Discord"}'; Save-Json @{ name = '@openclaw/discord'; version = '2026.12.20'; openclaw = @{ compat = @{ pluginApi = '>=2026.12.20' } } } "$m\package.json"
    [void](New-Backup '2026-12-19T10-56-59.123-06-00' '2026.12.17')
    Save-Json @{ issues = @(@{ number = 211588; title = 'Loading the plugins freezes the gateway for minutes on Windows'; state = 'open'; url = 'https://github.com/openclaw/openclaw/issues/211588' }) } "$h\.openclaw\upgrade-tool-issues.json"

    # Known holes, as if looked up a minute ago, and something that OpenClaw's own check says.
    $nv = "$(& $NodeExe -v)".TrimStart('v'); $hole = { param($Id, $Package, $Severity, $Range) @{ id = "GHSA-$Id-0000-0000"; package = $Package; severity = $Severity; title = "A made-up hole with a title that is rather long, so that it takes up some room ($Id)"; range = $Range; fixed = '2026.12.21'; day = '2026-12-20'; from = 'github' } }
    Save-Json @{ at = $n.ToString('s'); asked = @('openclaw@2026.12.19', 'openclaw@2026.12.21', '@openclaw/discord@2026.12.20', "node@$nv"); from = @('github', 'npm'); node = @{ version = $nv; fixedIn = ''; day = '' }; list = @((& $hole 'aaaa' 'openclaw' 'high' '< 2026.12.21'), (& $hole 'bbbb' 'openclaw' 'medium' '< 2026.12.21'), (& $hole 'cccc' '@openclaw/discord' 'low' '< 2026.12.21')) } "$h\.openclaw\upgrade-tool-security.json"
    $env:FAKE_AUDIT = 'something.new=warn;gateway.trusted_proxies_missing=warn'; $env:FAKE_NEWEST = '2026.12.21'; Set-WatchdogState @{ lastNotifiedVersion = '2026.12.21' }   # already announced: no notification on the real screen

    $t = [IO.File]::ReadAllText("$Repo\upgrade-gui.ps1"); $wdTask = "OCUT windows $PID"
    $swap = [ordered]@{ 'if (-not $isAdmin) {' = 'if ($false) {'; 'Local\OpenClawUpgradeTool.Show' = "Local\OCUT-Show-$PID-SCREEN"; 'Global\OpenClawGatewayWatchdog' = "Global\OCUT-WD-$PID"; 'Global\OpenClawUpgradeToolAtWork' = "Global\OCUT-AW-$PID"
        'OpenClaw Gateway Watchdog"' = "$wdTask`""; "'OpenClaw Gateway Watchdog'" = "'$wdTask'"; "'OpenClaw Upgrade Tool (tray)'" = "'OCUT no such tray task'"; '18789' = "$port"; "OpenSubKey('Environment', `$true)" = "OpenSubKey('Environment', `$false)"
        'https://registry.npmjs.org' = 'http://127.0.0.1:9/npm'; 'https://api.github.com' = 'http://127.0.0.1:9'; 'https://nodejs.org' = 'http://127.0.0.1:9/node'
        "[Environment]::GetEnvironmentVariable('Path', `$scope)" = "''" }
    foreach ($k in $swap.Keys) { if (-not $t.Contains($k)) { throw "upgrade-gui.ps1 doesn't contain: $k" }; $t = $t.Replace($k, $swap[$k]) }
    $at = 'if ($Tray) { $form.Opacity = 0; $form.ShowInTaskbar = $false }'; $area = '[System.Windows.Forms.Screen]::FromControl($form).WorkingArea'
    foreach ($k in $at, $area) { if (-not $t.Contains($k)) { throw "upgrade-gui.ps1 doesn't contain: $k" } }; $plain = $t; $t = $t.Replace($at, "$hook`r`n$at")
    $script:tasks += $wdTask; Register-ScheduledTask -TaskName $wdTask -Action (New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit 0') -Force | Out-Null

    $windows = [ordered]@{ Uptime = 'Show-UptimeHistory'; Digests = 'Show-DigestViewer'; Results = 'Show-UpgradeImpact'; Notes = 'Show-DoctorNotes'; Freezes = 'Show-FreezeCauses'; PluginTimes = 'Show-PluginTimes'; Diagnose = 'Show-DiagnoseDialog'; Security = "Show-DiagnoseDialog 'security'"; Report = 'Show-UpstreamReport'
        Issues = 'Show-WatchedIssues'; AddIssue = 'Read-IssueNumber $form'; QuickSetup = 'Show-QuickSetup'; Tour = 'Show-Tour'; Backups = 'Show-Backups'; Settings = 'Show-SettingsDialog'; LiveLog = 'Show-LiveLogViewer'; Crashes = 'Show-CrashViewer'; Node = 'Show-NodeUpdate'
        Preflight = "Show-PreflightDialog '2026.12.20' 'Upgrade'"; Rollback = "Show-RollbackDialog 'Current version: OpenClaw 2026.12.19'"
        Restore = "Confirm-Restore `$form ([pscustomobject]@{ At = (Get-Date).AddDays(-3); Kind = ''; Tested = `$false; Detail = 'its database of the main agent is damaged'; Path = 'x'; Workspace = @() })"
        BringBack = "Confirm-Restore `$form ([pscustomobject]@{ At = (Get-Date).AddDays(-3); Kind = 'aside'; Tested = `$true; Detail = ''; Path = 'x'; Workspace = @() }) ([pscustomobject]@{ Version = '2026.12.19' })" }
    $env:OCUT_WINDOWS = (@($windows.Keys | ForEach-Object { "$_ :: $($windows[$_])" }) -join ' ;; ')
    $box = { param([string]$Title, [string[]]$Text) "o  $Title $('-' * (70 - $Title.Length))+"; $Text | ForEach-Object { "|  $("$_".PadRight(70))|" }; "+$('-' * 73)+" }; $runsLog = @()   # two upgrades, with what doctor said
    foreach ($a in 6, 2.2) { $runsLog += "$(& $stamp $a)  ==== Upgrade Now started (target: 2026.12.$(if ($a -eq 6) { 17 } else { 19 })) ===="
        $runsLog += @((& $box 'Cron' @('Access review (nothing was changed).', '1 automation will lose access at the next run:', '- morning-news: a tool it had until now')) + (& $box 'Disk space' @('80 GB are free.')) + $(if ($a -lt 3) { & $box 'Tokens and other things that run out' @('Warning: the token for the camera expires in 3 days, which is quite', 'soon, and this says so in more words than fit into one line of the list.') }) | ForEach-Object { "$(& $stamp $a)    $_" }) }
    # Both screens at the same time.
    $runs = @(foreach ($screen in 'this', 'small') {
        $dir = "$h\tool-$screen"; New-Item -ItemType Directory -Force $dir | Out-Null; $s = $t.Replace('-SCREEN', "-$screen"); if ($screen -eq 'small') { $s = $s.Replace($area, '(New-Object System.Drawing.Rectangle(0, 0, 1280, 672))') }
        [IO.File]::WriteAllText("$dir\upgrade-gui.ps1", $s); Copy-Item "$Repo\app.ico", "$Repo\openclaw-backup.ps1", "$Repo\install-watchdog-task.ps1" $dir; Copy-Item $script:wd "$dir\gateway-watchdog.ps1"; Save-Json @{ tourShown = $true } "$dir\upgrade-gui-prefs.json"; Set-Content "$dir\upgrade-gui-runs.log" $runsLog -Encoding UTF8
        $id = [HiddenDesktop]::Start("OCUT-$PID", "`"$ThisHost`" -NoProfile -STA -ExecutionPolicy Bypass -File `"$dir\upgrade-gui.ps1`" -TaskName `"OCUT NoSuch Task`"", $dir); [pscustomobject]@{ Screen = $screen; Dir = $dir; P = (Get-Process -Id $id) }
    })
    # And a PC without OpenClaw and without Node.js. Its own PATH is a key of the test's.
    $was = @{}; foreach ($k in 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'PATH', 'OCUT_WINDOWS') { $was[$k] = [Environment]::GetEnvironmentVariable($k) }
    $newWindows = [ordered]@{ Install = 'Show-InstallOpenClaw'; Diagnose = 'Show-DiagnoseDialog'; Security = "Show-DiagnoseDialog 'security'"; QuickSetup = 'Show-QuickSetup'; Node = 'Show-NodeUpdate'; DoInstall = 'Show-InstallOpenClaw' }
    $x = New-TestHome 'new-pc'; Remove-Folder "$x\AppData\Roaming\npm"; $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"; $env:FAKE_LAUNCHERS = 'real'; $env:OCUT_NEW_PC = '1'
    [void](New-FakeSite 18967 '26.15.1'); $env:OCUT_WINDOWS = (@($newWindows.Keys | ForEach-Object { "$_ :: $($newWindows[$_])" }) -join ' ;; ')
    $s = (Use-TestPlaces $t 18968 18967).Replace('127.0.0.1:9/', '127.0.0.1:18967/').Replace("$port", '18968').Replace('-SCREEN', '-new').Replace($wdTask, "$wdTask new").Replace("Global\OCUT-AW-$PID", "Global\OCUT-AWN-$PID"); Set-TestPath 'C:\Keep this'
    $dir = "$x\tool"; New-Item -ItemType Directory -Force $dir | Out-Null; [IO.File]::WriteAllText("$dir\upgrade-gui.ps1", $s); Copy-Item "$Repo\app.ico" $dir; Save-Json @{ tourShown = $true } "$dir\upgrade-gui-prefs.json"
    $id = [HiddenDesktop]::Start("OCUT-$PID", "`"$ThisHost`" -NoProfile -STA -ExecutionPolicy Bypass -File `"$dir\upgrade-gui.ps1`" -TaskName `"OCUT NoSuch Task`"", $dir); $runs += [pscustomobject]@{ Screen = 'new'; Dir = $dir; P = (Get-Process -Id $id) }
    # The same as on its very first launch, with nobody there who clicks anything.
    $f = New-TestHome 'first-launch'; Remove-Folder "$f\AppData\Roaming\npm"; $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"
    $s = (Use-TestPlaces $plain 18968 18967).Replace('127.0.0.1:9/', '127.0.0.1:18967/').Replace("$port", '18968').Replace('-SCREEN', '-first').Replace($wdTask, "$wdTask new")
    New-Item -ItemType Directory -Force "$f\tool" | Out-Null; [IO.File]::WriteAllText("$f\tool\upgrade-gui.ps1", $s); Copy-Item "$Repo\app.ico" "$f\tool"
    $first = Get-Process -Id ([HiddenDesktop]::Start("OCUT-$PID", "`"$ThisHost`" -NoProfile -STA -ExecutionPolicy Bypass -File `"$f\tool\upgrade-gui.ps1`" -TaskName `"OCUT NoSuch Task`"", "$f\tool"))
    foreach ($k in $was.Keys) { Set-Item "env:$k" $was[$k] }; $env:OCUT_NEW_PC = ''
    $until = (Get-Date).AddMinutes(5)
    do { Start-Sleep -Milliseconds 500; $log = @(Get-Content "$f\tool\upgrade-gui.log" -Encoding UTF8 -ErrorAction SilentlyContinue) } until ("$log" -match 'Install check: |Quick setup' -or $first.HasExited -or (Get-Date) -gt $until)
    if (-not $first.HasExited) { Stop-Process -Id $first.Id -Force }; Check 'the first launch on a PC without OpenClaw opens the installation by itself' ("$log" -match 'Install check: OpenClaw none' -and "$log" -notmatch 'Quick setup|\bERROR\b') "$($log[-1])"
    foreach ($r in $runs) {
        $on = $(if ($r.Screen -eq 'small') { ', on a small screen' } elseif ($r.Screen -eq 'new') { ', on a PC without OpenClaw' })
        $ended = $r.P.WaitForExit([int][math]::Max(1000, ($until - (Get-Date)).TotalMilliseconds)); $open = @([HiddenDesktop]::Titles()) -join ' | '; if (-not $ended) { Stop-Process -Id $r.P.Id -Force }
        $log = @(Get-Content "$($r.Dir)\upgrade-gui.log" -Encoding UTF8 -ErrorAction SilentlyContinue)
        Check "every window was tried$on" ($ended -and "$log" -match 'WINDOWS all done') "still open: $open; last: $($log[-1])"
        foreach ($w in @('Main window') + @($(if ($r.Screen -eq 'new') { $newWindows } else { $windows }).Keys)) {
            $of = @($log | Where-Object { $_ -match "  WINDOW $w(?: at its smallest|, step \d+)?: (?!done)" } | ForEach-Object { $_ -replace '^\S+\s+WINDOW ', '' })
            Check "$w opens, all of its text fits, and it closes$on" (-not $of -and @($log | Where-Object { $_ -like "*WINDOW ${w}: done" }).Count) ($of -join ' || ')
        }
        if ($r.Screen -eq 'new') {
            $row = "$(@($log | Where-Object { $_ -match '  MAIN ' })[0])"; Check 'its main window offers to install OpenClaw, and nothing that needs one' ($row -match "Gateway: none yet .*\| OpenClaw isn't installed on this PC \| &Install OpenClaw\.\.\. \| 1000011$") $row
            $rows = @($log | Where-Object { $_ -match '  ROW ' }); Check 'so does Diagnose, for each part that is missing' (@($rows | Where-Object { $_ -match '\| (Node\.js|openclaw command) \|.*\| Install (Node\.js|OpenClaw)\.\.\.$|\| Gateway task \|.*\| Set It Up\.\.\.$' }).Count -eq 3) ($rows -join ' || ')
            $row = @($log | Where-Object { $_ -cmatch '  INSTALL ' } | ForEach-Object { $_ -creplace '^.*  INSTALL ', '' }) -join ' / '; Check "one click installs both, and the window comes back with OpenClaw's own setup" ($row -eq "Install Node.js and OpenClaw | 9658 9675 9675 9675 9675 / Install Node.js and OpenClaw | 9658 9675 9675 9675 9675 / Open OpenClaw's Setup | 10003 10003 9658 9675 9675") $row
            Check 'both are really there, and on its PATH' ((Test-Path "$x\AppData\Roaming\npm\node_modules\openclaw\openclaw.mjs") -and (Get-TestPath) -eq "$x\AppData\Local\Programs\nodejs\node-26.15.1;C:\Keep this;$x\AppData\Roaming\npm") (Get-TestPath)
        } else {
        Check "the tour goes all the way$on" ("$log" -match 'TOUR of 11 steps')
        $row = @($log | Where-Object { $_ -match '  ROW .*\| Plugins \|' })[0]; Check "Diagnose offers to update a plugin that's too new$on" ($row -match "OpenClaw leaves out Discord: too new for it.*\| Update Plugins$") "$row"
        $row = @($log | Where-Object { $_ -match "  ROW .*\| Doctor's notes \|" })[0]; Check "and shows what doctor left for the user$on" ($row -match "2 notes worth a look from the upgrade to 2026\.12\.19, 1 new\s*\| Doctor's Notes$") "$row"
        $row = @($log | Where-Object { $_ -match '  ROW .*\| OpenClaw \|' })[0]; Check "Security Check lists the known holes$on" ($row -match "Problem\s*\| OpenClaw \| OpenClaw 2026\.12\.19 has 2 known security holes \(1 high, 1 medium\)\. OpenClaw 2026\.12\.21 closes all of them\. \| Upgrade to 2026\.12\.21\.\.\.$") "$row"
        $row = @($log | Where-Object { $_ -match '  ROW Hidden ' })[0]; Check "and what OpenClaw's own check says can be hidden$on" ("$log" -match 'HIDE \S.* \| True True' -and $row -match "\| OpenClaw's check \| Title of something\.new") "$row / $(@($log | Where-Object { $_ -match '  HIDE ' })[0])"
        $row = @($log | Where-Object { $_ -match '  LATEST ' })[0]; Check "the main window counts them, and says how many the new version closes$on" ($row -match 'LATEST Latest on npm: 2026\.12\.21  -- fixes 2 security holes \| Security \(3\)$') "$row"
        $row = @($log | Where-Object { $_ -match '  NOTES: ' })[0]; Check "a note can be hidden and shown again$on" ($row -match "NOTES: 1 left after hiding one, 3 with it, 'Show It Again', then 2$") "$row"
        }
        $still = @($log | Where-Object { $_ -match '  STILL (\d+)' -and [int]$Matches[1] -ge 10 }); Check "no window stands still for 10 seconds$on" (-not $still) ($still -join ' || ')
        $err = @($log | Where-Object { $_ -match '\bERROR\b' -and $_ -notmatch 'WINDOW ' }); Check "no errors in its log$on" (-not $err) ($err -join ' || ')
        if ($env:OCUT_SHOTS) { $to = "$env:OCUT_SHOTS\$($r.Screen)"; New-Item -ItemType Directory -Force $to | Out-Null; Copy-Item "$($r.Dir)\*.png", "$($r.Dir)\upgrade-gui.log" $to }
    }
    [HiddenDesktop]::Close()
}
