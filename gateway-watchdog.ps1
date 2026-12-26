<#
OpenClaw gateway health watchdog.
Run on a recurring schedule (every 5 min) via the "OpenClaw Gateway Watchdog" Scheduled Task,
registered by this tool's installer (optional task) or by hand -- see README.

Behavior:
- Probes http://127.0.0.1:<Port>/ each run.
- On the first failure after being up, logs it but does not alert yet (avoids false positives
  from normal slow cold starts, which can take several minutes on a loaded machine).
- If still down after $alertAfterMin, sends a toast notification once per outage.
- If still down after $restartAfterMin, attempts an automatic restart by triggering the
  gateway's own Scheduled Task directly (non-blocking, since starts can take several
  minutes), at most once per $restartCooldownMin to avoid restart-storming a gateway that
  is itself just slow to come up.
- Sends a "back up" toast when it recovers from a down state.
- On the first failed probe of an outage, saves a snapshot to logs\gateway-down\<time>\: the
  tail of OpenClaw's own log, who holds the gateway state lock, OpenClaw processes, the gateway
  task's state, and recent Windows errors. Two gateway deaths on 2026-12-11 left no trace of
  why; this keeps the evidence. The upgrade tool also calls this with -SnapshotOnly when it sees
  the gateway go down, or before it stops a lock holder.
- Each DOWN line also says who holds the gateway state lock -- an OpenClaw command running
  locally while the gateway is down keeps any new gateway from starting.
- Once the gateway has been down 8+ minutes, if an OpenClaw command (not a gateway) has held
  the gateway state lock for 10+ minutes, stops it (after a snapshot) before restarting -- the
  restarted gateway would otherwise just wait on the lock. -UnblockAfterMin 0 turns this off.
- If the gateway process itself is alive but hasn't answered for 15+ minutes (and has been
  running at least that long), stops it (after a snapshot) and starts the task again -- a gateway
  hung in "starting" otherwise blocks every restart. -StuckAfterMin 0 turns this off.
- Twice a day while the gateway is up, checks npm for a newer OpenClaw and notifies once per
  new version.
- While the gateway is up, warns once per episode when OpenClaw's own log shows its main thread
  frozen $StallWarnSec+ seconds of the last 10 minutes ("struggling"). -StallWarnSec 0 turns it off.
- Optional pre-emptive restart (off by default; the upgrade tool's Settings or -PreemptAfterMin):
  a gateway that has been struggling for 20+ minutes in a row, and has been running at least
  45 minutes (start-up itself stalls heavily), is restarted -- at most once every 6 hours.
- Records each run's stall seconds in logs\stall-history.csv (the tool's stall heatmap).
- When the gateway was frozen $FreezeSec+ seconds in 5 minutes, works out why (Windows kept it on the
  processor's slow cores, the PC was busy, its memory had been moved out to disk, or OpenClaw itself was
  busy) and records it in logs\freeze-history.jsonl; the "struggling" notification says it too.
  -FreezeSec 0 turns it off.
- If asked to (-SetSpeed Full, which the upgrade tool runs), gives the gateway full speed: normal
  priority and any of the processor's cores, instead of the way Windows treats a background program. It
  keeps it that way, from the first run after each start, and does the same for the programs it starts.
  -SpeedTest measures what Windows does with background programs on this PC.
- Keeps a daily digest of OpenClaw's own log in logs\daily\ (OpenClaw deletes yesterday's log):
  stalls per hour, the profiler's hottest code, start-ups and errors. New start-ups get a STARTUP
  line and a row in logs\startup-history.csv; one that took $SlowStartupMin+ minutes also sends a
  notification naming the plugins that held it up. -SlowStartupMin 0 turns that off.
- Logs VERSION lines when the installed OpenClaw changes, and NODE lines when the gateway's Node.js does.
- Watched OpenClaw issues (listed by the upgrade tool in upgrade-tool-issues.json): every 6 hours
  while the gateway is up, notifies when one is closed or reopened, and names the first release
  whose notes mention it or the pull request that fixed it. -IssuesOnly checks them right away.
- Scheduled backups (switched on in the upgrade tool's Backups window): starts openclaw-backup.ps1 as
  its own process when one is due and the gateway is up, and notifies once when backups or the second
  copy start failing.
- Every half hour while the gateway is up, asks it which chat channels (Discord, Telegram, ...) are
  connected, and notifies when one that was has been gone for 10 minutes, and when it's back: a gateway
  that answers can still have lost Discord. The upgrade tool's Settings can turn it off.
- Waits while the upgrade tool is at work (an upgrade, a restore, ...). If that was cut off, because the
  PC restarted or the tool was closed, it says so and watches the gateway again.
- On a PC where OpenClaw has no gateway yet, it waits without a word until there is one.
- Low disk space: notifies once when the system drive has less than $LowDiskGB GB free (and again under
  2 GB), with what it was a week ago and what of OpenClaw's own could be cleared.
- If a Discord webhook is set up in the upgrade tool's Settings, posts its alerts there too.

Toast notifications use the BurntToast module if it's installed, otherwise Windows' own toast
API through Windows PowerShell (always present), so they work on a fresh install too.

State persisted in watchdog-state.json next to this script, so this stays correct across
separate task runs.
#>

param(
    [string]$GatewayTaskName = "OpenClaw Gateway",
    [int]$Port = 18789,
    # Just save a gateway-down snapshot and exit (used by the upgrade tool). Without -Force, a
    # snapshot is skipped when another was taken in the last 10 minutes (same outage).
    [switch]$SnapshotOnly,
    [string]$Reason = "requested",
    [switch]$Force,
    # Auto-unblock: once the gateway has been down long enough to restart it, an OpenClaw
    # command (not a gateway) that has held the gateway state lock for this many minutes is
    # stopped first -- otherwise the restarted gateway just waits on the lock. 0 turns it off.
    [int]$UnblockAfterMin = 10,
    # Stuck gateway: a gateway process that has been running this many minutes while the gateway
    # has been unreachable for as long is restarted -- starting the gateway task again does
    # nothing while it's alive. 0 turns it off.
    [int]$StuckAfterMin = 15,
    # A gateway that has its port open but didn't answer within 10 seconds is asked once more, this many
    # seconds long: on an overloaded PC a slow answer is no outage. 0 turns the second try off.
    [int]$SlowProbeSec = 30,
    # Just gone down, with its port still open: asked once more at the end of the run, for up to this long (0 = off).
    [int]$AskAgainSec = 60,
    # Early warning: seconds of main-thread stalls within 10 minutes (or one stall of 60+ s) that
    # count as "struggling" while the gateway still answers. 0 turns it off.
    [int]$StallWarnSec = 240,
    # What froze it: work out and record the reason when the main thread was frozen this many seconds
    # in the last 5 minutes. 0 turns it off.
    [int]$FreezeSec = 45,
    # Pre-emptive restart: restart a gateway that has been "struggling" this many minutes in a row
    # (see -StallWarnSec), before it falls over by itself. -1 = use the upgrade tool's Settings
    # (upgrade-tool-watchdog.json; off unless switched on there), 0 = off.
    [int]$PreemptAfterMin = -1,
    # Slow start-up: notify (toast, and Discord if set up) when the gateway took this many minutes
    # or more from process start to "ready". 0 turns it off.
    [int]$SlowStartupMin = 15,
    # While the gateway is down: turn its scheduled task back on if it's been turned off, and
    # remove a gateway lock left behind by a process that's gone. Once per outage. $false = off.
    [bool]$AutoFix = $true,
    # Upgrade results: this many days after an OpenClaw or Node.js change, compare the week before
    # with the days since (start-up time, frozen time, outages, errors) and notify. 0 turns it off.
    [int]$ImpactAfterDays = 3,
    # Low disk space: notify when the system drive has less than this many GB free. -1 = use the
    # upgrade tool's Settings (upgrade-tool-watchdog.json; 10 unless changed there), 0 = off.
    [int]$LowDiskGB = -1,
    # Channels: ask the gateway this often (minutes) whether Discord and the others are connected. It takes
    # a start of OpenClaw's command, about 7 seconds of one processor core. -1 = use the upgrade tool's
    # Settings (upgrade-tool-watchdog.json; every 30 minutes unless switched off there), 0 = off.
    [int]$ChannelEveryMin = -1,
    # OpenClaw's own scheduled jobs: ask this often (minutes) whether one keeps failing. The same cost, and the
    # same setting: -1 = every 120 minutes unless switched off there, 0 = off.
    [int]$JobEveryMin = -1,
    # Known security holes in the installed OpenClaw, its plugins and Node.js: look them up this often (hours).
    # 0 turns it off.
    [int]$SecurityEveryHours = 24,
    # Just print the before/after comparison for every known upgrade as JSON and exit (used by the
    # upgrade tool's Uptime window). -RunsLog adds the upgrade tool's own run log as a source.
    [switch]$ImpactOnly,
    [string]$RunsLog = '',
    # Just change how fast the gateway may run (its task and the running gateway), print what was done as
    # JSON and exit: Full, and kept that way from then on, or Background, as Windows does it by itself.
    [ValidateSet('', 'Full', 'Background')][string]$SetSpeed = '',
    # Just measure (about 10 seconds) which cores Windows gives a background program on this PC and what
    # full speed changes, print it as JSON, remember it for the upgrade tool, and exit. It uses a task of
    # its own, removed afterwards, that runs this script with -SpeedProbe <file for the result>.
    [switch]$SpeedTest,
    [string]$SpeedProbe = '',
    # Just check the watched OpenClaw issues now, record what changed (no notifications) and print
    # it as JSON (used by the upgrade tool's Watched Issues window).
    [switch]$IssuesOnly
)

$ErrorActionPreference = 'Stop'

$logDir   = "$env:USERPROFILE\.openclaw\logs"
$snapRoot = "$logDir\gateway-down"
$lockPath = "$env:USERPROFILE\.openclaw\tmp\openclaw\gateway.state.lock"
$snapKeep = 30

# --- Speed test ----------------------------------------------------------------------------------
# The same short calculation twice in one program: as Task Scheduler started it, like the gateway, and
# then told never to slow down.
if ($SpeedProbe) {
    try {
        Add-Type -TypeDefinition @'
using System; using System.Diagnostics; using System.Runtime.InteropServices; using System.Threading;
public static class OCProbe {
  [StructLayout(LayoutKind.Sequential)] struct Throttle { public uint Version, Control, State; }
  [DllImport("kernel32.dll")] static extern uint GetCurrentProcessorNumber();
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")] static extern bool SetPriorityClass(IntPtr h, uint c);
  [DllImport("kernel32.dll")] static extern bool SetProcessInformation(IntPtr h, int c, ref Throttle v, int l);
  [DllImport("kernel32.dll")] static extern bool GetSystemCpuSetInformation(IntPtr b, int l, out int r, IntPtr p, int f);
  static bool[] slow = new bool[256]; static double sink;
  public static int SlowCores() {
    int len, max = 0, n = 0; GetSystemCpuSetInformation(IntPtr.Zero, 0, out len, IntPtr.Zero, 0); if (len <= 0) return 0;
    IntPtr b = Marshal.AllocHGlobal(len);
    try {
      if (!GetSystemCpuSetInformation(b, len, out len, IntPtr.Zero, 0)) return 0;
      for (int o = 0; o < len; o += Marshal.ReadInt32(b, o)) max = Math.Max(max, Marshal.ReadByte(b, o + 18));
      for (int o = 0; o < len; o += Marshal.ReadInt32(b, o)) if (Marshal.ReadByte(b, o + 18) < max) { slow[Marshal.ReadByte(b, o + 14)] = true; n++; }
    } finally { Marshal.FreeHGlobal(b); }
    return n;
  }
  public static void FullSpeed() { SetPriorityClass(GetCurrentProcess(), 0x20); var t = new Throttle { Version = 1, Control = 1 }; SetProcessInformation(GetCurrentProcess(), 4, ref t, 12); }
  // Per cent of the work done on fast cores, and pieces of work per second.
  public static double[] Work(int threads, double sec) {
    long fast = 0, all = 0; var sw = Stopwatch.StartNew(); var t = new Thread[threads];
    for (int i = 0; i < threads; i++) { t[i] = new Thread(() => {
      double x = 1; long f = 0, n = 0;
      while (sw.Elapsed.TotalSeconds < sec) { for (int k = 0; k < 20000; k++) x = Math.Sqrt(x + k); n++; if (!slow[GetCurrentProcessorNumber() & 255]) f++; }
      Interlocked.Add(ref fast, f); Interlocked.Add(ref all, n); sink = x;
    }); t[i].Start(); }
    foreach (var y in t) y.Join();
    return new double[] { 100.0 * fast / Math.Max(1, all), all / sw.Elapsed.TotalSeconds };
  }
}
'@
        $n = [OCProbe]::SlowCores(); $a = [OCProbe]::Work(2, 2.5); [OCProbe]::FullSpeed(); Start-Sleep -Milliseconds 200; $b = [OCProbe]::Work(2, 2.5)
        $r = [ordered]@{ slow = $n; asIs = @{ fast = [math]::Round($a[0]); work = [math]::Round($a[1]) }; full = @{ fast = [math]::Round($b[0]); work = [math]::Round($b[1]) } }
    } catch { $r = @{ error = $_.Exception.Message } }
    Set-Content -LiteralPath "$SpeedProbe.part" -Value (ConvertTo-Json $r -Compress) -Encoding ASCII
    Move-Item -LiteralPath "$SpeedProbe.part" -Destination $SpeedProbe -Force
    exit 0
}
if ($SpeedTest) {
    $name = "OpenClaw Upgrade Tool (speed test $PID)"; $f = Join-Path ([IO.Path]::GetTempPath()) "openclaw-speedtest-$PID.json"; $sys = "$env:SystemRoot\System32"
    try {
        # Like OpenClaw's own gateway task: the user's, not elevated, Task Scheduler's usual priority.
        $action = New-ScheduledTaskAction -Execute "$sys\conhost.exe" -Argument "--headless `"$sys\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$PSCommandPath`" -SpeedProbe `"$f`""
        $who = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 3)
        Register-ScheduledTask -TaskName $name -Action $action -Principal $who -Settings $set -Description 'Short speed test by the Unofficial Upgrade Tool for OpenClaw; removed when it is done.' -Force | Out-Null
        Start-ScheduledTask -TaskName $name
        $end = (Get-Date).AddSeconds(90); while (-not (Test-Path -LiteralPath $f) -and (Get-Date) -lt $end) { Start-Sleep -Milliseconds 300 }
        if (-not (Test-Path -LiteralPath $f)) { throw "the test didn't finish within 90 seconds" }
        $r = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
        if ($r.PSObject.Properties['error']) { throw $r.error }
        $r | Add-Member -NotePropertyName at -NotePropertyValue (Get-Date).ToString('s')
        $r | Add-Member -NotePropertyName build -NotePropertyValue "$([Environment]::OSVersion.Version)"
        $j = ConvertTo-Json $r -Compress; Set-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-speedtest.json" -Value $j -Encoding ASCII; $j
    } catch { "ERROR: $($_.Exception.Message.Trim())" }
    finally { Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $f, "$f.part" -Force -ErrorAction SilentlyContinue }
    exit 0
}

# Task Scheduler starts this script like it starts the gateway: on the slow cores, with low priority (see
# "What froze it" below). On 2026-12-24, while another program was compiling, a run that normally takes 3
# seconds took 105, and a gateway that's down waits for it. So full speed for itself, first thing. Without
# Add-Type, which would start the C# compiler, and that on the slow cores again.
function Set-OwnFullSpeed {
    $b = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly((New-Object Reflection.AssemblyName 'OCSelf'), [Reflection.Emit.AssemblyBuilderAccess]::Run)
    $t = $b.DefineDynamicModule('OCSelf').DefineType('OCSelf', 'Public, Class')
    foreach ($f in @(@('SetProcessInformation', 'kernel32.dll', [bool]), @('NtSetInformationProcess', 'ntdll.dll', [int]))) {
        $t.DefinePInvokeMethod($f[0], $f[1], 'Public, Static, PinvokeImpl', [Reflection.CallingConventions]::Standard, $f[2], [type[]]@([IntPtr], [int], [uint32[]], [int]),
            [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Auto).SetImplementationFlags('PreserveSig')
    }
    $x = $t.CreateType(); $me = [Diagnostics.Process]::GetCurrentProcess()
    [void]$x::SetProcessInformation($me.Handle, 4, [uint32[]]@(1, 1, 0), 12)   # never slow it down
    $me.PriorityClass = 'Normal'; [void]$x::NtSetInformationProcess($me.Handle, 33, [uint32[]]@(2), 4); [void]$x::SetProcessInformation($me.Handle, 0, [uint32[]]@(5), 4)
}
try { Set-OwnFullSpeed } catch {}

# Whether the process with the lock's number is the one that wrote it. After a restart of the PC, Windows can give that
# number to any program. OpenClaw takes that one for a running gateway then, and doesn't start (its issue #160061).
function Test-LockOwner($Born, $Lock) {
    if (-not $Born) { return $true }
    try { $at = [double]$Lock.startTime; if ($at -gt 1e12 -and $at -lt 1e14) { return [math]::Abs(($Born.ToUniversalTime() - [datetime]'1970-01-01').TotalMilliseconds - $at) -lt 5000 } } catch {}
    try { $at = $(if ($Lock.createdAt -is [datetime]) { $Lock.createdAt } else { [datetime]::Parse("$($Lock.createdAt)", [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind') }); return $Born.ToUniversalTime() -le $at.ToUniversalTime().AddSeconds(30) } catch {}
    $true
}
# The node.exe that the gateway is started with, as its start file says. '' if that says nothing.
function Get-GatewayNodePath {
    try { $m = [regex]::Match([IO.File]::ReadAllText("$env:USERPROFILE\.openclaw\gateway.cmd"), '(?im)^\s*(?:"([^"\r\n]+\\node\.exe)"|([a-z%]\S*\\node\.exe)\s)'); if ($m.Success) { return [Environment]::ExpandEnvironmentVariables("$($m.Groups[1].Value)$($m.Groups[2].Value)") } } catch {}
    ''
}
# Who holds OpenClaw's gateway state lock. Same idea as Get-GatewayLockHolder in upgrade-gui.ps1
# (kept separate: this script must run on its own from Task Scheduler). The holder is often a
# respawned child whose own command line is just `node --import data:...`, so the OpenClaw
# command and the program that launched it come from walking up its parents. TopPid is the
# outermost OpenClaw process -- killing its tree removes the holder. Kind is $null when the
# command lines can't be read (an elevated process seen from this non-elevated task).
function Get-LockHolder {
    if (-not (Test-Path -LiteralPath $lockPath)) { return [pscustomobject]@{ State = 'none'; Text = 'no lock file' } }
    try {
        $fs = [System.IO.File]::Open($lockPath, 'Open', 'Read', 'ReadWrite, Delete')
        try { $raw = (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        $lock = $raw.Substring(0, $raw.LastIndexOf('}') + 1) | ConvertFrom-Json
    } catch { return [pscustomobject]@{ State = 'unreadable'; Text = "lock file unreadable: $($_.Exception.Message)" } }
    $h = [ordered]@{ State = ''; Text = ''; Pid = [int]$lock.pid; Role = "$($lock.role)"; Phase = "$($lock.startupPhase)"; Kind = $null; TopPid = 0; Started = $null; Launcher = $null; NowIs = '' }
    $byId = @{}
    foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) { $byId[[int]$p.ProcessId] = $p }
    $proc = $byId[$h.Pid]
    if (-not $proc -or -not (Test-LockOwner $proc.CreationDate $lock)) {
        if ($proc) { $h.NowIs = "$($proc.Name)" }
        $h.State = 'stale'; $h.Text = "role=$($h.Role) PID $($h.Pid) ($(if ($proc) { "that number is $($proc.Name)'s now" } else { 'not running' }) -- stale)"
        return [pscustomobject]$h
    }
    # OpenClaw 2026.12.20 leaves this on "starting" for good. One that has answered isn't.
    if ("$($state.answered)" -eq "$($h.Pid)") { $h.Phase = '' }
    $top = $proc; $cur = $proc
    for ($i = 0; $i -lt 12 -and $cur; $i++) {
        $cl = "$($cur.CommandLine)"
        if ($cl -match 'index\.js"?\s+gateway') { if (-not $h.Kind) { $h.Kind = 'gateway' }; $top = $cur }
        elseif ($cl -match 'openclaw\.mjs"?\s+([\w-]+)') { if (-not $h.Kind) { $h.Kind = $Matches[1] }; $top = $cur }
        elseif ($cur.Name -in @('node.exe', 'cmd.exe', 'conhost.exe') -or ($cur.Name -in @('powershell.exe', 'pwsh.exe') -and $cl -match 'openclaw')) { }
        else {
            $script_ = if ($cl -match '([^\\/"\s]+\.(py|ps1|js|mjs|cjs|ts|sh|cmd|bat|vbs))\b') { " $($Matches[1])" } else { '' }
            $h.Launcher = "$($cur.Name -replace '\.exe$', '')$script_ (PID $($cur.ProcessId))"
            break
        }
        $parent = $byId[[int]$cur.ParentProcessId]
        if (-not $parent -or [int]$parent.ProcessId -eq [int]$cur.ProcessId -or
            ($parent.CreationDate -and $cur.CreationDate -and $parent.CreationDate -gt $cur.CreationDate)) { break }
        $cur = $parent
    }
    $h.TopPid = [int]$top.ProcessId
    $h.Started = $top.CreationDate
    $h.State = if ($h.Role -eq 'gateway' -or $h.Kind -eq 'gateway') { 'gateway' } else { 'blocker' }
    $what = if ($h.Kind) { "openclaw $($h.Kind)" } else { "$($proc.Name), command line unreadable" }
    $from = if ($h.Launcher) { ", from $($h.Launcher)" } else { '' }
    $phase = if ($h.Phase) { ", phase $($h.Phase)" } else { '' }
    $h.Text = "role=$($h.Role) PID $($h.Pid) ($what, started $($h.Started)$from$phase)"
    [pscustomobject]$h
}
function Get-LockHolderText { (Get-LockHolder).Text }

# Why the gateway isn't answering, in plain words, from what can be seen without OpenClaw's help:
# the gateway task, the port, the state lock and the disk. Code is what the auto-fixes go by.
function Get-DownCause($h) {
    $c = { param($code, $text, $hint) [pscustomobject]@{ Code = $code; Text = $text; Hint = $hint } }
    $disk = ''
    try {
        $d = Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction Stop
        if ($d.Free -lt 1GB) { $disk = " The disk is nearly full ({0:N1} GB free)." -f ($d.Free / 1GB) }
    } catch {}
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop } catch {
        # On an overloaded PC the lookup itself can fail: that doesn't mean the task is missing.
        if ("$($_.CategoryInfo.Category)" -eq 'ObjectNotFound') { return & $c 'no-task' "the '$GatewayTaskName' scheduled task is missing.$disk" "Run 'openclaw gateway install' to put it back." }
    }
    if ($task.State -eq 'Disabled') {
        return & $c 'task-disabled' "the gateway's scheduled task is turned off.$disk" "Turn it on in Task Scheduler, or use Diagnose & Fix."
    }
    if (Test-PortListening) {
        # Only for the name: Get-NetTCPConnection is slow, and on an overloaded PC it can fail.
        $p = $null; try { $p = Get-Process -Id (@(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop)[0].OwningProcess) -ErrorAction Stop } catch {}
        if ($p -and $p.ProcessName -ne 'node') {
            return & $c 'port-taken' "port $Port is taken by $($p.ProcessName) (PID $($p.Id)), so the gateway can't listen there.$disk" "Close that program, or move it to another port."
        }
        return & $c 'frozen' "the gateway is listening on port $Port but not answering -- busy or frozen.$(Get-JamText)$disk" "The watchdog restarts a gateway that stays like this for $StuckAfterMin min."
    }
    switch ($h.State) {
        'stale' { return & $c 'stale-lock' "a gateway lock left behind by a process that's gone (PID $($h.Pid)$(if ($h.NowIs) { "; Windows has given that number to $($h.NowIs) since, which OpenClaw takes for a running gateway" })).$disk" "The watchdog removes it." }
        'blocker' {
            $pn = try { (Get-Process -Id $h.Pid -ErrorAction Stop).ProcessName } catch { 'a process' }
            $who = if ($h.Kind) { "the OpenClaw command 'openclaw $($h.Kind)' (PID $($h.Pid))" } else { "$pn (PID $($h.Pid))" }
            $from = if ($h.Launcher -and $h.Launcher -notlike "*(PID $($h.Pid))") { ", started by $($h.Launcher)" } else { '' }
            return & $c 'blocked' "$who is holding the gateway's lock$from.$disk" "The watchdog stops it after $UnblockAfterMin min."
        }
        'gateway' {
            if ("$($state.answered)" -eq "$($h.Pid)") { return & $c 'frozen' "the gateway process (PID $($h.Pid)) still runs, but doesn't listen on port $Port any more.$disk" "The watchdog restarts a gateway that stays like this for $StuckAfterMin min." }
            $age = if ($h.Started) { " for {0:N0} min" -f ((Get-Date) - $h.Started).TotalMinutes } else { '' }
            $phase = if ($h.Phase) { " (phase: $($h.Phase))" } else { '' }
            return & $c 'starting' "the gateway process (PID $($h.Pid)) has been starting$age$phase and isn't answering yet.$disk" "Start-ups here can take 10-20 minutes."
        }
        'unreadable' { return & $c 'lock-unreadable' "the gateway's lock file can't be read ($($h.Text)).$disk" '' }
    }
    $exe = Get-GatewayNodePath
    if ($exe -and -not (Test-Path -LiteralPath $exe)) { return & $c 'node-gone' "the Node.js that it's set to use is gone ($exe).$disk" "Run 'openclaw gateway install --force' in a terminal window: that writes the gateway's start file anew." }
    $last = ''
    try {
        $i = $task | Get-ScheduledTaskInfo
        if ($i.LastRunTime -and $i.LastRunTime.Year -gt 2000) { $last = " Its task last ran at {0:HH:mm} (result 0x{1:X})." -f $i.LastRunTime, $i.LastTaskResult }
    } catch {}
    if ($task.State -eq 'Running') {
        return & $c 'launching' "the gateway task is running, but no gateway process has started yet.$last$disk" ''
    }
    & $c 'not-running' "no gateway process is running.$last$disk" "The watchdog starts it at $restartAfterMin min."
}

# Threads waiting for a processor: when they pile up, everything is slow, also with much of the processor free.
function Get-JamText {
    try { $n = [int](Get-CimInstance Win32_PerfFormattedData_PerfOS_System -Property ProcessorQueueLength -OperationTimeoutSec 15 -ErrorAction Stop).ProcessorQueueLength; if ($n -ge 2 * [Environment]::ProcessorCount) { return " This PC is overloaded: $n threads are waiting for a processor." } } catch {}
    ''
}
function Test-PortListening { foreach ($l in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) { if ($l.Port -eq $Port) { return $true } }; $false }

function Test-GatewayPortOpen {
    $c = New-Object System.Net.Sockets.TcpClient
    try { $a = $c.BeginConnect('127.0.0.1', $Port, $null, $null); ($a.AsyncWaitHandle.WaitOne(1000) -and $c.Connected) }
    catch { $false } finally { $c.Close() }
}

# Returns the snapshot folder, or $null if skipped. Every section is best-effort: a snapshot that
# half-fails still beats none.
function New-GatewaySnapshot([string]$Why, [bool]$Always) {
    New-Item -ItemType Directory -Force -Path $snapRoot | Out-Null
    $newest = Get-ChildItem $snapRoot -Directory -ErrorAction SilentlyContinue | Sort-Object CreationTime -Descending | Select-Object -First 1
    if (-not $Always -and $newest -and ((Get-Date) - $newest.CreationTime).TotalMinutes -lt 10) { return $null }
    $dir = Join-Path $snapRoot (Get-Date -Format 'yyyy-MM-dd_HHmmss')
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $s = New-Object System.Collections.Generic.List[string]
    $s.Add("Gateway-down snapshot  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $s.Add("Reason: $Why")
    $s.Add("Port $Port listening now: $(Test-GatewayPortOpen)")
    $s.Add("")
    $s.Add("== Gateway state lock ==")
    try { $s.Add((Get-LockHolderText)) } catch { $s.Add("error: $($_.Exception.Message)") }
    try {
        if (Test-Path -LiteralPath $lockPath) {
            $raw = [System.IO.File]::ReadAllText($lockPath)
            $s.Add($raw.Substring(0, $raw.LastIndexOf('}') + 1))
        }
    } catch {}
    $s.Add("")
    $s.Add("== Scheduled tasks ==")
    foreach ($tn in @($GatewayTaskName, 'OpenClaw Gateway Watchdog')) {
        try {
            $t = Get-ScheduledTask -TaskName $tn -ErrorAction Stop
            $i = $t | Get-ScheduledTaskInfo
            $s.Add(("{0}: {1}, last run {2}, last result 0x{3:X}" -f $tn, $t.State, $i.LastRunTime, $i.LastTaskResult))
        } catch { $s.Add("${tn}: $($_.Exception.Message)") }
    }
    $s.Add("")
    $s.Add("== OpenClaw processes ==")
    try {
        $procs = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            $_.Name -eq 'node.exe' -and ("$($_.CommandLine)" -match 'openclaw' -or -not $_.CommandLine) })
        if (-not $procs.Count) { $s.Add("(none)") }
        foreach ($p in $procs) {
            $cl = "$($p.CommandLine)"
            if ($cl.Length -gt 400) { $cl = $cl.Substring(0, 400) + '...' }
            if (-not $cl) { $cl = '(command line not readable -- elevated process?)' }
            $s.Add(("PID {0}  parent {1}  started {2}  {3:N0} MB  {4}" -f $p.ProcessId, $p.ParentProcessId, $p.CreationDate, ($p.WorkingSetSize / 1MB), $cl))
        }
    } catch { $s.Add("error: $($_.Exception.Message)") }
    $s.Add("")
    $s.Add("== Machine ==")
    try {
        $os = Get-CimInstance Win32_OperatingSystem -Property FreePhysicalMemory, TotalVisibleMemorySize, LastBootUpTime
        $s.Add(("Free RAM {0:N1} of {1:N1} GB; last boot {2}" -f ($os.FreePhysicalMemory / 1MB), ($os.TotalVisibleMemorySize / 1MB), $os.LastBootUpTime))
    } catch {}
    $s.Add("")
    $s.Add("== Newest OpenClaw stability bundles ==")
    Get-ChildItem "$logDir\stability" -Filter *.json -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending |
        Select-Object -First 3 | ForEach-Object { $s.Add("$($_.LastWriteTime)  $($_.Name)") }
    $s.Add("")
    $s.Add("== Windows errors, last 30 minutes ==")
    try {
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application', 'System'; Level = 1, 2; StartTime = (Get-Date).AddMinutes(-30) } -MaxEvents 15 -ErrorAction Stop)
        foreach ($e in $ev) {
            $m = ("$($e.Message)" -split "`r?`n")[0]
            $s.Add(("{0}  {1}/{2} id {3}: {4}" -f $e.TimeCreated, $e.LogName, $e.ProviderName, $e.Id, $m))
        }
    } catch { $s.Add("(none)") }
    $s | Set-Content -Path (Join-Path $dir 'summary.txt') -Encoding utf8
    # OpenClaw's own log, newest file (it rolls daily) -- the tail covers the last few minutes
    # before the probe that noticed the outage.
    try {
        $ocLog = Get-ChildItem "$env:USERPROFILE\.openclaw\tmp\openclaw" -Filter 'openclaw-*.log' -ErrorAction Stop |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($ocLog) { Get-Content $ocLog.FullName -Tail 600 | Set-Content -Path (Join-Path $dir 'openclaw-log-tail.txt') -Encoding utf8 }
    } catch {}
    try { Get-Content "$logDir\gateway-restart.log" -Tail 40 -ErrorAction Stop | Set-Content -Path (Join-Path $dir 'gateway-restart-tail.txt') -Encoding utf8 } catch {}
    Get-ChildItem $snapRoot -Directory -ErrorAction SilentlyContinue | Sort-Object CreationTime -Descending |
        Select-Object -Skip $snapKeep | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    $dir
}

if ($SnapshotOnly) {
    try { New-Item -ItemType Directory -Force -Path $logDir | Out-Null; $null = New-GatewaySnapshot $Reason ([bool]$Force) } catch {}
    exit 0
}

# ---- Upgrade results: the week before an OpenClaw version change vs the days since -------------
# Version changes come from this script's VERSION lines and the upgrade tool's run log
# ("Installed: OpenClaw x"), whichever saw it first. The numbers come from files the watchdog
# already keeps: outages (RECOVERED lines), stall-history.csv, startup-history.csv and the daily
# digests. Windows stop at the previous/next version change, so two upgrades a day apart don't mix.
$impactCulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
function Get-RunsLogPaths {
    @("$env:USERPROFILE\.openclaw\scripts\upgrade-gui-runs.log", "$env:LOCALAPPDATA\OpenClawUpgradeTool\upgrade-gui-runs.log", $RunsLog) |
        Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique
}
# Every OpenClaw and Node.js version change, oldest first. An OpenClaw and a Node change within 24
# hours of each other are one event: their effects can't be told apart (2026-12-19: OpenClaw 2026.12.16
# at 11:24, Node 26.15.1 at 12:35), so the comparison names both. At is the first change, End the
# last; the time in between belongs to neither side.
function Get-UpgradeEvents {
    $ev = New-Object System.Collections.ArrayList
    $add = { param($at, $kind, $from, $to) [void]$ev.Add([pscustomobject]@{ At = [datetime]::ParseExact($at, 'yyyy-MM-dd HH:mm:ss', $impactCulture); Kind = $kind; From = $from; To = $to }) }
    foreach ($f in @(Get-ChildItem $logDir -Filter 'watchdog-*.log' -ErrorAction SilentlyContinue)) {
        foreach ($line in [IO.File]::ReadAllLines($f.FullName)) {
            if ($line -match '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] VERSION: OpenClaw (\S+) -> (\S+)') { & $add $Matches[1] 'openclaw' $Matches[2] $Matches[3] }
            elseif ($line -match '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] NODE: Node (\S+) -> (\S+)') { & $add $Matches[1] 'node' $Matches[2] $Matches[3] }
            elseif ($line -match '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] SPEED: gateway (full|background) -> (full|background)') { & $add $Matches[1] 'speed' $Matches[2] $Matches[3] }
        }
    }
    foreach ($rl in @(Get-RunsLogPaths)) {
        $nodeRun = $null
        foreach ($line in [IO.File]::ReadAllLines($rl)) {
            if ($line -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)  Installed: OpenClaw (\d[\w.-]*)') { & $add $Matches[1] 'openclaw' '' $Matches[2] }
            elseif ($line -match '^\S+ \S+  ==== Node\.js update started: (\d\S*) -> (\d\S*) ') { $nodeRun = @($Matches[1], $Matches[2]) }
            elseif ($nodeRun -and $line -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)  ==== Node\.js update finished: Node\.js update complete') { & $add $Matches[1] 'node' $nodeRun[0] $nodeRun[1]; $nodeRun = $null }
        }
    }
    $out = New-Object System.Collections.ArrayList
    $prevTo = @{ openclaw = ''; node = ''; speed = '' }
    foreach ($e in @($ev | Sort-Object At)) {
        if ($e.To -eq $prevTo[$e.Kind]) { continue }   # seen by both sources, or reinstalled
        if (-not $e.From) { $e.From = $prevTo[$e.Kind] }
        $prevTo[$e.Kind] = $e.To
        $last = $(if ($out.Count) { $out[$out.Count - 1] } else { $null })
        if (-not $last -or $last.Changes.ContainsKey($e.Kind) -or ($e.At - $last.At).TotalHours -ge 24) {
            $last = [pscustomobject]@{ At = $e.At; End = $e.At; Changes = @{}; Key = "$($e.To)@$($e.At.ToString('s'))" }
            [void]$out.Add($last)
        }
        $last.Changes[$e.Kind] = $e
        $last.End = $e.At
    }
    , $out
}
# How an event is named: "OpenClaw 2026.12.16 and Node 26.15.1", what it replaced, and the change
# as the upgrade tool lists it.
function Get-EventNames($e) {
    $to = @(); $from = @(); $chg = @()
    foreach ($k in 'openclaw', 'node', 'speed') {
        if (-not $e.Changes.ContainsKey($k)) { continue }
        $c = $e.Changes[$k]
        if ($k -eq 'speed') { $to += "$($c.To) speed"; $from += "$($c.From) speed"; $chg += "$($c.From) -> $($c.To) speed"; continue }
        $p = $(if ($k -eq 'node') { 'Node ' } else { 'OpenClaw ' })
        $to += "$p$($c.To)"; if ($c.From) { $from += "$p$($c.From)" }
        $chg += "$(if ($k -eq 'node') { 'Node ' })$(if ($c.From) { "$($c.From) -> " })$($c.To)"
    }
    [pscustomobject]@{ To = $to -join ' and '; From = $from -join ' and '; Change = $chg -join ', '; Both = ($to.Count -gt 1); Count = $to.Count }
}
# An error's text without what changes from one time to the next: colours, numbers and the end of a long one.
function Get-ErrorKey([string]$Msg) { $k = ($Msg -replace '\\u(001|#)b\[[#\d;]*m', '' -replace '\d+', '#').Trim(); if ($k.Length -gt 100) { $k = $k.Substring(0, 100) }; $k }
# Kinds of error that OpenClaw only logs since a change: in the days after it, but on no day before it. Whole
# days, as the day itself has both versions in it, and only with three days or more to compare with. Once or
# twice is no pattern. OpenClaw also logs the progress of a backup as errors.
function Get-NewErrors($d, [datetime]$Start, [datetime]$End, [datetime]$Until) {
    $old = @($d.Days | Where-Object { $_.Hours -gt 0 -and $_.Date -lt $Start.Date -and $_.Date -ge $Start.Date.AddDays(-60) }); if ($old.Count -lt 3) { return }
    $new = @($d.Days | Where-Object { $_.Hours -gt 0 -and $_.Date -gt $End.Date -and ($_.Date -lt $Until.Date -or $Until -gt (Get-Date).AddMinutes(-5)) })
    $least = [int]($old | Measure-Object Least -Maximum).Maximum; $sum = @{}; $most = @{}
    foreach ($day in $new) { foreach ($k in $day.Kinds.Keys) { $n = $day.Kinds[$k]; $sum[$k] = [int]$sum[$k] + $n; if ($n -gt [int]$most[$k]) { $most[$k] = $n } } }
    foreach ($k in @($sum.Keys | Sort-Object { -$sum[$_] }, { $_ })) {
        if ($sum[$k] -lt 3 -or $most[$k] -le $least -or $k -match '^Backup progress:|^\?$' -or @($old | Where-Object { $_.Kinds.ContainsKey($k) }).Count) { continue }
        [pscustomobject]@{ Msg = $k; Count = $sum[$k] }
    }
}
function Get-ImpactData {
    $d = @{ Outages = New-Object System.Collections.ArrayList; Stalls = New-Object System.Collections.ArrayList
            Starts = New-Object System.Collections.ArrayList; Days = New-Object System.Collections.ArrayList; Load = @{} }
    # Outages the user took out of the count in the upgrade tool's Uptime window.
    $skip = @(try { (Get-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-uptime.json" -Raw -ErrorAction Stop | ConvertFrom-Json).ignored | Where-Object { $_ } | ForEach-Object { [datetime]$_ } } catch {})
    # How busy the PC was (since v1.20.0), by minute.
    $lh = "$logDir\pc-load.csv"
    if (Test-Path -LiteralPath $lh -PathType Leaf) {
        foreach ($line in @([IO.File]::ReadAllLines($lh) | Select-Object -Skip 1)) { $p = $line -split ','; try { $d.Load[[datetime]::ParseExact($p[0], 'yyyy-MM-ddTHH:mm', $impactCulture)] = [double]$p[1] } catch {} }
    }
    # On average while a gateway started. $null if not known.
    $busyAt = { param([datetime]$From, [datetime]$To) $n = 0; $s = 0.0; for ($t = $From.Date.AddMinutes([math]::Floor($From.TimeOfDay.TotalMinutes) - 1); $t -le $To.AddMinutes(1); $t = $t.AddMinutes(1)) { if ($d.Load.ContainsKey($t)) { $s += $d.Load[$t]; $n++ } }; $(if ($n) { $s / $n }) }
    foreach ($f in @(Get-ChildItem $logDir -Filter 'watchdog-*.log' -ErrorAction SilentlyContinue)) {
        foreach ($line in [IO.File]::ReadAllLines($f.FullName)) {
            if ($line -match '^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] RECOVERED: .*down since (.+?)\)\.?$') {
                try {
                    $end = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $impactCulture)
                    $start = [datetime]::Parse($Matches[2], $impactCulture)
                    if (@($skip | Where-Object { [math]::Abs(($_ - $start).TotalSeconds) -le 90 }).Count) { continue }
                    [void]$d.Outages.Add([pscustomobject]@{ Start = $start; End = $end })
                } catch {}
            }
        }
    }
    $sh = "$logDir\stall-history.csv"
    if (Test-Path -LiteralPath $sh -PathType Leaf) {
        foreach ($line in @([IO.File]::ReadAllLines($sh) | Select-Object -Skip 1)) {
            $p = $line -split ','
            try { $t0 = [datetime]::ParseExact($p[0], 'yyyy-MM-ddTHH:mm', $impactCulture); $busy = $null   # written by the same run, up to a few minutes after pc-load.csv
                if ($d.Load.Count) { foreach ($m in 0, -1, -2, -3) { $k = $t0.AddMinutes($m); if ($d.Load.ContainsKey($k)) { $busy = $d.Load[$k]; break } } }
                [void]$d.Stalls.Add([pscustomobject]@{ T = $t0; Sec = [double]$p[1]; Busy = $busy }) } catch {}
        }
    }
    $su = "$logDir\startup-history.csv"
    if (Test-Path -LiteralPath $su -PathType Leaf) {
        foreach ($line in @([IO.File]::ReadAllLines($su) | Select-Object -Skip 1)) {
            $p = $line -split ','
            try { $t0 = [datetime]::ParseExact($p[0], 'yyyy-MM-ddTHH:mm:ss', $impactCulture); [void]$d.Starts.Add([pscustomobject]@{ T = $t0; Sec = [double]$p[1]; Busy = $(if ($d.Load.Count) { & $busyAt $t0.AddSeconds(-[double]$p[1]) $t0.AddMinutes(4) }) }) } catch {}
        }
    }
    if (Test-Path -LiteralPath "$logDir\daily" -PathType Container) {
        foreach ($f in @(Get-ChildItem "$logDir\daily" -Filter 'openclaw-*.json' -ErrorAction SilentlyContinue)) {
            try {
                $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
                $hrs = if ($j.firstAt -and $j.lastAt) { ([datetime]$j.lastAt - [datetime]$j.firstAt).TotalHours } else { 0 }
                $kinds = @{}; $least = 0; $top = @($j.errors.top | Where-Object { $_ -and $_.msg })
                foreach ($e in $top) { $k = Get-ErrorKey $e.msg; $kinds[$k] = [int]$kinds[$k] + [int]$e.count }
                # Only the most frequent kinds are listed (8 until v1.21.0): one that isn't can still have come up as often as the last of them.
                if ($top.Count -and $(if ($null -ne $j.errors.kinds) { [int]$j.errors.kinds -gt $top.Count } else { $top.Count -ge 8 })) { $least = [int]($top | ForEach-Object { [int]$_.count } | Measure-Object -Minimum).Minimum }
                [void]$d.Days.Add([pscustomobject]@{ Date = [datetime]::ParseExact($j.date, 'yyyy-MM-dd', $impactCulture); Errors = [double]$j.errors.count; Hours = $hrs; Kinds = $kinds; Least = $least })
            } catch {}
        }
    }
    $d
}
function Get-ImpactWindow($d, [datetime]$A, [datetime]$B) {
    $hours = ($B - $A).TotalHours
    $n = 0; $down = 0.0
    foreach ($o in $d.Outages) {
        $s = if ($o.Start -gt $A) { $o.Start } else { $A }
        $e = if ($o.End -lt $B) { $o.End } else { $B }
        if ($e -gt $s) { $n++; $down += ($e - $s).TotalMinutes }
    }
    # "Calm": while other programs used less than 40% of the processor.
    $ss = 0.0; $sn = 0; $cs = 0.0; $cn = 0
    foreach ($s in $d.Stalls) { if ($s.T -gt $A -and $s.T -le $B) { $ss += $s.Sec; $sn++; if ($null -ne $s.Busy -and $s.Busy -lt 40) { $cs += $s.Sec; $cn++ } } }
    $in = @($d.Starts | Where-Object { $_.T -ge $A -and $_.T -lt $B })
    $median = { param($v) $v = @($v | Sort-Object); $(if ($v.Count) { $(if ($v.Count % 2) { $v[[math]::Floor($v.Count / 2)] } else { ($v[$v.Count / 2 - 1] + $v[$v.Count / 2]) / 2 }) }) }
    $st = @($in | ForEach-Object { $_.Sec }); $med = & $median $st
    $calm = @($in | Where-Object { $null -ne $_.Busy -and $_.Busy -lt 40 } | ForEach-Object { $_.Sec })
    $ln = 0; $ls = 0.0; $lb = 0
    foreach ($t in $d.Load.Keys) { if ($t -gt $A -and $t -le $B) { $ln++; $ls += $d.Load[$t]; if ($d.Load[$t] -ge 40) { $lb++ } } }
    # Errors: whole days only (the day of the change has both versions in it).
    $eSum = 0.0; $eHrs = 0.0; $eDays = 0
    foreach ($day in $d.Days) { if ($day.Date -gt $A.Date -and $day.Date -lt $B.Date -and $day.Hours -gt 0) { $eSum += $day.Errors; $eHrs += $day.Hours; $eDays++ } }
    [pscustomobject]@{
        From = $A.ToString('yyyy-MM-ddTHH:mm:ss'); To = $B.ToString('yyyy-MM-ddTHH:mm:ss'); Days = [math]::Round($hours / 24, 1)
        Outages = $n; DownMin = [math]::Round($down)
        OutagesPerDay = if ($hours -ge 12) { [math]::Round($n / ($hours / 24), 2) } else { $null }
        UptimePct = if ($hours -ge 12) { [math]::Round([math]::Max(0.0, 100 * (1 - $down / ($hours * 60))), 2) } else { $null }
        FrozenPerHour = if ($sn -ge 24) { [math]::Round($ss / ($sn * 5 / 60)) } else { $null }   # 2+ hours of samples
        FrozenCalm = if ($cn -ge 24) { [math]::Round($cs / ($cn * 5 / 60)) } else { $null }
        StallHours = [math]::Round($sn * 5 / 60, 1)
        Startups = $st.Count; StartupMedianSec = $med; StartupCalm = (& $median $calm)
        BusyPct = if ($ln -ge 24 -and $ln -ge $sn / 2) { [math]::Round($ls / $ln) } else { $null }; BusyRuns = $lb
        ErrorsPerDay = if ($eHrs -ge 12) { [math]::Round($eSum / $eHrs * 24) } else { $null }
        ErrorDays = $eDays
    }
}
function Format-ImpactSec($s) { if ($null -eq $s) { 'n/a' } else { "{0}m {1:00}s" -f [math]::Floor($s / 60), ([math]::Round($s) % 60) } }
# One line per measure: before -> after, and whether that's better. A change under 15% (or under
# the measure's own noise floor) counts as about the same.
# On 2026-12-24 this called OpenClaw 2026.12.17 "worse", after days of compiling and testing on this PC. So
# freezes and start-ups are compared for the times the PC wasn't busy, if both sides have enough of those;
# otherwise a change that a busier (or less busy) PC could explain doesn't count for or against the version.
function Compare-ImpactWindows($b, $a) {
    $rows = New-Object System.Collections.ArrayList
    $defs = @(
        @{ Name = 'Start-up time'; Key = 'StartupMedianSec'; Calm = 'StartupCalm'; Min = 30; Fmt = { param($v) Format-ImpactSec $v }; Lower = $true; Good = 'faster'; Bad = 'slower' }
        @{ Name = 'Frozen time'; Key = 'FrozenPerHour'; Calm = 'FrozenCalm'; Min = 10; Fmt = { param($v) "$v s/h" }; Lower = $true; Good = 'less'; Bad = 'more' }
        @{ Name = 'Outages'; Key = 'OutagesPerDay'; Min = 0.3; Fmt = { param($v) "{0:N1}/day" -f $v }; Lower = $true; Good = 'fewer'; Bad = 'more' }
        @{ Name = 'Uptime'; Key = 'UptimePct'; Min = 0.5; Fmt = { param($v) "{0:N1}%" -f $v }; Lower = $false; Good = 'higher'; Bad = 'lower' }
        @{ Name = 'Errors'; Key = 'ErrorsPerDay'; Min = 20; Fmt = { param($v) "{0:N0}/day" -f $v }; Lower = $true; Good = 'fewer'; Bad = 'more'; Own = $true }
    )
    $known = $null -ne $b.BusyPct -and $null -ne $a.BusyPct
    $busier = $(if (-not $known -or [math]::Abs($a.BusyPct - $b.BusyPct) -lt 10) { 0 } elseif ($a.BusyPct -gt $b.BusyPct) { 1 } else { -1 })
    $moot = 0; $unsure = $false
    foreach ($m in $defs) {
        $key = $m.Key; $name = $m.Name; $calm = $false
        if ($m.Calm -and $null -ne $b.($m.Calm) -and $null -ne $a.($m.Calm) -and ($b.BusyRuns + $a.BusyRuns)) { $key = $m.Calm; $calm = $true; $name += ' (PC not busy)' }
        $bv = $b.$key; $av = $a.$key
        if ($null -eq $bv -or $null -eq $av) {
            [void]$rows.Add([pscustomobject]@{ Name = $name; Before = $(if ($null -eq $bv) { 'n/a' } else { & $m.Fmt $bv })
                                               After = $(if ($null -eq $av) { 'n/a' } else { & $m.Fmt $av }); Change = 'not enough data'; Score = 0 })
            continue
        }
        $diff = [double]$av - [double]$bv
        $base = [math]::Max([math]::Abs([double]$bv), 0.0001)
        $score = 0
        if ([math]::Abs($diff) -ge $m.Min -and ([math]::Abs($diff) / $base -ge 0.15 -or $m.Key -eq 'UptimePct')) {
            $score = if (($diff -lt 0) -eq $m.Lower) { 1 } else { -1 }
        }
        $change = if ($score -gt 0) { $m.Good } elseif ($score -lt 0) { $m.Bad } else { 'about the same' }
        if ($score -and -not $m.Own -and -not $calm) {
            if ($score -eq -$busier) { $change += ", but the PC was $(if ($busier -gt 0) { 'busier' } else { 'less busy' })"; $score = 0; $moot++ }
            elseif (-not $known) { $unsure = $true }
        }
        [void]$rows.Add([pscustomobject]@{ Name = $name; Before = (& $m.Fmt $bv); After = (& $m.Fmt $av); Change = $change; Score = $score })
    }
    $rated = @($rows | Where-Object { $_.Change -ne 'not enough data' })
    $good = @($rated | Where-Object { $_.Score -gt 0 }).Count; $bad = @($rated | Where-Object { $_.Score -lt 0 }).Count
    $verdict = if (-not $rated.Count) { 'not enough data yet' } elseif ($good -and -not $bad) { 'better' } elseif ($bad -and -not $good) { 'worse' } elseif ($good -and $bad) { 'mixed' }
               elseif ($moot) { "can't tell, the PC was $(if ($busier -gt 0) { 'busier' } else { 'less busy' })" } else { 'about the same' }
    if ($null -ne $b.BusyPct -or $null -ne $a.BusyPct) {
        $f = { param($v) $(if ($null -eq $v) { 'not known' } else { "$v%" }) }
        [void]$rows.Add([pscustomobject]@{ Name = 'Other programs'; Before = (& $f $b.BusyPct); After = (& $f $a.BusyPct); Change = 'of the processor, on average'; Score = 0 })
    }
    [pscustomobject]@{ Verdict = $verdict; Rows = @($rows); Unsure = $unsure; Moot = $moot }
}
# -Only: just the event with that index (the default is all of them).
function Get-UpgradeImpact([int]$Only = -1) {
    $ev = Get-UpgradeEvents
    if (-not $ev.Count) { return @() }
    $d = Get-ImpactData
    $now = Get-Date
    for ($i = 0; $i -lt $ev.Count; $i++) {
        if ($Only -ge 0 -and $i -ne $Only) { continue }
        $e = $ev[$i]; $nm = Get-EventNames $e
        $bA = $e.At.AddDays(-7)
        if ($i -gt 0 -and $ev[$i - 1].End -gt $bA) { $bA = $ev[$i - 1].End }
        $aB = $e.End.AddDays(7); $cut = $false
        if ($i -lt $ev.Count - 1 -and $ev[$i + 1].At -lt $aB) { $aB = $ev[$i + 1].At; $cut = $true }
        if ($now -lt $aB) { $aB = $now; $cut = $false }
        $before = Get-ImpactWindow $d $bA $e.At
        $after = Get-ImpactWindow $d $e.End $aB
        $cmp = Compare-ImpactWindows $before $after
        $changed = @($cmp.Rows | Where-Object { $_.Score -ne 0 } | ForEach-Object { "$($_.Name.ToLower()) $($_.Before) -> $($_.After) ($($_.Change))" })
        $fresh = @(Get-NewErrors $d $e.At $e.End $aB | Select-Object -First 10)
        $detail = ''
        if ($changed) { $detail = (($changed -join '; ').Substring(0, 1).ToUpper()) + (($changed -join '; ').Substring(1)) + '.' }
        elseif ($cmp.Moot) { $detail = "$((@($cmp.Rows | Where-Object { $_.Change -match ', but the PC was' } | ForEach-Object { "$($_.Name) $($_.Before) -> $($_.After)" })) -join '; '). Other programs used $($before.BusyPct)% of the processor before and $($after.BusyPct)% since, which can explain that." }
        elseif ($cmp.Verdict -ne 'not enough data yet') { $detail = 'No real change in start-up time, freezes, outages or errors.' }
        if ($cmp.Unsure) { $detail += " How busy the PC was wasn't recorded for all of that time, so that could be the reason too." }
        if ($fresh) { $detail = "$detail $(if ($fresh.Count -eq 1) { 'One kind of error is' } else { "$($fresh.Count) kinds of error are" }) new since then (see Upgrade Results).".Trim() }
        if ($nm.Both) { $detail = "$detail $(if ($nm.Count -gt 2) { 'All of them changed within a day, so any of them' } else { 'Both changed within a day, so either' }) could be the reason.".Trim() }
        $summary = "$($nm.To.Substring(0, 1).ToUpper() + $nm.To.Substring(1))$(if ($nm.From) { " vs $($nm.From)" }) after {0:N1} days$(if ($cut) { ' (until the next change)' }): {1}. {2}" -f $after.Days, $cmp.Verdict, $detail
        $oc = $e.Changes['openclaw']; $nd = $e.Changes['node']; $sp = $e.Changes['speed']
        [pscustomobject]@{
            Version = $(if ($oc) { $oc.To } elseif ($nd) { "Node $($nd.To)" } else { "$($sp.To) speed" }); From = $(if ($oc) { $oc.From } elseif ($nd) { $(if ($nd.From) { "Node $($nd.From)" } else { '' }) } else { "$($sp.From) speed" })
            At = $e.At.ToString('yyyy-MM-ddTHH:mm:ss'); Name = $nm.To.Substring(0, 1).ToUpper() + $nm.To.Substring(1); Change = $nm.Change; Both = $nm.Both; Cut = $cut
            Verdict = $cmp.Verdict; Summary = $summary.Trim(); Detail = $detail; Rows = $cmp.Rows; NewErrors = $fresh; Before = $before; After = $after
        }
    }
}
# Which result is due for a notification: the latest change once it's $Days days old (and not more
# than 2 days past that, so a first run doesn't announce old upgrades). Or, if it was replaced by
# another change before then but after at least a day, the one before it, as soon as that happens.
# $DoneKey is the last one announced. Returns its index, or -1.
function Get-DueImpact($Events, [int]$Days, [string]$DoneKey, [datetime]$Now) {
    $k = $Events.Count - 1
    if ($k -lt 0) { return -1 }
    $age = ($Now - $Events[$k].End).TotalDays
    if ($age -ge $Days) { return $(if ($age -lt $Days + 2 -and $DoneKey -ne $Events[$k].Key) { $k } else { -1 }) }
    if ($k -ge 1 -and $DoneKey -ne $Events[$k - 1].Key -and ($Now - $Events[$k].At).TotalDays -lt 2) {
        $ran = ($Events[$k].At - $Events[$k - 1].End).TotalDays
        if ($ran -ge 1 -and $ran -lt $Days + 2) { return $k - 1 }
    }
    -1
}

# --- Watched OpenClaw issues --------------------------------------------------------------------
# The upgrade tool keeps a list of OpenClaw GitHub issues in upgrade-tool-issues.json (by default
# #211588, the plugin-loading stalls, and #170956, Windows restarts and updates). Every 6 hours while
# the gateway is up, or on demand (-IssuesOnly), each one is checked: closed (and why) or reopened,
# and the first release whose notes mention it -- or, once it's closed as fixed, the first release
# that lists the pull request or commit that closed it. An issue's first check only records where
# it stands, so adding an old issue doesn't announce its history.
$issuesFile = "$env:USERPROFILE\.openclaw\upgrade-tool-issues.json"
$ghRepo = 'openclaw/openclaw'
function Get-GitHubJson([string]$url) {
    Invoke-RestMethod -Uri $url -Headers @{ 'User-Agent' = 'OpenClawUpgradeTool'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 15
}
# OpenClaw's stable releases (since about 2026.12.6) carry only links in their GitHub release body;
# the notes are in CHANGELOG/<version>.md. Same as in upgrade-gui.ps1 ($releaseNotesSrc) -- keep the
# two in step.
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
function Set-IssueField($i, [string]$name, $value) { $i | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
function Get-IssueField($i, [string]$name) { if ($i.PSObject.Properties[$name]) { $i.$name } else { $null } }
# pwsh 7 turns ISO dates in JSON into DateTime, Windows PowerShell leaves them as text.
function ConvertTo-IsoText($v) { if ($null -eq $v -or "$v" -eq '') { '' } elseif ($v -is [datetime]) { $v.ToUniversalTime().ToString('o') } else { "$v" } }
# The first of $refs ('#123' or a 7-character commit) found in release notes, with the item it's in.
function Find-IssueRef([string]$text, [string[]]$refs) {
    foreach ($ref in $refs) {
        $pat = if ($ref -match '^#(\d+)$') { "(?<![\w#])#$($Matches[1])(?!\d)|/(?:issues|pull)/$($Matches[1])(?!\d)" } else { "(?<![0-9a-f])$ref" }
        $m = [regex]::Match($text, $pat)
        if (-not $m.Success) { continue }
        $quote = ''
        $lines = $text.Substring(0, $m.Index) -split "`r?`n"
        for ($k = $lines.Count - 1; $k -ge [math]::Max(0, $lines.Count - 40); $k--) {
            if ($lines[$k] -match '^ ?[-*]\s+(.+)$') { $quote = $Matches[1]; break }
        }
        $quote = (($quote -replace '\[([^\]]+)\]\([^)]+\)', '$1') -replace '\s*\(#\d+[^)]*\).*$', '' -replace '[\s(\[]+$', '').Trim()
        if ($quote.Length -gt 200) { $quote = $quote.Substring(0, 197) + '...' }
        return [pscustomobject]@{ Ref = $ref; Quote = $quote }
    }
    $null
}
function Get-PlainVer3([string]$v) { if ($v -match '(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" } }
# Watched from the start unless the list is changed. Same list as $defaultWatchedIssues in
# upgrade-gui.ps1 -- keep the two in step.
function Initialize-IssueFile {
    if (Test-Path $issuesFile) { return }
    [pscustomobject]@{ issues = @(
        [pscustomobject]@{ number = 211588; note = 'Plugin loading on the gateway main thread: slow start-ups and stalls' },
        [pscustomobject]@{ number = 170956; note = 'Windows: slow start-up and unreliable restarts and updates' }
    ) } | ConvertTo-Json -Depth 6 | Set-Content -Path $issuesFile -Encoding UTF8
}
function Get-IssueTimeline([int]$n) {
    $page = 1
    do {
        $raw = Get-GitHubJson "https://api.github.com/repos/$ghRepo/issues/$n/timeline?per_page=100&page=$page"
        $evs = @($raw | ForEach-Object { $_ })
        $evs
        $page++
    } while ($evs.Count -eq 100 -and $page -le 5)
}
# The merged pull requests that mention an issue, oldest first.
function Get-MergedRefs($Timeline, [int]$Self) {
    $seen = @{}
    foreach ($ev in $Timeline) {
        if ($ev.event -ne 'cross-referenced' -or -not $ev.source.issue.pull_request -or -not $ev.source.issue.pull_request.merged_at) { continue }
        if ("$($ev.source.issue.repository.full_name)" -ne $ghRepo) { continue }
        $k = [int]$ev.source.issue.number
        if ($k -ne $Self -and -not $seen.ContainsKey($k)) { $seen[$k] = [pscustomobject]@{ Number = $k; Title = "$($ev.source.issue.title)"; Merged = [datetime]$ev.source.issue.pull_request.merged_at } }
    }
    @($seen.Values | Sort-Object Merged)
}
# What closed an issue as fixed: pull requests merged within minutes of it closing, else the commit
# GitHub names, else the last pull request merged before it closed, else commits that mention it.
# Not every linked pull request: #211588 had a partial fix (#226414) released while it was still
# open, and matching that would have named the wrong release for the real fix.
function Get-ClosingRefs($Timeline, [int]$Self, $ClosedAt) {
    $prs = @(Get-MergedRefs $Timeline $Self)
    $closed = [datetime]$ClosedAt
    $near = @($prs | Where-Object { [math]::Abs(($_.Merged - $closed).TotalMinutes) -le 10 })
    if ($near.Count) { return @($near | ForEach-Object { "#$($_.Number)" }) }
    $sha = @{ closed = @(); referenced = @() }
    foreach ($ev in $Timeline) { if ($ev.event -in 'closed', 'referenced' -and $ev.commit_id -and "$($ev.commit_url)" -match "/repos/$ghRepo/") { $sha["$($ev.event)"] += "$($ev.commit_id)".Substring(0, 7) } }
    if ($sha.closed.Count) { return @($sha.closed | Select-Object -Last 1) }
    $before = @($prs | Where-Object { $_.Merged -le $closed })
    if ($before.Count) { return @("#$($before[-1].Number)") }
    @($sha.referenced | Select-Object -Unique)
}
# "|#226414@2026.12.16": the related fixes that have shipped, or '' (part of an issue's signature).
function Get-RelatedSig($i) {
    $s = @(@(Get-IssueField $i 'related') | Where-Object { $_ -and "$($_.fixedIn)" } | Sort-Object { [int]$_.number } | ForEach-Object { "#$($_.number)@$($_.fixedIn)" })
    if ($s.Count) { '|' + ($s -join ',') } else { '' }
}
# Checks every watched issue, saves what it found, and returns one event per issue that changed.
function Update-WatchedIssues {
    $w = $null
    if (Test-Path $issuesFile) { $w = Get-Content $issuesFile -Raw -ErrorAction Stop | ConvertFrom-Json }
    if (-not $w -or -not @($w.issues).Count) { return }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $installed = ''
    try { $installed = "$((Get-Content "$env:APPDATA\npm\node_modules\openclaw\package.json" -Raw | ConvertFrom-Json).version)" } catch {}
    $haveIt = {
        param($ver)
        if (-not $installed) { '' }
        elseif ((Get-PlainVer3 $installed) -ge (Get-PlainVer3 $ver)) { " You have it ($installed)." }
        else { " You have $installed, so upgrade to get it." }
    }
    # One list of recent releases for every issue, oldest first. If GitHub won't give it (rate limit),
    # the rest is still saved, so the next try is in 6 hours rather than in 5 minutes.
    $rels = @(); $relsOk = $false; $relText = @{}
    try {
        $raw = Get-GitHubJson "https://api.github.com/repos/$ghRepo/releases?per_page=20"
        $rels = @($raw | ForEach-Object { $_ } | Where-Object { -not $_.draft -and $_.published_at } | Sort-Object { [datetime]$_.published_at })
        $relsOk = $rels.Count -gt 0
    } catch {}
    foreach ($i in @($w.issues)) {
        $n = 0; [void][int]::TryParse("$($i.number)", [ref]$n)
        if ($n -le 0) { continue }
        try { $g = Get-GitHubJson "https://api.github.com/repos/$ghRepo/issues/$n" }
        catch { Set-IssueField $i 'error' "$($_.Exception.Message)"; continue }
        $first = -not (Get-IssueField $i 'checked')
        $state = "$($g.state)"; $reason = "$($g.state_reason)"
        if ($g.pull_request -and $g.pull_request.merged_at) { $state = 'closed'; $reason = 'merged' }
        $prev = "$(Get-IssueField $i 'state')"; $prevReason = "$(Get-IssueField $i 'reason')"
        Set-IssueField $i 'title' "$($g.title)"; Set-IssueField $i 'url' "$($g.html_url)"
        Set-IssueField $i 'state' $state; Set-IssueField $i 'reason' $reason; Set-IssueField $i 'comments' ([int]$g.comments)
        Set-IssueField $i 'updated' (ConvertTo-IsoText $g.updated_at); Set-IssueField $i 'closed' (ConvertTo-IsoText $g.closed_at)
        Set-IssueField $i 'checked' (Get-Date).ToString('o'); Set-IssueField $i 'error' ''
        if ($null -eq (Get-IssueField $i 'seenComments')) { Set-IssueField $i 'seenComments' ([int]$g.comments) }
        $msgs = New-Object System.Collections.ArrayList
        if (-not $first -and $prev -and ($prev -ne $state -or ($state -eq 'closed' -and $prevReason -ne $reason))) {
            if ($state -eq 'closed') {
                $how = switch ($reason) { 'completed' { 'closed as fixed' } 'merged' { 'merged' } 'not_planned' { 'closed as not planned' } 'duplicate' { 'closed as a duplicate' } default { 'closed' } }
                [void]$msgs.Add("It was $how.")
            } else { [void]$msgs.Add("It was reopened.") }
        }
        # What to look for in release notes: the issue's own number while it's open ("Related #n"),
        # and once it's closed as fixed, whatever closed it (its own number if nothing is linked).
        $refs = @("#$n")
        $fixed = ($state -eq 'closed' -and $reason -in 'completed', 'merged')
        $hasFixRefs = [bool]$i.PSObject.Properties['fixRefs']
        $timeline = $null
        if ($state -eq 'open' -or ($fixed -and $reason -ne 'merged' -and -not $hasFixRefs)) { try { $timeline = @(Get-IssueTimeline $n) } catch {} }
        if ($fixed) {
            if (-not $hasFixRefs -and ($reason -eq 'merged' -or $null -ne $timeline)) {
                $fr = $(if ($reason -eq 'merged') { @() } else { @(Get-ClosingRefs $timeline $n $g.closed_at) })
                Set-IssueField $i 'fixRefs' @($fr)
                Set-IssueField $i 'scanned' @()
            }
            $fr = @(@(Get-IssueField $i 'fixRefs') | Where-Object { $_ })
            if ($fr.Count) { $refs = $fr }
        } elseif ($hasFixRefs) {
            # Reopened: back to looking for its own number.
            $i.PSObject.Properties.Remove('fixRefs'); Set-IssueField $i 'scanned' @()
            foreach ($f in 'fixedIn', 'betaIn', 'fixQuote') { Set-IssueField $i $f '' }
        }
        $scanned = New-Object System.Collections.ArrayList
        foreach ($t in @(Get-IssueField $i 'scanned')) { if ($t) { [void]$scanned.Add("$t") } }
        $created = [datetime]::MinValue
        try { $created = [datetime]$g.created_at } catch {}
        $betaMsg = $null; $stableNow = $false
        foreach ($r in $rels) {
            $tag = "$($r.tag_name)"
            if ($scanned.Contains($tag)) { continue }
            [void]$scanned.Add($tag)
            if ([datetime]$r.published_at -lt $created) { continue }
            if (-not $relText.ContainsKey($tag)) { $relText[$tag] = Get-ReleaseNotesText $r }
            $hit = Find-IssueRef $relText[$tag] $refs
            if (-not $hit) { continue }
            $ver = $tag -replace '^v', ''
            $q = $(if ($hit.Quote) { " (`"$($hit.Quote)`")" } else { '' })
            if (-not $fixed) {
                if (-not (Get-IssueField $i 'mentionIn')) {
                    Set-IssueField $i 'mentionIn' $ver; Set-IssueField $i 'mentionQuote' $hit.Quote
                    if (-not $first) { [void]$msgs.Add("OpenClaw $ver's notes mention it, though it's still open$q.") }
                }
            } elseif ($r.prerelease) {
                if (-not (Get-IssueField $i 'betaIn') -and -not (Get-IssueField $i 'fixedIn')) {
                    Set-IssueField $i 'betaIn' $ver
                    if (-not $first) { $betaMsg = "The fix is in the beta $ver, not in a stable release yet$q." }
                }
            } elseif (-not (Get-IssueField $i 'fixedIn')) {
                Set-IssueField $i 'fixedIn' $ver; Set-IssueField $i 'fixQuote' $hit.Quote; $stableNow = $true
                if (-not $first) { [void]$msgs.Add("The fix is in OpenClaw $ver$q.$(& $haveIt $ver)") }
            }
        }
        Set-IssueField $i 'scanned' @($scanned | Select-Object -Last 60)
        if ($betaMsg -and -not $stableNow) { [void]$msgs.Add($betaMsg) }
        # Partial fixes: merged fix/perf pull requests that mention a still-open issue, and the first
        # release each one is in. Its notes name the pull request, not the issue, so without this an
        # issue being fixed step by step just says "no fix yet".
        if ($state -eq 'open' -and $null -ne $timeline) {
            $hadRelated = [bool]$i.PSObject.Properties['related']
            $old = @{}
            foreach ($o in @(Get-IssueField $i 'related')) { if ($o) { $old[[int]$o.number] = $o } }
            $related = New-Object System.Collections.ArrayList
            foreach ($pr in @(Get-MergedRefs $timeline $n | Where-Object { $_.Title -match '^(fix|perf)\b' } | Select-Object -Last 10)) {
                $o = $old[$pr.Number]
                if (-not $o) { $o = [pscustomobject]@{ number = $pr.Number } }
                Set-IssueField $o 'title' $pr.Title; Set-IssueField $o 'merged' $pr.Merged.ToUniversalTime().ToString('o')
                if (-not (Get-IssueField $o 'fixedIn')) {
                    $os = New-Object System.Collections.ArrayList
                    foreach ($t in @(Get-IssueField $o 'scanned')) { if ($t) { [void]$os.Add("$t") } }
                    foreach ($r in $rels) {
                        $tag = "$($r.tag_name)"
                        if ($os.Contains($tag)) { continue }
                        [void]$os.Add($tag)
                        if ([datetime]$r.published_at -lt $pr.Merged) { continue }
                        if (-not $relText.ContainsKey($tag)) { $relText[$tag] = Get-ReleaseNotesText $r }
                        $hit = Find-IssueRef $relText[$tag] @("#$($pr.Number)")
                        if (-not $hit) { continue }
                        $ver = $tag -replace '^v', ''
                        if ($r.prerelease) { if (-not (Get-IssueField $o 'betaIn')) { Set-IssueField $o 'betaIn' $ver }; continue }
                        Set-IssueField $o 'fixedIn' $ver; Set-IssueField $o 'quote' $hit.Quote
                        $q = $(if ($hit.Quote) { " (`"$($hit.Quote)`")" } else { '' })
                        if (-not $first -and $hadRelated) { [void]$msgs.Add("A related fix (#$($pr.Number)) is in OpenClaw $ver$q.$(& $haveIt $ver) The issue itself is still open.") }
                        break
                    }
                    Set-IssueField $o 'scanned' @($os | Select-Object -Last 60)
                }
                [void]$related.Add($o)
            }
            Set-IssueField $i 'related' @($related)
        }
        # Where it stood when first seen; the upgrade tool shows later changes as news (same format
        # as Get-IssueSig in upgrade-gui.ps1 -- keep them in step).
        if ($first) { Set-IssueField $i 'seenStatus' (('{0}|{1}|{2}|{3}|{4}' -f $state, $reason, (Get-IssueField $i 'fixedIn'), (Get-IssueField $i 'betaIn'), (Get-IssueField $i 'mentionIn')) + (Get-RelatedSig $i)) }
        if ($relsOk -and $fixed -and $msgs.Count -and "$($msgs[0])" -like 'It was*' -and -not (Get-IssueField $i 'fixedIn') -and -not (Get-IssueField $i 'betaIn')) {
            [void]$msgs.Add("It isn't in a release yet; you'll be told when it is.")
        }
        if ($msgs.Count) {
            $t = "$($g.title)"; if ($t.Length -gt 100) { $t = $t.Substring(0, 97) + '...' }
            [pscustomobject]@{ Number = $n; Title = "OpenClaw issue #$n"; Text = "$($msgs -join ' ') ($t)"; Url = "$($g.html_url)" }
        }
    }
    $w | Add-Member -NotePropertyName lastCheck -NotePropertyValue (Get-Date).ToString('o') -Force
    ($w | ConvertTo-Json -Depth 6) | Set-Content -Path $issuesFile -Encoding UTF8
}

if ($ImpactOnly) {
    try { ConvertTo-Json -InputObject @(Get-UpgradeImpact) -Depth 5 -Compress } catch { Write-Output ("ERROR: " + $_.Exception.Message) }
    exit 0
}

# Prevent two watchdog runs (e.g. the 5-min repeater and a near-simultaneous manual/logon
# trigger) from racing on watchdog-state.json -- each run finishes in seconds, so
# MultipleInstances=IgnoreNew alone doesn't stop two non-overlapping-but-close runs from both
# reading stale state and both firing a restart. Confirmed live: multiple restart attempts
# within under two minutes despite the cooldown below, because two instances each read
# lastRestartAttempt as null before either had written it back.
# An elevated upgrade tool can hold the mutex too; if this run can't even open it, another run has it.
try { $mutex = New-Object System.Threading.Mutex($false, 'Global\OpenClawGatewayWatchdog') } catch { if ($IssuesOnly -or $SetSpeed) { 'ERROR: the watchdog is busy -- try again in a minute' }; exit 0 }
$got = $false
try { $got = $mutex.WaitOne($(if ($IssuesOnly -or $SetSpeed) { 60000 } else { 0 })) } catch [System.Threading.AbandonedMutexException] { $got = $true }
# A run takes seconds, so one that has held the lock for 10+ minutes is hung, and would keep every
# later run from doing anything. Task Scheduler's time limit doesn't free it: that ends only the
# process the task started, not the PowerShell inside it. Only a scheduled run of this very script
# is ended (no switches after the file name), never one the upgrade tool started.
$endedStuck = @()
if (-not $got -and -not $IssuesOnly -and -not $SetSpeed) {
    $mine = '(?i)-File\s+"?' + [regex]::Escape($PSCommandPath) + '"?\s*$'
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue)) {
        if ($p.ProcessId -eq $PID -or "$($p.CommandLine)" -notmatch $mine -or ((Get-Date) - $p.CreationDate).TotalMinutes -lt 10) { continue }
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; $endedStuck += "PID $($p.ProcessId), started $($p.CreationDate.ToString('MMM d HH:mm'))" } catch {}
    }
    if ($endedStuck.Count) { try { $got = $mutex.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $got = $true } }
}
if (-not $got) {
    if ($IssuesOnly -or $SetSpeed) { 'ERROR: the watchdog is busy -- try again in a minute' }
    exit 0
}
try {

$gatewayUrl   = "http://127.0.0.1:$Port/"
$stateFile    = "$PSScriptRoot\watchdog-state.json"
$logFile      = "$logDir\watchdog-$(Get-Date -Format 'yyyy-MM').log"
$alertAfterMin   = 5
$restartAfterMin = 8
$restartCooldownMin = 15

function Write-Log($msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $logFile -Value $line
}

function Send-Toast($title, $text) {
    try {
        if (Get-Module -ListAvailable -Name BurntToast) {
            Import-Module BurntToast -ErrorAction Stop
            New-BurntToastNotification -Text $title, $text
            return
        }
        # Windows' own toast API. Its WinRT types only load in Windows PowerShell 5.1, and this
        # script may be running under pwsh 7, so always hand it to powershell.exe. Shown under
        # Windows PowerShell's name, the one app ID that's registered on every machine.
        $esc = { param($t) [System.Security.SecurityElement]::Escape("$t") }
        $xml = "<toast><visual><binding template='ToastGeneric'><text>$(& $esc $title)</text><text>$(& $esc $text)</text></binding></visual></toast>"
        $code = @"
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
`$x = New-Object Windows.Data.Xml.Dom.XmlDocument
`$x.LoadXml('$($xml -replace "'", "''")')
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe').Show([Windows.UI.Notifications.ToastNotification]::new(`$x))
"@
        $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
        $p = Start-Process powershell.exe -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand', $enc -WindowStyle Hidden -PassThru
        if (-not $p.WaitForExit(20000)) { try { $p.Kill() } catch {} }
        Write-Log "toast: $title - $text"
    } catch {
        Write-Log "toast failed: $_"
    }
}

# Phone alerts: a Discord webhook set up in the upgrade tool's Settings. The URL is stored
# DPAPI-encrypted for this Windows user (ConvertFrom-SecureString), so only this account can read
# it. Never logged. Same format as the copy in upgrade-gui.ps1 ($alertSrc) -- keep them in step.
$alertConfigFile = "$env:USERPROFILE\.openclaw\upgrade-tool-alerts.json"
function Send-Alert([string]$event, [string]$title, [string]$text) {
    try {
        if (-not (Test-Path $alertConfigFile)) { return }
        $cfg = Get-Content $alertConfigFile -Raw | ConvertFrom-Json
        if (-not $cfg.webhook) { return }
        if ($cfg.events -and $cfg.events.PSObject.Properties[$event] -and -not $cfg.events.$event) { return }
        $url = (New-Object System.Net.NetworkCredential('', (ConvertTo-SecureString "$($cfg.webhook)"))).Password
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $body = @{ username = 'Gateway watchdog (unofficial)'; content = "**$title** ($env:COMPUTERNAME)`n$text" } | ConvertTo-Json -Compress
        $null = Invoke-RestMethod -Uri $url -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 10
        Write-Log "alert sent ($event): $title"
    } catch { Write-Log "alert failed ($event): $($_.Exception.Message)" }
}

if ($endedStuck.Count) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null; Write-Log "WATCHDOG: ended a watchdog run that was stuck ($($endedStuck -join '; '))." }

if ($IssuesOnly) {
    try {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
        $evs = @(Update-WatchedIssues)
        foreach ($ev in $evs) { Write-Log "ISSUE: #$($ev.Number) $($ev.Text)" }
        ConvertTo-Json -InputObject ([pscustomobject]@{ ok = $true; events = $evs }) -Depth 4 -Compress
    } catch { "ERROR: $($_.Exception.Message)" }
    exit 0
}

# Adds up what the stall profiler caught, from one "main-thread stall profile" line. Entries are
# [frame, samples, ms, caller]; native time is credited to its caller (that's how writeConsoleLine
# showed up on 2026-12-17).
function Add-HotFrames([hashtable]$Hot, [string]$Line) {
    $i = $Line.IndexOf('self=[['); $j = $Line.IndexOf(' deepest=')
    if ($i -lt 0) { return }
    $seg = if ($j -gt $i) { $Line.Substring($i, $j - $i) } else { $Line.Substring($i) }
    foreach ($m in [regex]::Matches($seg, '\[\\"([^"\\]+)\\",\d+,([\d.]+)(?:,\\"([^"\\]*)\\")?')) {
        $fr = $m.Groups[1].Value
        if ($fr -like '`[native`]*' -and $m.Groups[3].Value -and $m.Groups[3].Value -ne $fr) { $fr = '[native] in ' + $m.Groups[3].Value }
        # Drop bundle hashes ("executable-path-Dk-IGodt.mjs"); a hash has a capital or a digit.
        $fr = $fr -creplace '-(?=[A-Za-z0-9_-]{0,7}[A-Z0-9])[A-Za-z0-9_-]{8}\.mjs', '.mjs'
        $Hot[$fr] = [double]$Hot[$fr] + [double]$m.Groups[2].Value / 1000
    }
}

# Main-thread stalls in OpenClaw's own log over the last $Minutes minutes. Short stalls (1-3 s)
# are routine -- over a thousand a day on this machine -- but before the 2026-12-16 11:14 outage
# the gateway was frozen 413 s out of 10 minutes.
function Get-StallStats([int]$Minutes) {
    $r = [pscustomobject]@{ TotalSec = 0.0; LongestSec = 0.0; Count = 0; Last5Sec = 0.0; Hot = @{} }   # Hot: the last 5 minutes
    $f = Get-ChildItem "$env:USERPROFILE\.openclaw\tmp\openclaw" -Filter 'openclaw-*.log' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $f) { return $r }
    $nowUtc = (Get-Date).ToUniversalTime()
    $cutoff = $nowUtc.AddMinutes(-$Minutes)
    $cutoff5 = $nowUtc.AddMinutes(-5)
    foreach ($line in @(Get-Content $f.FullName -Tail 4000 -ErrorAction SilentlyContinue)) {
        if ($line.Contains('main-thread stall profile:')) {
            if ($line -match '"date":"([^"]+)"') { try { if ([datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal') -ge $cutoff5) { Add-HotFrames $r.Hot $line } } catch {} }
            continue
        }
        if ($line -notmatch 'main-thread stall: elapsedMs=(\d+)') { continue }
        $ms = [double]$Matches[1]
        if ($line -notmatch '"date":"([^"]+)"') { continue }
        try { $t = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal') } catch { continue }
        if ($t -ge $cutoff5) { $r.Last5Sec += $ms / 1000 }
        if ($t -lt $cutoff) { continue }
        $r.TotalSec += $ms / 1000; $r.Count++
        if ($ms / 1000 -gt $r.LongestSec) { $r.LongestSec = $ms / 1000 }
    }
    $r
}

# Stall history for the tool's heatmap: one "yyyy-MM-ddTHH:mm,<seconds frozen in the last 5 min>"
# line per run while the gateway is up (local time). OpenClaw keeps only the current day's log, so
# this is the only record of older days. The first time, it's backfilled from the current log.
$stallHistoryFile = "$logDir\stall-history.csv"
function Add-StallHistory([double]$Sec) {
    try {
        if (-not (Test-Path $stallHistoryFile)) {
            $buckets = @{}
            $f = Get-ChildItem "$env:USERPROFILE\.openclaw\tmp\openclaw" -Filter 'openclaw-*.log' -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($f) {
                foreach ($line in [System.IO.File]::ReadLines($f.FullName)) {
                    if ($line -notmatch 'main-thread stall: elapsedMs=(\d+)') { continue }
                    $ms = [double]$Matches[1]
                    if ($line -notmatch '"date":"([^"]+)"') { continue }
                    try { $t = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal').ToLocalTime() } catch { continue }
                    $k = $t.Date.AddMinutes([math]::Floor($t.TimeOfDay.TotalMinutes / 5) * 5 + 5).ToString('yyyy-MM-ddTHH:mm')
                    $buckets[$k] = [double]$buckets[$k] + $ms / 1000
                }
            }
            $cur = (Get-Date).ToString('yyyy-MM-ddTHH:mm')
            $lines = @($buckets.Keys | Where-Object { $_ -lt $cur } | Sort-Object | ForEach-Object { "{0},{1}" -f $_, [math]::Round($buckets[$_]) })
            Set-Content -Path $stallHistoryFile -Value (@('time,stallSec5') + $lines) -Encoding ASCII
        }
        Add-Content -Path $stallHistoryFile -Value ("{0},{1}" -f (Get-Date).ToString('yyyy-MM-ddTHH:mm'), [math]::Round($Sec)) -Encoding ASCII
        # About 6 KB a day; keep roughly the last 60 days.
        if ((Get-Item $stallHistoryFile).Length -gt 400KB) {
            $all = [System.IO.File]::ReadAllLines($stallHistoryFile)
            Set-Content -Path $stallHistoryFile -Value (@('time,stallSec5') + @($all | Select-Object -Skip 1 | Select-Object -Last 17000)) -Encoding ASCII
        }
    } catch { Write-Log "stall history failed: $($_.Exception.Message)" }
}

# Pre-emptive restart setting: -PreemptAfterMin wins; otherwise the upgrade tool's Settings.
function Get-PreemptAfterMin {
    if ($PreemptAfterMin -ge 0) { return $PreemptAfterMin }
    try {
        $f = "$env:USERPROFILE\.openclaw\upgrade-tool-watchdog.json"
        if (Test-Path $f) {
            $c = Get-Content $f -Raw | ConvertFrom-Json
            if ($c.preemptRestart) { return [math]::Max(10, [int]$c.preemptAfterMin) }
        }
    } catch {}
    0
}

# Daily digest of OpenClaw's own log. OpenClaw deletes yesterday's log, which left the 2026-12-17
# freeze investigation with one day of evidence. Each day gets logs\daily\openclaw-<date>.json:
# stall time per hour, the profiler's hottest code, every start-up (time to "ready" and the slowest
# plugins), and error counts. Refreshed about hourly, and right after a new start-up, so at most
# the last hour of a day can be lost when OpenClaw rotates its log. New start-ups also go to
# logs\startup-history.csv and get a STARTUP line in the watchdog log.
$dailyDir = "$logDir\daily"
$startupHistoryFile = "$logDir\startup-history.csv"
function Get-LogDigest([string]$Path) {
    $byHour = New-Object double[] 24
    $stallCount = 0; $stallSec = 0.0; $longest = 0.0
    $hot = @{}; $errs = @{}; $errCount = 0; $warnCount = 0; $lines = 0
    $starts = New-Object System.Collections.ArrayList
    $plugins = @{}
    $first = $null; $last = $null
    foreach ($line in [System.IO.File]::ReadLines($Path)) {
        $lines++
        if ($line -notmatch '"date":"([^"]+)"') { continue }
        try { $t = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal').ToLocalTime() } catch { continue }
        if (-not $first) { $first = $t }; $last = $t
        if ($line -match 'main-thread stall: elapsedMs=(\d+)') {
            $s = [double]$Matches[1] / 1000
            $stallCount++; $stallSec += $s; $byHour[$t.Hour] += $s
            if ($s -gt $longest) { $longest = $s }
            continue
        }
        if ($line.Contains('main-thread stall profile:')) {
            Add-HotFrames $hot $line
            continue
        }
        if ($line.Contains('"1":"loading configuration')) { $plugins = @{}; continue }
        if ($line -match 'plugins\.gateway-load\.plugin\.([\w.-]+) .*?loadAndRegisterMs=([\d.]+)') {
            $plugins[$Matches[1]] = [double]$Matches[2] / 1000; continue
        }
        if ($line -match '"1":"startup phase: ready [\d.]+ms total=([\d.]+)ms') {
            $top = @($plugins.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5 |
                ForEach-Object { [ordered]@{ name = $_.Key; sec = [math]::Round($_.Value) } })
            # Every plugin's load time too (the Plugin Start-up Costs window), not just the top 5.
            $all = [ordered]@{}
            foreach ($kv in @($plugins.GetEnumerator() | Sort-Object Value -Descending)) { $all[$kv.Key] = [math]::Round($kv.Value, 1) }
            [void]$starts.Add([ordered]@{ ready = $t.ToString('yyyy-MM-ddTHH:mm:ss'); seconds = [math]::Round([double]$Matches[1] / 1000); plugins = $top; allPlugins = $all })
            $plugins = @{}
            continue
        }
        if ($line -match '"logLevelName":"(ERROR|FATAL|WARN)"') {
            if ($Matches[1] -eq 'WARN') { $warnCount++; continue }
            $errCount++
            $msg = if ($line -match '^\{"0":"(?:[^"\\]|\\.)*","1":"((?:[^"\\]|\\.)*)"') { $Matches[1] }
                   elseif ($line -match '^\{"0":"((?:[^"\\]|\\.)*)"') { $Matches[1] } else { '?' }
            $msg = ($msg -replace '\\u001b\[[\d;]*m', '' -replace '\\"', '"' -replace '\d+', '#')
            if ($msg.Length -gt 140) { $msg = $msg.Substring(0, 140) }
            $errs[$msg] = [int]$errs[$msg] + 1
        }
    }
    $hotTotal = ($hot.Values | Measure-Object -Sum).Sum
    [ordered]@{
        date        = [regex]::Match([IO.Path]::GetFileName($Path), '\d{4}-\d\d-\d\d').Value
        generatedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        logBytes    = (Get-Item $Path).Length
        lines       = $lines
        firstAt     = if ($first) { $first.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null }
        lastAt      = if ($last) { $last.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null }
        stalls      = [ordered]@{ count = $stallCount; totalSec = [math]::Round($stallSec); longestSec = [math]::Round($longest, 1)
                                  byHourSec = @($byHour | ForEach-Object { [math]::Round($_) }) }
        hotTotalSec = [math]::Round([double]$hotTotal, 1)
        hotSpots    = @($hot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 10 |
                        ForEach-Object { [ordered]@{ frame = $_.Key; sec = [math]::Round($_.Value, 1); pct = if ($hotTotal) { [math]::Round(100 * $_.Value / $hotTotal) } else { 0 } } })
        starts      = @($starts)
        errors      = [ordered]@{ count = $errCount; warnCount = $warnCount; kinds = $errs.Count
                                  top = @($errs.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 60 |
                                          ForEach-Object { [ordered]@{ msg = $_.Key; count = $_.Value } }) }
    }
}

function Update-LogDigest {
    $logs = @(Get-ChildItem "$env:USERPROFILE\.openclaw\tmp\openclaw" -Filter 'openclaw-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    if (-not $logs) { return }
    New-Item -ItemType Directory -Force -Path $dailyDir | Out-Null
    $newest = $logs[-1]
    # A new start-up since the last digest? (Cheap check: the end of the newest log.)
    $lastReady = if ($state.PSObject.Properties['lastStartupReady']) { "$($state.lastStartupReady)" } else { '' }
    $firstRun = -not $lastReady   # first run: record past start-ups quietly
    $newStart = $false
    foreach ($line in @(Get-Content $newest.FullName -Tail 600 -ErrorAction SilentlyContinue)) {
        if ($line.Contains('"1":"startup phase: ready ') -and $line -match '"date":"([^"]+)"') {
            try { $rt = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal').ToLocalTime().ToString('yyyy-MM-ddTHH:mm:ss') } catch { continue }
            if ($rt -gt $lastReady) { $newStart = $true }
        }
    }
    foreach ($f in $logs) {
        $out = Join-Path $dailyDir ($f.BaseName + '.json')
        $have = Get-Item $out -ErrorAction SilentlyContinue
        $stale = (-not $have) -or ($f.LastWriteTime -gt $have.LastWriteTime -and (
                    ((Get-Date) - $have.LastWriteTime).TotalMinutes -ge 55 -or $f.FullName -ne $newest.FullName -or $newStart))
        if (-not $stale) { continue }
        $d = Get-LogDigest $f.FullName
        $tmp = "$out.tmp"
        Set-Content -Path $tmp -Value ($d | ConvertTo-Json -Depth 6) -Encoding UTF8
        Move-Item -Path $tmp -Destination $out -Force
        # Start-up history: add start-ups not recorded yet.
        $known = @{}
        if (Test-Path $startupHistoryFile) { foreach ($l in [IO.File]::ReadAllLines($startupHistoryFile) | Select-Object -Skip 1) { $known[($l -split ',')[0]] = $true } }
        else { Set-Content -Path $startupHistoryFile -Value 'ready,seconds,slowestPlugins,slowestPluginSec' -Encoding ASCII }
        foreach ($s in $d.starts) {
            if ($known[$s.ready]) { continue }
            # Plugins load side by side, so several often finish together (duckduckgo, discord and
            # xai all took ~204 s on 2026-12-17 -- discord's 6,000 files held up the rest). Name
            # every plugin within 20% of the slowest rather than pick one.
            $maxSec = if ($s.plugins.Count) { [double]$s.plugins[0].sec } else { 0 }
            $slowNames = @($s.plugins | Where-Object { $maxSec -gt 0 -and [double]$_.sec -ge 0.8 * $maxSec } | ForEach-Object { $_.name })
            Add-Content -Path $startupHistoryFile -Value ("{0},{1},{2},{3}" -f $s.ready, $s.seconds, ($slowNames -join '+'), $(if ($maxSec) { $maxSec } else { '' })) -Encoding ASCII
            if (-not $firstRun -and $s.ready -gt $lastReady) {
                $slow = if ($slowNames) { " (slowest plugin{0}: {1}, {2} s)" -f $(if ($slowNames.Count -gt 1) { 's' } else { '' }), ($slowNames -join ', '), $maxSec } else { '' }
                $took = "{0}m {1:00}s" -f [math]::Floor($s.seconds / 60), ($s.seconds % 60)
                Write-Log ("STARTUP: gateway ready at {0} after {1}{2}." -f ([datetime]$s.ready).ToString('HH:mm'), $took, $slow)
                # Only for a start-up seen in the last couple of hours (not a backlog from an old log).
                if ($SlowStartupMin -gt 0 -and $s.seconds -ge $SlowStartupMin * 60 -and ((Get-Date) - [datetime]$s.ready).TotalHours -lt 2) {
                    $msg = "The gateway took $took to start$(if ($slowNames) { ", held up by the $($slowNames -join ' / ') plugin$(if ($slowNames.Count -gt 1) { 's' }) ($maxSec s)" })."
                    Send-Toast 'OpenClaw started slowly' $msg
                    Send-Alert 'slowstart' 'OpenClaw gateway started slowly' $msg
                }
            }
        }
        foreach ($s in $d.starts) { if ($s.ready -gt $lastReady) { $lastReady = $s.ready } }
    }
    Set-StateValue 'lastStartupReady' $lastReady
    # Keep about half a year of digests.
    Get-ChildItem $dailyDir -Filter 'openclaw-*.json' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-180) } | Remove-Item -Force -ErrorAction SilentlyContinue
}

# --- What froze it, and the gateway's speed --------------------------------------------------------
# On 2026-12-22 the gateway was frozen for up to 35 minutes an hour all evening. OpenClaw's log had it
# wanting the CPU all the time and getting 0.3% of one core. Two things are behind that, measured here:
# - Many processors (Intel's since 2021) have fast and slow cores. Windows ran everything that Task
#   Scheduler, a service or WMI had started on the 4 slow ones only, with every Windows service, at any
#   priority. With another task keeping those busy, stand-ins for the gateway were frozen 25-33 of 35
#   seconds while the 16 fast cores were mostly idle. Told never to slow down (the setting behind
#   "Efficiency mode", turned firmly off), they used the fast cores and never froze.
# - Task Scheduler runs a task at priority 7 unless told otherwise: below-normal CPU, low disk and low
#   memory priority, so everything else goes first. OpenClaw 2026.12.16 and later ask for 4 (normal),
#   but a task made by an older version can stay at 7.
# Every process in one call (about 5 ms; the performance counters take 10 s on a PC with 700 processes),
# readable without admin rights for system processes too.
$nativeSrc = @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
namespace OCWatch {
  public class P { public long Id; public string Name; public double Cpu; public long Started; public uint HardFaults; public int BasePriority; public long Parent; public int Session; }
  public static class Native {
    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int c, IntPtr b, int l, out int r);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int c, ref uint v, int l, IntPtr r);
    [DllImport("ntdll.dll")] static extern int NtSetInformationProcess(IntPtr h, int c, ref uint v, int l);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint a, bool b, int p);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint GetPriorityClass(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool SetPriorityClass(IntPtr h, uint c);
    [DllImport("kernel32.dll")] static extern bool GetProcessInformation(IntPtr h, int c, ref uint v, int l);
    [DllImport("kernel32.dll")] static extern bool SetProcessInformation(IntPtr h, int c, ref uint v, int l);
    [StructLayout(LayoutKind.Sequential)] struct Throttle { public uint Version, Control, State; }
    [DllImport("kernel32.dll")] static extern bool GetProcessInformation(IntPtr h, int c, ref Throttle v, int l);
    [DllImport("kernel32.dll")] static extern bool SetProcessInformation(IntPtr h, int c, ref Throttle v, int l);
    [DllImport("kernel32.dll")] static extern bool GetSystemCpuSetInformation(IntPtr b, int l, out int r, IntPtr p, int f);
    [StructLayout(LayoutKind.Sequential)] class MemStatus { public uint Len = 64; public uint Load; public ulong Total, Avail, TotalPage, AvailPage, TotalVirt, AvailVirt, Ext; }
    [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx([In, Out] MemStatus m);
    public static double[] MemoryGB() { var m = new MemStatus(); GlobalMemoryStatusEx(m); return new double[] { m.Avail / 1073741824.0, m.Total / 1073741824.0 }; }
    // Process 0 is "Idle": its CPU time is what all cores together didn't use.
    public static List<P> Processes() {
      var list = new List<P>(); if (IntPtr.Size != 8) return list;
      int len = 1 << 20, need;
      for (int i = 0; i < 8; i++) {
        IntPtr b = Marshal.AllocHGlobal(len);
        try {
          int st = NtQuerySystemInformation(5, b, len, out need);
          if (st == unchecked((int)0xC0000004)) { len = Math.Max(len * 2, need + 65536); continue; }
          if (st != 0) return list;
          long p = b.ToInt64();
          while (true) {
            IntPtr e = new IntPtr(p); var x = new P();
            x.HardFaults = (uint)Marshal.ReadInt32(e, 16); x.Started = Marshal.ReadInt64(e, 32);
            x.Cpu = (Marshal.ReadInt64(e, 40) + Marshal.ReadInt64(e, 48)) / 1e7;
            int n = (ushort)Marshal.ReadInt16(e, 56); IntPtr s = Marshal.ReadIntPtr(e, 64);
            x.Name = s == IntPtr.Zero ? "Idle" : Marshal.PtrToStringUni(s, n / 2);
            x.BasePriority = Marshal.ReadInt32(e, 72); x.Id = Marshal.ReadInt64(e, 80); x.Parent = Marshal.ReadInt64(e, 88); x.Session = Marshal.ReadInt32(e, 100);
            list.Add(x);
            int next = Marshal.ReadInt32(e, 0); if (next == 0) return list; p += next;
          }
        } finally { Marshal.FreeHGlobal(b); }
      }
      return list;
    }
    // CPU priority class, disk (I/O) priority, memory priority and "power throttling" (0 = up to Windows,
    // 1 = never slow it down, 2 = efficiency mode); null if the process can't be read.
    public static uint[] GetSpeed(int id) {
      IntPtr h = OpenProcess(0x1000, false, id); if (h == IntPtr.Zero) return null;
      try {
        uint io = 99, mem = 99; NtQueryInformationProcess(h, 33, ref io, 4, IntPtr.Zero); GetProcessInformation(h, 0, ref mem, 4);
        var t = new Throttle { Version = 1 }; GetProcessInformation(h, 4, ref t, 12);
        return new uint[] { GetPriorityClass(h), io, mem, (t.Control & 1) == 0 ? 0u : (t.State & 1) == 0 ? 1u : 2u };
      } finally { CloseHandle(h); }
    }
    public static bool SetSpeed(int id, uint cls, uint io, uint mem, uint throttle) {
      IntPtr h = OpenProcess(0x1200, false, id); if (h == IntPtr.Zero) return false;
      try {
        bool a = SetPriorityClass(h, cls); int b = NtSetInformationProcess(h, 33, ref io, 4); bool c = SetProcessInformation(h, 0, ref mem, 4);
        // Windows 10 before 1709 doesn't know this one, and doesn't have the problem either.
        var t = new Throttle { Version = 1, Control = throttle == 0 ? 0u : 1u, State = throttle == 2 ? 1u : 0u }; SetProcessInformation(h, 4, ref t, 12);
        return a && b == 0 && c;
      } finally { CloseHandle(h); }
    }
    // Idle and total seconds since Windows started of the slow cores and of the fast ones, and how many
    // of each; null if they are all alike (or there are too many to see in one go).
    public static double[] CoreTimes() {
      try {
        int n = Environment.ProcessorCount, len; GetSystemCpuSetInformation(IntPtr.Zero, 0, out len, IntPtr.Zero, 0);
        if (len <= 0) return null;
        var cls = new int[n]; int seen = 0, max = 0, min = 255; IntPtr b = Marshal.AllocHGlobal(len);
        try {
          if (!GetSystemCpuSetInformation(b, len, out len, IntPtr.Zero, 0)) return null;
          for (int o = 0; o < len; o += Marshal.ReadInt32(b, o)) {
            int cpu = Marshal.ReadByte(b, o + 14), c = Marshal.ReadByte(b, o + 18); if (Marshal.ReadInt16(b, o + 12) != 0 || cpu >= n) return null;
            cls[cpu] = c; seen++; max = Math.Max(max, c); min = Math.Min(min, c);
          }
        } finally { Marshal.FreeHGlobal(b); }
        if (seen != n || max == min) return null;
        var r = new double[6]; b = Marshal.AllocHGlobal(48 * n);
        try {
          if (NtQuerySystemInformation(8, b, 48 * n, out len) != 0) return null;
          for (int i = 0; i < n; i++) { int k = cls[i] < max ? 0 : 3; r[k] += Marshal.ReadInt64(b, 48 * i) / 1e7; r[k + 1] += (Marshal.ReadInt64(b, 48 * i + 8) + Marshal.ReadInt64(b, 48 * i + 16)) / 1e7; r[k + 2]++; }
        } finally { Marshal.FreeHGlobal(b); }
        return r;
      } catch (EntryPointNotFoundException) { return null; }
    }
  }
}
'@
# Compiled once and kept: the compiler is a program of its own, which runs on the slow cores, every 5 minutes.
function Initialize-Native {
    if ('OCWatch.Native' -as [type]) { return }
    $dll = $null; $new = $null
    try {
        $dir = "$env:USERPROFILE\.openclaw\cache\upgrade-tool"
        $id = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($nativeSrc))).Replace('-', '').Substring(0, 16)
        $name = "watchdog-$($PSVersionTable.PSVersion.Major)-"; $dll = "$dir\$name$id.dll"
        if (-not (Test-Path -LiteralPath $dll)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $new = "$dir\new-$PID.dll"; Add-Type -TypeDefinition $nativeSrc -OutputAssembly $new -OutputType Library; Move-Item -LiteralPath $new -Destination $dll -Force
            Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -like "$name*.dll" -and $_.Name -ne "$name$id.dll" } | Remove-Item -Force -ErrorAction SilentlyContinue
        }
        Add-Type -LiteralPath $dll
        if (-not ('OCWatch.Native' -as [type])) { throw 'not in there' }
    } catch {
        # Damaged, or this PC doesn't allow it: as before.
        foreach ($f in $dll, $new) { if ($f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
        if (-not ('OCWatch.Native' -as [type])) { Add-Type -TypeDefinition $nativeSrc }
    }
}

# The gateway's process, from its lock file. 0 if there's none.
function Get-GatewayPid {
    try {
        $fs = [System.IO.File]::Open($lockPath, 'Open', 'Read', 'ReadWrite, Delete')
        try { $raw = (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        $l = $raw.Substring(0, $raw.LastIndexOf('}') + 1) | ConvertFrom-Json
        if ("$($l.role)" -eq 'gateway') {
            $p = Get-Process -Id ([int]$l.pid) -ErrorAction Stop; $born = $null; try { $born = $p.StartTime } catch {}
            if ($p.ProcessName -eq 'node' -and (Test-LockOwner $born $l)) { return [int]$l.pid }
        }
    } catch {}
    0
}

# The same, but also while it's still starting: it only writes the lock file late in its start-up (after
# 11 of 28 minutes, once). Then it's known by its command line, with this port in it.
function Find-GatewayPid {
    $id = Get-GatewayPid
    if ($id) { return $id }
    $p = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)" -match "index\.js`"?\s+gateway\b.*--port[= ]$Port\b" } | Sort-Object CreationDate -Descending)
    $(if ($p.Count) { [int]$p[0].ProcessId } else { 0 })
}

# CPU used by every program between two runs, from what each process had used by then. A program that
# started and ended in between is only visible as time nobody left running accounts for (Ended).
$cpuFile = "$logDir\cpu-snapshot.csv"
function Save-CpuSnapshot($Procs, [datetime]$At, $CoreTimes) {
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add((@($At.ToUniversalTime().Ticks.ToString()) + @($CoreTimes | Where-Object { $null -ne $_ } | ForEach-Object { ([double]$_).ToString('F1', [Globalization.CultureInfo]::InvariantCulture) })) -join ',')
    foreach ($p in $Procs) { if ($p.Id -eq 0 -or $p.Cpu -ge 0.5) { $l.Add([string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0},{1},{2:F1},{3},{4}', $p.Id, $p.Started, $p.Cpu, $p.HardFaults, $p.Name)) } }
    [IO.File]::WriteAllLines($cpuFile, $l)
}
# How busy other programs kept the PC, in per cent of its processor: one line per run.
$loadHistoryFile = "$logDir\pc-load.csv"
function Add-LoadHistory([double]$Busy, [datetime]$At) {
    if (-not (Test-Path -LiteralPath $loadHistoryFile)) { Set-Content -LiteralPath $loadHistoryFile -Value 'time,busyPercent' -Encoding ASCII }
    Add-Content -LiteralPath $loadHistoryFile -Value ("{0},{1}" -f $At.ToString('yyyy-MM-ddTHH:mm'), [math]::Round([math]::Max(0, $Busy))) -Encoding ASCII
    if ((Get-Item -LiteralPath $loadHistoryFile).Length -gt 2MB) { $all = [IO.File]::ReadAllLines($loadHistoryFile); [IO.File]::WriteAllLines($loadHistoryFile, @($all[0]) + @($all | Select-Object -Last 50000)) }
}
function Read-CpuSnapshot {
    if (-not (Test-Path -LiteralPath $cpuFile)) { return $null }
    $l = [IO.File]::ReadAllLines($cpuFile); $by = @{}
    foreach ($x in $l | Select-Object -Skip 1) { $c = $x.Split([char[]]',', 5); $by["$($c[0])|$($c[1])"] = [pscustomobject]@{ Cpu = [double]::Parse($c[2], [Globalization.CultureInfo]::InvariantCulture); HardFaults = [long]$c[3] } }
    $h = $l[0].Split(',')
    [pscustomobject]@{ At = (New-Object datetime ([long]$h[0]), 'Utc'); By = $by; CoreTimes = $(if ($h.Count -eq 7) { @($h[1..6] | ForEach-Object { [double]::Parse($_, [Globalization.CultureInfo]::InvariantCulture) }) }) }
}
# How busy the slow and the fast cores were in between. Null on a processor whose cores are all alike.
function Compare-CoreTimes($Old, $New) {
    if (-not $Old -or -not $New -or $New[1] -le $Old[1] -or $New[4] -le $Old[4]) { return $null }
    $b = foreach ($k in 0, 3) { [math]::Min(100.0, [math]::Max(0.0, 100 * (1 - ($New[$k] - $Old[$k]) / ($New[$k + 1] - $Old[$k + 1])))) }
    [pscustomobject]@{ SlowBusy = $b[0]; FastBusy = $b[1]; Slow = [int]$New[2]; Fast = [int]$New[5] }
}
function Compare-CpuSnapshot($Old, $Procs, [datetime]$At, [int]$GatewayPid, [int]$Cores, $CoreTimes) {
    if (-not $Old) { return $null }
    $sec = ($At.ToUniversalTime() - $Old.At).TotalSeconds
    if ($sec -lt 30 -or $sec -gt 1200) { return $null }   # the PC slept, or the watchdog was off
    $all = $sec * $Cores; $idle = 0.0; $known = 0.0; $names = @{}; $fresh = @{}; $svc = @{}; $g = $null
    foreach ($p in $Procs) {
        $o = $Old.By["$($p.Id)|$($p.Started)"]
        $d = [math]::Max(0.0, $p.Cpu - $(if ($o) { $o.Cpu } else { 0.0 }))
        if ($p.Id -eq 0) { $idle = $d; continue }
        $known += $d
        if ($p.Id -eq $GatewayPid) { $g = [pscustomobject]@{ Cpu = $d; HardFaults = $(if ($o) { [long]$p.HardFaults - $o.HardFaults } else { 0 }); BasePriority = $p.BasePriority; Started = [datetime]::FromFileTimeUtc($p.Started).ToLocalTime() }; continue }
        $n = $p.Name -replace '\.exe$', ''
        $names[$n] = [double]$names[$n] + $d
        if ($p.Session -eq 0) { $svc[$n] = [double]$svc[$n] + $d }
        if (-not $o -and [datetime]::FromFileTimeUtc($p.Started) -gt $Old.At) { $fresh[$n] = [double]$fresh[$n] + $d }
    }
    $busy = [math]::Min(100.0, [math]::Max(0.0, 100 * (1 - $idle / $all)))
    [pscustomobject]@{
        Sec = $sec; Busy = $busy; Ended = [math]::Max(0.0, $busy - 100 * $known / $all); Gateway = $g
        Kinds = Compare-CoreTimes $Old.CoreTimes $CoreTimes
        # What runs in the background with it (Windows' own session): it shares the slow cores with these.
        Services = @($svc.GetEnumerator() | Where-Object { $_.Value -ge 0.05 * $sec } | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { $_.Key })
        Programs = @($names.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 4 | ForEach-Object { [pscustomobject]@{ n = $_.Key; p = [math]::Round(100 * $_.Value / $all) } } | Where-Object { $_.p -ge 1 })
        # New ones that are still running: with a compiler, one of many like it.
        Fresh = @($fresh.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1 | ForEach-Object { $_.Key })
    }
}
function Format-Program([string]$n) {
    $k = @{ MsMpEng = 'Microsoft Defender'; vmmem = 'a virtual machine'; vmmemWSL = 'WSL'; vmwp = 'a virtual machine'; SearchIndexer = 'Windows Search'; TiWorker = 'Windows Update'; TrustedInstaller = 'Windows Update'; 'OneDrive.Sync.Service' = 'OneDrive'; dwm = 'the Windows desktop' }[$n]
    $(if ($k) { "$n ($k)" } else { $n })
}
# "serializeFileLogRecord@openclaw:dist/redact.mjs:7" -> "serializeFileLogRecord in redact.mjs"
function Format-HotFrame([string]$f) {
    if ($f -match 'garbage collector') { return 'cleaning up its memory (garbage collection)' }
    $x = $f -replace '^\[native\] in ', '' -replace ':\d+$', ''
    $(if ($x -match '^(.*?)@(?:.*[/:])?([^/:]+)$') { "$($Matches[1]) in $($Matches[2])" } else { $x.TrimEnd('@') })
}
# Why it was frozen: $Frozen seconds since the last run, $Load from Compare-CpuSnapshot, free and total
# memory in GB. What tells the reasons apart is the CPU time the gateway got. Frozen for minutes with
# hardly any means it was waiting for its turn, not working.
function Get-FreezeCause([double]$Frozen, $Load, [double]$FreeGB, [double]$TotalGB, $Hot, [datetime]$Now) {
    $g = $Load.Gateway; $k = $Load.Kinds
    if (-not $g) { return $null }
    $age = ($Now - $g.Started).TotalMinutes
    $low = $g.BasePriority -lt 8
    # On the slow cores only, and those were a lot busier than the fast ones.
    $slow = $k -and -not $g.FullSpeed -and $k.SlowBusy -ge 40 -and $k.SlowBusy -ge 1.5 * $k.FastBusy
    $got = "{0:N0} s of CPU in {1:N0} min" -f $g.Cpu, [math]::Max(1, $Load.Sec / 60)
    $first = $(if ($low) { ' Windows runs the gateway at below-normal priority, so everything else goes first.' } else { '' })
    $cores = $(if ($slow) { "this processor's {0} slow cores, which were {1:N0}% busy (the {2} fast ones: {3:N0}%)" -f $k.Slow, $k.SlowBusy, $k.Fast, $k.FastBusy } else { '' })
    $who = @()
    $list = @($Load.Programs | Select-Object -First 3 | ForEach-Object { "$(Format-Program $_.n) $($_.p)%" })
    if ($Load.Ended -gt $Load.Busy / 2) { $who = @($(if ($Load.Fresh) { "programs like $($Load.Fresh[0])" } else { 'short-lived programs' })); $list = @("short-lived programs$(if ($Load.Fresh) { " such as $(Format-Program $Load.Fresh[0])" }) {0:N0}%" -f $Load.Ended) + @($list | Select-Object -First 2) }
    $code = 'waiting'; $what = "The gateway was waiting, not working (it used $got), and the PC wasn't busy on average: a short burst from another program, or a slow disk.$first"
    if ($age -lt 45) { $code = 'startup'; $what = "The gateway had only started {0:N0} min before, and loading its plugins freezes it for a while.{1}" -f $age, $(if ($slow) { " Windows treats it as a background program, and those run on $cores." }) }
    elseif ($g.Cpu -ge 0.6 * [math]::Min($Frozen, $Load.Sec)) {
        $top = @($Hot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1)
        $who = @($(if ($top) { Format-HotFrame $top[0].Key }))
        $code = 'own'; $what = "OpenClaw itself was busy: it used $got.$(if ($top) { " Most of it in: $(Format-HotFrame $top[0].Key)." })"
    }
    elseif ($slow) { $code = 'slowcores'; $who = @($Load.Services | ForEach-Object { Format-Program $_ }); $what = "The gateway hardly got a turn ($got). Windows treats it as a background program, and those run on $cores.$(if ($who) { " Busiest in the background: $($who -join ', ')." })" }
    elseif ($Load.Busy -ge 50) { $code = 'cpu'; $who = @($who) + @($Load.Programs | Select-Object -First (3 - $who.Count) | ForEach-Object { Format-Program $_.n }); $what = ("The PC was busy ({0:N0}% of its CPU in use): {1}. The gateway got $got.{2}" -f $Load.Busy, ($list -join ', '), $first) }
    elseif ($g.HardFaults -ge 500 -or $FreeGB -lt [math]::Max(1.0, 0.05 * $TotalGB)) {
        $code = 'memory'
        $what = "Windows had moved the gateway's memory out to disk and it had to be read back ({0:N0} times); {1:N0} of {2:N0} GB was free.{3}" -f $g.HardFaults, $FreeGB, $TotalGB, $(if ($low) { ' At below-normal priority its memory is the first to go.' } else { '' })
    }
    [pscustomobject]@{ Code = $code; Text = $what; Low = ($low -or $slow); Who = @($(if ($code -in 'cpu', 'own', 'slowcores') { $who }) | Where-Object { $_ }) }
}
# One line per 5 minutes with a freeze worth explaining, for the tool's What Froze It window.
$freezeFile = "$logDir\freeze-history.jsonl"
function Add-FreezeRecord($Cause, [double]$Frozen, $Load, [double]$FreeGB, [datetime]$At) {
    $r = [ordered]@{ t = $At.ToString('yyyy-MM-dd HH:mm'); frozen = [math]::Round($Frozen); code = $Cause.Code; text = $Cause.Text; low = $Cause.Low; who = @($Cause.Who)
                     busy = [math]::Round($Load.Busy); ended = [math]::Round($Load.Ended); fresh = "$($Load.Fresh)"; gwCpu = [math]::Round($Load.Gateway.Cpu); hardFaults = $Load.Gateway.HardFaults
                     freeGB = [math]::Round($FreeGB, 1); fullSpeed = [bool]$Load.Gateway.FullSpeed; slowBusy = $(if ($Load.Kinds) { [math]::Round($Load.Kinds.SlowBusy) }); fastBusy = $(if ($Load.Kinds) { [math]::Round($Load.Kinds.FastBusy) }); programs = @($Load.Programs) }
    Add-Content -LiteralPath $freezeFile -Value (ConvertTo-Json -InputObject $r -Depth 4 -Compress) -Encoding UTF8
    if ((Get-Item -LiteralPath $freezeFile).Length -gt 3MB) { $all = [IO.File]::ReadAllLines($freezeFile); [IO.File]::WriteAllLines($freezeFile, @($all | Select-Object -Last 5000)) }
}

# The upgrade tool's watchdog settings; -SetSpeed writes its own part and leaves the rest alone.
$prefsFile = "$env:USERPROFILE\.openclaw\upgrade-tool-watchdog.json"
function Get-WatchdogPref([string]$Name) { try { (Get-Content -LiteralPath $prefsFile -Raw -ErrorAction Stop | ConvertFrom-Json).$Name } catch { $null } }
function Set-WatchdogPref([string]$Name, $Value) {
    $c = $null; try { $c = Get-Content -LiteralPath $prefsFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
    if (-not $c) { $c = [pscustomobject]@{} }
    $c | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    Set-Content -LiteralPath $prefsFile -Value ($c | ConvertTo-Json) -Encoding ASCII
}
# The gateway and the programs it has started: Windows doesn't pass full speed on to those. Returns how
# many were changed; -1 if the gateway itself couldn't be.
function Set-ProcessSpeed([string]$Speed, [int]$GatewayPid) {
    Initialize-Native
    $v = $(if ($Speed -eq 'Full') { @(0x20, 2, 5, 1) } else { @(0x4000, 1, 2, 0) })   # class, disk, memory, throttling
    $procs = [OCWatch.Native]::Processes(); $ids = New-Object System.Collections.Generic.List[int]; $ids.Add($GatewayPid)
    for ($i = 0; $i -lt $ids.Count; $i++) {
        $me = @($procs | Where-Object { $_.Id -eq $ids[$i] })[0]
        foreach ($p in $procs) { if ($me -and $p.Parent -eq $me.Id -and $p.Started -ge $me.Started -and -not $ids.Contains([int]$p.Id)) { $ids.Add([int]$p.Id) } }
    }
    $n = 0
    foreach ($id in $ids) {
        $cur = [OCWatch.Native]::GetSpeed($id)
        # Children: only those with the priority the gateway gave them, not one they chose.
        if (-not $cur -or "$cur" -eq "$v" -or ($id -ne $GatewayPid -and ($cur[0] -notin 0x20, 0x4000 -or $cur[3] -eq 2))) { continue }
        if ([OCWatch.Native]::SetSpeed($id, $v[0], $v[1], $v[2], $v[3])) { $n++ } elseif ($id -eq $GatewayPid) { return -1 }
    }
    $n
}
# Changes the gateway's task (for the next start) and the gateway that's running now, with the programs
# it started before this. Nothing is restarted. Full = normal CPU, disk and memory priority on any core;
# Background = the way Windows does it: all three lower, and it picks the cores.
function Set-GatewaySpeed([string]$Speed, [int]$GatewayPid) {
    $did = @(); $bad = @(); $full = $Speed -eq 'Full'; $level = $(if ($full) { 4 } else { 7 })
    try {
        $t = Get-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop
        if ([int]$t.Settings.Priority -ne $level) {
            $t.Settings.Priority = $level
            Set-ScheduledTask -InputObject $t -ErrorAction Stop | Out-Null
            $did += "the '$GatewayTaskName' task now starts it at $(if ($full) { 'normal' } else { 'below-normal' }) priority"
        }
    } catch { $bad += "the '$GatewayTaskName' task couldn't be changed: $($_.Exception.Message.Trim())" }
    if ($GatewayPid) {
        $n = Set-ProcessSpeed $Speed $GatewayPid
        if ($n -lt 0) { $bad += "the running gateway (PID $GatewayPid) couldn't be changed" }
        elseif ($n) { $did += "the running gateway$(if ($n -gt 1) { " and $($n - 1) program$(if ($n -gt 2) { 's' }) it had started" }) switched to $(if ($full) { 'full speed' } else { "Windows' background treatment" })" }
    }
    [pscustomobject]@{ Did = $did; Failed = $bad }
}
# Full speed, if it was asked for: checked at every run, because each start of the gateway begins without
# it, and OpenClaw can put its task back to what it was. After a restart, $WaitSec allows the new gateway
# a moment to show up, so even its start-up (its heaviest work) is done at full speed.
function Update-GatewaySpeed([int]$WaitSec = 0, [int]$NotPid = 0) {
    if (-not (Get-WatchdogPref 'fullSpeed')) { return }
    try {
        $end = (Get-Date).AddSeconds($WaitSec); $id = Find-GatewayPid
        while ((-not $id -or $id -eq $NotPid) -and (Get-Date) -lt $end) { Start-Sleep -Seconds 1; $id = Find-GatewayPid }
        if (-not $id -or $id -eq $NotPid) { return }
        Initialize-Native
        $key = "$id|$((Get-Process -Id $id -ErrorAction Stop).StartTime.Ticks)"; $cur = [OCWatch.Native]::GetSpeed($id)
        if ($state.PSObject.Properties['speedKey'] -and $state.speedKey -eq $key -and $cur -and $cur[0] -eq 0x20 -and $cur[3] -eq 1) { [void](Set-ProcessSpeed 'Full' $id); return }
        $r = Set-GatewaySpeed 'Full' $id
        if ($r.Did) { Write-Log "SPEED kept at full: $($r.Did -join '; ')." }
        # Refused (a task that needs admin rights): said once, not at every start.
        $err = "$($r.Failed -join '; ')"
        if ($err -and (-not $state.PSObject.Properties['speedError'] -or $state.speedError -ne $err)) { Write-Log "SPEED: $err" }
        Set-StateValue 'speedError' $err
        Set-StateValue 'speedKey' $key
    } catch { Write-Log "gateway speed check failed: $($_.Exception.Message)" }
}

# --- Disk space ----------------------------------------------------------------------------------
# On 2026-12-21 C: had been filling up for weeks and was down to 4 GB. Nothing had said so: the tool's
# Diagnose window checks, but only when it's opened.
function Get-LowDiskLimit {
    if ($LowDiskGB -ge 0) { return $LowDiskGB }
    try { $c = Get-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-watchdog.json" -Raw -ErrorAction Stop | ConvertFrom-Json; if ($null -ne $c.lowDiskGB) { return [math]::Max(0, [int]$c.lowDiskGB) } } catch {}
    10
}
function Get-FolderGB([string]$Path) {
    $sum = 0L
    if (Test-Path -LiteralPath $Path -PathType Container) { try { foreach ($f in (New-Object IO.DirectoryInfo $Path).EnumerateFiles('*', 'AllDirectories')) { $sum += $f.Length } } catch {} }
    $sum / 1GB
}
# What this tool and OpenClaw leave behind that can safely be cleared, biggest first.
function Get-ClearableSpace {
    $l = @()
    $l += [pscustomobject]@{ Name = "npm's download cache"; How = 'Clear Cache'; GB = Get-FolderGB "$env:LOCALAPPDATA\npm-cache" }
    $old = 0.0
    foreach ($d in @(Get-ChildItem -LiteralPath "$env:APPDATA\npm", "$env:APPDATA\npm\node_modules" -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\.openclaw(-previous|\.package-backup-|\.update-stage-)' })) { $old += Get-FolderGB $d.FullName }
    $l += [pscustomobject]@{ Name = 'old copies of OpenClaw'; How = 'Clear Cache'; GB = $old }
    $l += [pscustomobject]@{ Name = 'OpenClaw backups'; How = 'Backups'; GB = Get-FolderGB "$env:USERPROFILE\OpenClawBackups" }
    foreach ($d in @(Get-ChildItem -LiteralPath $env:USERPROFILE -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(\.openclaw-before-restore-|OpenClawRestore-)' })) { $l += [pscustomobject]@{ Name = "$($d.Name), left by a restore"; How = 'delete it if all is well'; GB = Get-FolderGB $d.FullName } }
    $cmd = "$env:USERPROFILE\.openclaw\gateway.cmd"
    if ((Test-Path -LiteralPath $cmd) -and (Get-Content -LiteralPath $cmd -Raw) -match '(?im)^\s*"([^"\r\n]+)\\node\.exe"') {
        $cur = $Matches[1]
        foreach ($d in @(Get-ChildItem -LiteralPath (Split-Path $cur) -Directory -Filter 'node-*' -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $cur -and (Test-Path -LiteralPath "$($_.FullName)\node.exe") })) { $l += [pscustomobject]@{ Name = "old $($d.Name)"; How = 'delete it if nothing uses it'; GB = Get-FolderGB $d.FullName } }
    }
    @($l | Where-Object { $_.GB -ge 0.1 } | Sort-Object GB -Descending)
}
# 0 = fine, 1 = under the limit, 2 = under 2 GB. Once warned, it takes a bit more than the limit to be
# fine again, so a drive hovering around it doesn't warn every day.
function Get-DiskLevel([double]$FreeGB, [double]$Limit, [int]$Before) {
    if ($Limit -le 0) { return 0 }
    if ($FreeGB -lt [math]::Min(2, $Limit) -or ($Before -eq 2 -and $FreeGB -lt [math]::Min(3, $Limit))) { return 2 }
    if ($FreeGB -lt $Limit -or ($Before -ge 1 -and $FreeGB -lt $Limit * 1.2)) { return 1 }
    0
}
# One line a day in logs\disk-history.csv, for "it was 29 GB a week ago".
function Update-DiskHistory([double]$FreeGB, [datetime]$Now) {
    $f = "$logDir\disk-history.csv"; $rows = @()
    if (Test-Path -LiteralPath $f) { $rows = @([IO.File]::ReadAllLines($f) | Where-Object { $_ -match '^\d{4}-\d\d-\d\d,[\d.]+$' }) }
    $day = $Now.ToString('yyyy-MM-dd')
    if (-not @($rows | Where-Object { $_.StartsWith($day) }).Count) {
        $rows += "$day," + $FreeGB.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
        [IO.File]::WriteAllLines($f, @('date,freeGB') + @($rows | Select-Object -Last 180))
    }
    $rows
}
function Get-DiskTrend($Rows, [double]$FreeGB, [datetime]$Now) {
    foreach ($r in @($Rows)) {
        $p = "$r" -split ','; $d = [datetime]::ParseExact($p[0], 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture); $ago = ($Now.Date - $d).Days
        if ($ago -gt 8) { continue }   # the oldest one from the last 8 days
        $was = [double]::Parse($p[1], [Globalization.CultureInfo]::InvariantCulture)
        if ($ago -ge 1 -and $was - $FreeGB -ge 1) { return "; it was {0:N0} GB {1}" -f $was, $(if ($ago -ge 6) { 'a week ago' } elseif ($ago -eq 1) { 'yesterday' } else { "$ago days ago" }) }
        return ''
    }
    ''
}

# --- Scheduled backups ---------------------------------------------------------------------------
$backupScript = "$PSScriptRoot\openclaw-backup.ps1"
$backupConfigFile = "$env:USERPROFILE\.openclaw\upgrade-tool-backup.json"
$backupStatusFile = "$env:USERPROFILE\.openclaw\upgrade-tool-backup-status.json"
# The latest scheduled time that has passed.
function Get-BackupSlot($Cfg, [datetime]$Now) {
    $t = $Now.Date.AddHours([int]$Cfg.hour)
    if ("$($Cfg.every)" -eq 'daily') { if ($t -gt $Now) { $t = $t.AddDays(-1) }; return $t }
    $t = $t.AddDays(-(([int]$Now.DayOfWeek - [int][DayOfWeek]"$($Cfg.day)" + 7) % 7))
    if ($t -gt $Now) { $t.AddDays(-7) } else { $t }
}
# Due if none has succeeded since then (so one missed while the PC was off runs later). A failed one
# is tried again after 6 hours.
function Test-BackupDue($Cfg, $Status, [datetime]$Now) {
    $when = { param($n) if ($Status -and $Status.PSObject.Properties[$n] -and $Status.$n) { try { return [datetime]$Status.$n } catch {} }; [datetime]::MinValue }
    $slot = Get-BackupSlot $Cfg $Now; $ok = & $when 'lastOk'; $try = & $when 'lastAttempt'
    $ok -lt $slot -and ($try -lt $slot -or ($Now - $try).TotalHours -ge 6)
}

# The version of the node.exe that gateway.cmd names (or the one on PATH), from the file itself:
# nothing is run. '' if there isn't one.
function Get-GatewayNodeVersion {
    $exe = Get-GatewayNodePath
    if (-not $exe -or -not (Test-Path -LiteralPath $exe)) { $c = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1; $exe = $(if ($c) { $c.Source } else { '' }) }
    if ($exe -and "$((Get-Item -LiteralPath $exe).VersionInfo.ProductVersion)" -match '^\d+\.\d+\.\d+') { $Matches[0] } else { '' }
}

# --- Known security holes ------------------------------------------------------------------------
# The functions up to Update-Security are the same as in upgrade-gui.ps1 ($securitySrc) -- keep them in step (a test compares them).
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
# Looked up once a day, and right after OpenClaw, Node.js or a plugin changed. In the state file: which ones are known here,
# each told once. When that failed, it's tried again two hours later.
function Update-Security([datetime]$Now) {
    $old = $(if ($state.PSObject.Properties['security']) { $state.security } else { $null }); $ver = "$($state.installedVersion)"; $node = "$($state.nodeVersion)"; if (-not $ver) { return }
    $have = @("openclaw@$ver", "node@$node") + @(Get-PluginPackages | ForEach-Object { "$($_.Package)@$($_.Version)" }) -join ' '
    if ($old -and $old.at -and "$($old.have)" -eq $have -and ($Now - [datetime]$old.at).TotalHours -lt $SecurityEveryHours) { return }
    $latest = $(if ($state.PSObject.Properties['latestVersion']) { "$($state.latestVersion)" } else { '' })
    $info = Update-SecurityInfo $ver $latest $node ([math]::Min(20, $SecurityEveryHours)); $known = @($(if ($old) { $old.known }) | Where-Object { $_ }); $told = $(if ($old) { "$($old.node)" } else { '' })
    $fresh = $info -and @($info.asked) -contains "openclaw@$ver" -and [math]::Abs(((Get-Date) - [datetime]$info.at).TotalHours) -lt [math]::Max(1, $SecurityEveryHours)
    if (-not $fresh) { Set-StateValue 'security' ([pscustomobject]@{ at = $Now.AddHours(2 - $SecurityEveryHours).ToString('s'); have = $have; known = $known; node = $told }); return }
    $open = @(Get-OpenHoles $info $ver); $new = @($open | Where-Object { "$($_.id) $($_.package)" -notin $known }); $gone = @($known | Where-Object { $_ -notin @($open | ForEach-Object { "$($_.id) $($_.package)" }) })
    if ($new) {
        foreach ($h in @($new | Select-Object -First 8)) { Write-Log "SECURITY: $($h.in) has a known security hole ($($h.severity)): $($h.title)$(if ($h.fixed) { ". Fixed in $($h.fixed)" }). $($h.id)" }
        if ($new.Count -gt 8) { Write-Log "SECURITY: ... and $($new.Count - 8) more. The upgrade tool's Security Check lists them all." }
        # A minor one isn't worth a message; it's in the log and in the tool.
        if (@($new | Where-Object { "$($_.severity)" -ne 'low' })) {
            $what = @($new | ForEach-Object { $_.in } | Select-Object -Unique); $first = $new[0]
            $left = @($new | Where-Object { $_.package -eq 'openclaw' }); $rest = @($left | Where-Object { $latest -and "$($_.id)" -in @(Get-Holes $info $latest | ForEach-Object { "$($_.id)" }) })
            $todo = $(if ($left -and (Test-NewerVersion $latest $ver)) { $(if (-not $rest) { "OpenClaw $latest closes $(if ($left.Count -eq 1) { 'it' } else { 'them' })." } elseif ($rest.Count -lt $left.Count) { "OpenClaw $latest closes $($left.Count - $rest.Count) of them." } else { 'There is no release without it yet.' }) } elseif ($left -and -not $first.fixed) { 'There is no release without it yet.' } else { 'An update closes it.' })
            $m = "$(if ($new.Count -eq 1) { "$($first.title) ($($first.severity))." } else { "The worst: $($first.title) ($($first.severity))." }) $todo Security Check in the upgrade tool says more."
            $title = "$(Join-Names $what): $(Format-Holes $new)"; Send-Toast $title $m; Send-Alert 'upgrades' $title $m
        }
    }
    if ($gone -and $old -and "$($old.have)" -ne $have) { Write-Log "SECURITY: the update closed $($gone.Count) known security hole$(if ($gone.Count -ne 1) { 's' })." }
    $fix = $(if ($info.node -and "$($info.node.version)" -eq $node) { "$($info.node.fixedIn)" } else { $told })
    if ($fix -and $fix -ne $told) {
        Write-Log "SECURITY: Node.js $fix closes security holes that Node $node still has."
        $m = "The gateway runs on Node $node. The upgrade tool can update it: click the Node version in its window."; Send-Toast "Node.js $fix closes security holes" $m; Send-Alert 'upgrades' "Node.js $fix closes security holes" $m
    }
    Set-StateValue 'security' ([pscustomobject]@{ at = $Now.ToString('s'); have = $have; known = @($open | ForEach-Object { "$($_.id) $($_.package)" }); node = $fix })
}

# --- Channels ------------------------------------------------------------------------------------
# The functions up to Update-Channels are the same as in upgrade-gui.ps1 ($channelSrc) -- keep them in step (a test compares them).
function Start-ChannelStatus([int]$Port = 18789, [string]$Ask = 'channels status') {
    $c = New-Object System.Net.Sockets.TcpClient
    try { $a = $c.BeginConnect('127.0.0.1', $Port, $null, $null); if (-not ($a.AsyncWaitHandle.WaitOne(1000) -and $c.Connected)) { return $null } } catch { return $null } finally { $c.Close() }
    $psi = New-Object System.Diagnostics.ProcessStartInfo 'cmd.exe', "/d /c openclaw $Ask --json 2>nul"
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    try { $p = [System.Diagnostics.Process]::Start($psi); [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync() } } catch { $null }
}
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
# In the state file: when it was last asked, and each channel that has been connected at some point, with since
# when it's gone. One that never was isn't news, and one that was switched off or removed is forgotten.
function Update-Channels([datetime]$Now) {
    $old = $(if ($state.PSObject.Properties['channels']) { $state.channels } else { $null }); $list = @($(if ($old) { $old.list }) | Where-Object { $_ })
    $wait = $(if (@($list | Where-Object { $_.since }).Count) { [math]::Min(9, $ChannelEveryMin) } else { $ChannelEveryMin - 1 })
    if ($old -and $old.at -and ($Now - [datetime]$old.at).TotalMinutes -lt $wait) { return }
    $run = Start-ChannelStatus $Port; if ($run) { try { $run.P.PriorityClass = 'BelowNormal' } catch {} }
    $got = Complete-ChannelStatus $run 60
    if ($got) {
        $list = @(foreach ($a in $got.Accounts) {
            $was = @($list | Where-Object { $_.id -eq $a.Id })[0]
            if ($a.Ok) {
                if ($was -and $was.since) { Write-Log "CHANNEL: $($a.Name) is connected again." }
                if ($was -and $was.told) {
                    $m = "It was gone for about $([math]::Round(($Now - [datetime]$was.since).TotalMinutes)) minutes."
                    Send-Toast "OpenClaw: $($a.Name) is connected again" $m; Send-Alert 'channels' "OpenClaw: $($a.Name) is connected again" $m
                }
                [pscustomobject]@{ id = $a.Id; name = $a.Name; since = ''; told = $false }
            } elseif ($was) {
                $since = $(if ($was.since) { ([datetime]$was.since) } else { $Now }); $told = [bool]$was.told
                if (-not $was.since) { Write-Log "CHANNEL: $($a.Name) isn't connected: $($a.Why)." }
                elseif (-not $told -and ($Now - $since).TotalMinutes -ge 9) {
                    $told = $true; $m = "Since about $($since.ToString('h:mm tt')), although the gateway itself runs: $($a.Why). Messages there get no answer. Diagnose & Fix in the upgrade tool says more."
                    Write-Log "CHANNEL: $($a.Name) still isn't connected -- notified."
                    Send-Toast "OpenClaw: $($a.Name) isn't connected" $m; Send-Alert 'channels' "OpenClaw: $($a.Name) isn't connected" $m
                }
                [pscustomobject]@{ id = $a.Id; name = $a.Name; since = $since.ToString('s'); told = $told }
            }
        })
    }
    Set-StateValue 'channels' ([pscustomobject]@{ at = $Now.ToString('s'); list = @($list) })
}

# OpenClaw's scheduled jobs. One that keeps failing does so in silence, unless it was given a place to report
# to. Kept in the state file: the jobs in trouble, each told once. Asked right away after OpenClaw changed.
function Update-Jobs([datetime]$Now) {
    $old = $(if ($state.PSObject.Properties['jobs']) { $state.jobs } else { $null }); $ver = "$($state.installedVersion)"; $at = $Now
    if ($old -and $old.at -and "$($old.version)" -eq $ver -and ($Now - [datetime]$old.at).TotalMinutes -lt $JobEveryMin - 1) { return }
    $list = @($(if ($old) { $old.list }) | Where-Object { $_ })
    $run = Start-ChannelStatus $Port 'cron list --all'; if ($run) { try { $run.P.PriorityClass = 'BelowNormal' } catch {} }
    $got = ConvertFrom-JobList (Read-StatusText $run 60)
    if ($got) {
        $bad = @($got.Jobs | Where-Object { $_.Trouble }); $new = @($bad | Where-Object { $b = $_; -not @($list | Where-Object { $_.id -eq $b.Id -and $_.kind -eq $b.Kind }).Count })
        $fine = @($got.Jobs | Where-Object { $j = $_; -not $j.Trouble -and @($list | Where-Object { $_.id -eq $j.Id }).Count })
        foreach ($j in $new) { Write-Log "JOB: '$($j.Name)' $($j.Trouble)." }
        foreach ($j in $fine) { Write-Log "JOB: '$($j.Name)' works again." }
        if ($new) {
            $hint = ''; try { $e = @(Get-UpgradeEvents | ForEach-Object { $_ } | Where-Object { $_.Changes['openclaw'] })[-1]; if ($e -and ($Now - $e.End).TotalHours -lt 72) { $hint = " OpenClaw was updated to $($e.Changes['openclaw'].To) on $($e.End.ToString('MMM d')), so that may be why." } } catch {}
            $m = "$(@($new | ForEach-Object { "'$($_.Name)' $($_.Trouble)." }) -join ' ')$hint Diagnose & Fix in the upgrade tool says more."
            $title = $(if ($new.Count -eq 1) { "OpenClaw: trouble with the scheduled job '$($new[0].Name)'" } else { "OpenClaw: trouble with $($new.Count) scheduled jobs" })
            Send-Toast $title $m; Send-Alert 'channels' $title $m
        }
        if ($fine) { $title = "OpenClaw: $(Join-Names @($fine | ForEach-Object { "'$($_.Name)'" })) $(if ($fine.Count -eq 1) { 'works' } else { 'work' }) again"; $m = 'A scheduled job that was in trouble ran without an error.'; Send-Toast $title $m; Send-Alert 'channels' $title $m }
        $list = @($bad | ForEach-Object { [pscustomobject]@{ id = $_.Id; name = $_.Name; kind = $_.Kind } })
    } else { $at = $Now.AddMinutes([math]::Min(0, 30 - $JobEveryMin)) }   # no answer: again in half an hour
    Set-StateValue 'jobs' ([pscustomobject]@{ at = $at.ToString('s'); version = $ver; list = @($list) })
}

# New state fields are added on the fly, so a watchdog-state.json from an older version still loads.
function Set-StateValue($name, $value) {
    $state | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
}

New-Item -ItemType Directory -Force -Path $logDir | Out-Null

if ($SetSpeed) {
    try {
        $was = [bool](Get-WatchdogPref 'fullSpeed')
        $r = Set-GatewaySpeed $SetSpeed (Find-GatewayPid)
        # Kept even if the task was refused (it can belong to Administrators): the watchdog switches each
        # new gateway, and that needs no admin rights.
        Set-WatchdogPref 'fullSpeed' ($SetSpeed -eq 'Full')
        # Upgrade Results compares before and after this line.
        if ($was -ne ($SetSpeed -eq 'Full')) { Write-Log "SPEED: gateway $(if ($was) { 'full' } else { 'background' }) -> $($SetSpeed.ToLower())" }
        foreach ($f in $r.Failed) { Write-Log "SPEED: $f" }
        ConvertTo-Json -InputObject ([pscustomobject]@{ ok = (-not $r.Failed); did = @($r.Did); failed = @($r.Failed) }) -Compress
    } catch { "ERROR: $($_.Exception.Message)" }
    exit 0
}

# The upgrade tool takes the gateway down on purpose. It says so in this file, and holds a mutex that Windows
# drops when the tool ends, however it ends. Until v1.21.0 it switched this task off instead, and a PC that
# restarted in the middle of an upgrade was left without a gateway and without a watchdog.
$workFile = "$env:USERPROFILE\.openclaw\upgrade-tool-at-work.json"
if (Test-Path -LiteralPath $workFile) {
    $atWork = $false
    # Not allowed to open it (the tool runs as administrator) means that it's there.
    try { [System.Threading.Mutex]::OpenExisting('Global\OpenClawUpgradeToolAtWork').Dispose(); $atWork = $true } catch { $atWork = $_.Exception.GetBaseException() -is [UnauthorizedAccessException] }
    # The tool is gone, but what it had started can still be converting the databases. For two hours at most.
    if (-not $atWork -and ((Get-Date) - (Get-Item -LiteralPath $workFile).LastWriteTime).TotalHours -lt 2) { $atWork = [bool]@(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)" -match 'openclaw\.mjs"?\s+doctor\b' }).Count }
    if ($atWork) { exit 0 }
    $w = $null; try { $w = Get-Content -LiteralPath $workFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch {}
    Remove-Item -LiteralPath $workFile -Force -ErrorAction SilentlyContinue
    $what = $(if ($w -and $w.what) { "$($w.what)" } else { 'a run of the upgrade tool' })
    Write-Log "CUT OFF: $what$(if ($w -and $w.at) { " from $(([datetime]$w.at).ToString('MMM d, h:mm tt'))" }) didn't finish: the PC restarted, or the tool was closed. Watching the gateway again."
    # For Diagnose & Fix, which offers to finish it.
    if ($what -notmatch '^the (gateway restart|plugin test)') { try { ConvertTo-Json @{ what = $what; at = $(if ($w -and $w.at) { ([datetime]$w.at).ToString('s') } else { (Get-Date).ToString('s') }) } | Set-Content -LiteralPath "$env:USERPROFILE\.openclaw\upgrade-tool-cut-off.json" -Encoding ASCII } catch {} }
    # Cut off in the second or two in which two versions of OpenClaw change places: there's none at all now, and
    # the one from before is whole, one folder further.
    $dir = "$env:APPDATA\npm\node_modules\openclaw"; $was = "$env:APPDATA\npm\.openclaw-previous\node_modules\openclaw"; $back = ''
    if (-not (Test-Path -LiteralPath $dir) -and (Test-Path -LiteralPath "$was\openclaw.mjs")) {
        try { [IO.Directory]::Move($was, $dir); $back = 'OpenClaw'; try { $back = "OpenClaw $((Get-Content -LiteralPath "$dir\package.json" -Raw | ConvertFrom-Json).version)" } catch {}; Write-Log "CUT OFF: OpenClaw's own folder was missing. $back is back in its place." }
        catch { Write-Log "CUT OFF: OpenClaw's own folder is missing, and the kept one couldn't be put back: $($_.Exception.Message)" }
    }
    $title = "$($what.Substring(0, 1).ToUpper())$($what.Substring(1)) didn't finish"
    $m = "The PC restarted, or the upgrade tool was closed, in the middle of it.$(if ($back) { " $back, from before, is back in place." }) If the gateway stays down, the watchdog starts it. Open the upgrade tool and run Diagnose & Fix to see if all is well."
    Send-Toast $title $m; Send-Alert 'upgrades' $title $m
}

$state = $null
if (Test-Path $stateFile) {
    try { $state = Get-Content $stateFile -Raw | ConvertFrom-Json } catch { $state = $null }
}
if (-not $state) {
    $state = [pscustomobject]@{
        lastKnownUp      = $true
        downSince        = $null
        lastRestartAttempt = $null
        lastAlertSent    = $null
    }
}

# Before anything else, and also while the gateway is still starting and doesn't answer yet.
Update-GatewaySpeed

# The upgrade tool can be on a PC before OpenClaw is: no gateway has answered here so far, and nothing would start one.
# That's no outage. It lasts until OpenClaw's own setup has made the gateway's task.
function Test-NoGatewayYet {
    foreach ($n in 'downSince', 'installedVersion', 'nodeVersion') { if ($state.PSObject.Properties[$n] -and $state.$n) { return $false } }
    if ((Test-Path -LiteralPath "$env:USERPROFILE\.openclaw\gateway.cmd") -or (Get-GatewayPid) -or (Test-PortListening)) { return $false }
    try { [void](Get-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop); $false } catch { "$($_.CategoryInfo.Category)" -eq 'ObjectNotFound' }
}
function Test-Gateway([int]$Sec) { try { (Invoke-WebRequest -Uri $gatewayUrl -UseBasicParsing -TimeoutSec $Sec).StatusCode -eq 200 } catch { $false } }
$probeAt = [Diagnostics.Stopwatch]::StartNew()
$up = Test-Gateway 10
if (-not $up -and $SlowProbeSec -gt 0 -and (Test-PortListening)) {
    $up = Test-Gateway $SlowProbeSec
    if ($up) { Write-Log ("SLOW: the gateway needed {0:N0} s and a second try to answer. That's no outage, but it (or the PC) was very busy." -f $probeAt.Elapsed.TotalSeconds) }
}

$now = Get-Date

# Disk space, whether the gateway is up or not: a full drive is a reason for it to be down.
try {
    $limit = Get-LowDiskLimit
    if ($limit -gt 0) {
        $drive = New-Object System.IO.DriveInfo $env:SystemDrive
        $freeGB = $drive.AvailableFreeSpace / 1GB
        $hist = Update-DiskHistory $freeGB $now
        $was = if ($state.PSObject.Properties['diskLevel']) { [int]$state.diskLevel } else { 0 }
        $lvl = Get-DiskLevel $freeGB $limit $was
        if ($lvl -gt $was) {
            $clear = @(Get-ClearableSpace | Select-Object -First 3 | ForEach-Object { "{0} {1:N1} GB ({2})" -f $_.Name, $_.GB, $_.How })
            $msg = ("Only {0:N1} GB free{1}. {2}" -f $freeGB, (Get-DiskTrend $hist $freeGB $now), $(if ($lvl -eq 2) { 'Upgrades, backups and Windows itself can fail now.' } else { 'Under about 2 GB, upgrades, backups and Windows itself can fail.' })) +
                   $(if ($clear.Count) { " You could clear: $($clear -join '; ')." } else { " Little of it is OpenClaw's." })
            Write-Log "DISK: $env:SystemDrive $msg"
            $title = $(if ($lvl -eq 2) { "Drive $env:SystemDrive is nearly full" } else { "Drive $env:SystemDrive is getting full" })
            Send-Toast $title $msg
            Send-Alert 'disk' $title $msg
        } elseif ($was -gt 0 -and $lvl -eq 0) { Write-Log ("DISK: {0} has {1:N0} GB free again." -f $env:SystemDrive, $freeGB) }
        if ($lvl -ne $was) { Set-StateValue 'diskLevel' $lvl }
    }
} catch { Write-Log "disk space check failed: $($_.Exception.Message)" }

# CPU used by the gateway and everything else since the last run, to explain a freeze with, and to compare
# upgrades fairly. Also while the gateway is down or starting.
$load = $null; $gwPid = Get-GatewayPid
try {
    Initialize-Native
    $procs = [OCWatch.Native]::Processes(); $at = Get-Date
    if ($procs.Count) {
        $ct = [OCWatch.Native]::CoreTimes()
        $load = Compare-CpuSnapshot (Read-CpuSnapshot) $procs $at $gwPid ([Environment]::ProcessorCount) $ct
        Save-CpuSnapshot $procs $at $ct
        if ($load) { Add-LoadHistory ($load.Busy - $(if ($load.Gateway) { 100 * $load.Gateway.Cpu / ($load.Sec * [Environment]::ProcessorCount) } else { 0 })) $now }
        # One that was switched just now ran without it until now.
        if ($load -and $load.Gateway) { $sp = [OCWatch.Native]::GetSpeed($gwPid); $load.Gateway | Add-Member -NotePropertyName FullSpeed -NotePropertyValue ($sp -and $sp[3] -eq 1 -and "$($state.speedBefore)" -eq "$gwPid") -Force; Set-StateValue 'speedBefore' $(if ($sp -and $sp[3] -eq 1) { "$gwPid" } else { '' }) }
    }
} catch { Write-Log "CPU check failed: $($_.Exception.Message)" }

if ($up) {
    if ($state.lastKnownUp -eq $false) {
        Write-Log "RECOVERED: gateway responding again (was down since $($state.downSince))."
        Send-Toast 'OpenClaw gateway' 'Back up and responding normally.'
        # Only outages long enough to have sent a down alert get a "back up" message.
        if ($state.lastAlertSent) {
            $mins = try { ($now - [datetime]$state.downSince).TotalMinutes } catch { 0 }
            $why = if ($state.PSObject.Properties['downCause'] -and $state.downCause) { " It went down because $($state.downCause)" } else { '' }
            Send-Alert 'recovered' 'OpenClaw gateway is back up' (("Responding again after about {0:N0} min down." -f $mins) + $why)
        }
    }

    # Record OpenClaw version changes however they happened (this tool, npm by hand, OpenClaw's
    # own updater) -- the weekly report lists them.
    try {
        $pkgFile = "$env:APPDATA\npm\node_modules\openclaw\package.json"
        if (Test-Path $pkgFile) {
            $ver = "$((Get-Content $pkgFile -Raw | ConvertFrom-Json).version)"
            $known = if ($state.PSObject.Properties['installedVersion']) { "$($state.installedVersion)" } else { '' }
            if ($ver -and $ver -ne $known) {
                if ($known) { Write-Log "VERSION: OpenClaw $known -> $ver" }
                Set-StateValue 'installedVersion' $ver
            }
        }
    } catch {}
    # The same for the Node.js the gateway runs on: a Node update can change start-ups and freezes
    # as much as an OpenClaw one, and Upgrade Results shouldn't credit the wrong one.
    try {
        $nv = Get-GatewayNodeVersion
        $known = if ($state.PSObject.Properties['nodeVersion']) { "$($state.nodeVersion)" } else { '' }
        if ($nv -and $nv -ne $known) {
            if ($known) { Write-Log "NODE: Node $known -> $nv" }
            Set-StateValue 'nodeVersion' $nv
        }
    } catch {}

    # Early warning: the gateway answers, but its main thread is frozen a large share of the time.
    # One notice per episode; an episode ends after 30 minutes without heavy stalling.
    $heavy = $false; $st = $null
    try {
        $st = Get-StallStats 10
        Add-StallHistory $st.Last5Sec
        Set-StateValue 'stallSec10' ([math]::Round($st.TotalSec))
        # Why, while the evidence is fresh. The warning below may come a run later, so it's remembered.
        if ($FreezeSec -gt 0 -and $st.Last5Sec -ge $FreezeSec -and $load) {
            $mem = [OCWatch.Native]::MemoryGB()
            $why = Get-FreezeCause $st.Last5Sec $load $mem[0] $mem[1] $st.Hot $now
            if ($why) {
                Add-FreezeRecord $why $st.Last5Sec $load $mem[0] $now
                Set-StateValue 'freezeCause' ($why.Text + $(if ($why.Code -eq 'slowcores') { ' Full speed for the gateway fixes this: turn it on in the upgrade tool, Uptime history > What Froze It.' }))
                Set-StateValue 'freezeCauseAt' $now.ToString('o')
            }
        }
        $heavy = ($StallWarnSec -gt 0 -and ($st.TotalSec -ge $StallWarnSec -or $st.LongestSec -ge 60))
        # Consecutive heavy runs (5 min apart) -- what the pre-emptive restart goes by.
        $prevRuns = if ($state.PSObject.Properties['heavyRuns']) { [int]$state.heavyRuns } else { 0 }
        Set-StateValue 'heavyRuns' $(if ($heavy) { $prevRuns + 1 } else { 0 })
        $since = if ($state.PSObject.Properties['struggleSince']) { $state.struggleSince } else { $null }
        if ($StallWarnSec -gt 0 -and $heavy) {
            Set-StateValue 'lastStruggleAt' $now.ToString('o')
            if (-not $since) {
                Set-StateValue 'struggleSince' $now.ToString('o')
                $msg = "Gateway main thread frozen {0:N0} s of the last 10 min (longest {1:N0} s, {2} stalls). It still answers, but replies will be slow, and stretches like this have come before outages." -f $st.TotalSec, $st.LongestSec, $st.Count
                if ($state.PSObject.Properties['freezeCauseAt'] -and $state.freezeCauseAt -and ($now - [datetime]$state.freezeCauseAt).TotalMinutes -lt 12) {
                    $msg = "Frozen {0:N0} s of the last 10 min (longest {1:N0} s). {2}" -f $st.TotalSec, $st.LongestSec, $state.freezeCause
                }
                # A gateway's first ~45 minutes stall heavily anyway (plugin loading; 2026-12-17 07:10-08:10),
                # so an episode then is logged but not announced.
                $ageMin = $null
                try { $lh = Get-LockHolder; if ($lh.State -eq 'gateway' -and $lh.Started) { $ageMin = ($now - $lh.Started).TotalMinutes } } catch {}
                if ($null -ne $ageMin -and $ageMin -lt 45) {
                    Write-Log ("STRUGGLING: $msg (gateway started {0:N0} min ago -- start-up stalls, no notification)" -f $ageMin)
                } else {
                    Write-Log "STRUGGLING: $msg"
                    Send-Toast 'OpenClaw gateway is struggling' $msg
                    Send-Alert 'struggling' 'OpenClaw gateway is struggling' $msg
                }
            }
        } elseif ($since) {
            $last = try { [datetime]$state.lastStruggleAt } catch { $null }
            if (-not $last -or ($now - $last).TotalMinutes -ge 30) {
                Write-Log ("STRUGGLING ENDED: calm for 30 min (started {0})." -f $since)
                Set-StateValue 'struggleSince' $null
            }
        }
    } catch { Write-Log "stall check failed: $($_.Exception.Message)" }
    try { Update-LogDigest } catch { Write-Log "log digest failed: $($_.Exception.Message)" }
    $state.lastKnownUp = $true
    Set-StateValue 'answered' $gwPid
    $state.downSince = $null
    $state.lastRestartAttempt = $null
    $state.lastAlertSent = $null
    foreach ($k in 'downCause', 'downCauseCode', 'autoFixed') { Set-StateValue $k $null }
    Set-StateValue 'staleLockPid' 0

    # Pre-emptive restart (opt-in): a gateway that has been struggling for $preempt minutes in a row
    # has usually gone on to hang or die (2026-12-16 11:14), and then it's down for 15+ minutes
    # before the stuck-gateway restart even starts. Restarting it first trades that for one start.
    # Never within 45 min of the gateway starting (start-up itself stalls for minutes), at most
    # once every 6 hours.
    $preempt = Get-PreemptAfterMin
    if ($preempt -gt 0 -and $heavy -and ([int]$state.heavyRuns * 5) -ge $preempt) {
        try {
            $lastPre = $null
            if ($state.PSObject.Properties['lastPreemptAt'] -and $state.lastPreemptAt) { try { $lastPre = [datetime]$state.lastPreemptAt } catch {} }
            $h = Get-LockHolder
            $aliveMin = if ($h.Started) { ($now - $h.Started).TotalMinutes } else { 0 }
            if ($lastPre -and ($now - $lastPre).TotalHours -lt 6) {
                if ([int]$state.heavyRuns * 5 -eq $preempt) { Write-Log ("PREEMPT skipped: struggling {0} min, but the last pre-emptive restart was at {1:HH:mm}." -f ([int]$state.heavyRuns * 5), $lastPre) }
            } elseif ($h.State -ne 'gateway' -or $aliveMin -lt 45) {
                Write-Log ("PREEMPT skipped: struggling {0} min, but the gateway {1}." -f ([int]$state.heavyRuns * 5), $(if ($h.State -ne 'gateway') { "lock isn't held by a gateway ($($h.State))" } else { "started only {0:N0} min ago" -f $aliveMin }))
            } else {
                $snap = New-GatewaySnapshot "before pre-emptive restart of struggling gateway PID $($h.Pid)" $true
                $null = & taskkill.exe /T /F /PID $h.TopPid 2>&1
                if ($h.TopPid -ne $h.Pid) { try { Stop-Process -Id $h.Pid -Force -ErrorAction Stop } catch {} }
                Start-Sleep -Seconds 2
                if (Get-Process -Id $h.Pid -ErrorAction SilentlyContinue) {
                    Write-Log ("PREEMPT FAILED: couldn't stop {0}. Snapshot: {1}" -f $h.Text, $snap)
                } else {
                    $msg = "The gateway had been struggling for {0} min (frozen {1:N0} s of the last 10 min), so the watchdog restarted it before it fell over." -f ([int]$state.heavyRuns * 5), $st.TotalSec
                    Write-Log ("PREEMPT: stopped {0} -- struggling {1} min, frozen {2:N0} s of the last 10 min, running {3:N0} min. Snapshot: {4}" -f $h.Text, ([int]$state.heavyRuns * 5), $st.TotalSec, $aliveMin, $snap)
                    try {
                        if ((Get-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop).State -eq 'Running') { Stop-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop }
                    } catch { Write-Log "stop gateway task failed: $($_.Exception.Message)" }
                    try { Start-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop; Update-GatewaySpeed 20 $h.Pid } catch { Write-Log "restart invocation failed: $($_.Exception.Message)" }
                    Send-Toast 'OpenClaw gateway restarted early' $msg
                    Send-Alert 'autofix' 'OpenClaw gateway restarted early (struggling)' "$msg It'll be offline while it starts."
                    Set-StateValue 'lastPreemptAt' $now.ToString('o')
                    Set-StateValue 'heavyRuns' 0
                    Set-StateValue 'struggleSince' $null
                    # The next runs will see it down: count this as the restart attempt so the normal
                    # down path doesn't start it a second time while it's still coming up.
                    $state.lastRestartAttempt = $now.ToString('o')
                }
            }
        } catch { Write-Log "pre-emptive restart failed: $($_.Exception.Message)" }
    }

    # Upgrade results: $ImpactAfterDays days after an OpenClaw or Node.js change, say whether things
    # got better or worse (Get-DueImpact picks which one is due). Checked every 6 hours.
    if ($ImpactAfterDays -gt 0) {
        $lastImp = $null
        if ($state.PSObject.Properties['lastImpactCheck'] -and $state.lastImpactCheck) { try { $lastImp = [datetime]$state.lastImpactCheck } catch {} }
        if (-not $lastImp -or ($now - $lastImp).TotalHours -ge 6) {
            Set-StateValue 'lastImpactCheck' $now.ToString('o')
            try {
                $evs = Get-UpgradeEvents
                $doneKey = if ($state.PSObject.Properties['impactNotified']) { "$($state.impactNotified)" } else { '' }
                $due = Get-DueImpact $evs $ImpactAfterDays $doneKey $now
                if ($due -ge 0) {
                    $r = @(Get-UpgradeImpact -Only $due)[-1]
                    Set-StateValue 'impactNotified' $evs[$due].Key
                    Write-Log "IMPACT: $($r.Summary)"
                    if ($r.Verdict -ne 'not enough data yet') {
                        $title = "$($r.Name): $($r.Verdict) after $($r.After.Days) days"
                        Send-Toast $title $r.Detail
                        Send-Alert 'impact' $title $r.Summary
                    }
                }
            } catch { Write-Log "upgrade results check failed: $($_.Exception.Message)" }
        }
    }

    # New OpenClaw release check, at most every 12 hours, only while the gateway is healthy.
    $lastCheck = $null
    if ($state.PSObject.Properties['lastVersionCheck'] -and $state.lastVersionCheck) { try { $lastCheck = [datetime]$state.lastVersionCheck } catch {} }
    if (-not $lastCheck -or ($now - $lastCheck).TotalHours -ge 12) {
        Set-StateValue 'lastVersionCheck' $now.ToString('o')
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $line = Get-ReleaseLine; $latest = "$((Invoke-RestMethod -Uri "https://registry.npmjs.org/openclaw/$line" -TimeoutSec 15).version)"
            if ($latest) { Set-StateValue 'latestVersion' $latest }
            $pkg = "$env:APPDATA\npm\node_modules\openclaw\package.json"
            $installed = if (Test-Path $pkg) { "$((Get-Content $pkg -Raw | ConvertFrom-Json).version)" } else { $null }
            $notified = if ($state.PSObject.Properties['lastNotifiedVersion']) { $state.lastNotifiedVersion } else { $null }
            if ($latest -and $installed -and $latest -ne $installed -and $latest -ne $notified -and
                ([version]($latest -replace '[^\d.].*$', '')) -gt ([version]($installed -replace '[^\d.].*$', ''))) {
                Write-Log "UPDATE: OpenClaw $latest is available (installed: $installed$(if ($line -ne 'latest') { ", going with $line" }))."
                Send-Toast 'OpenClaw update available' "Version $latest is out (you have $installed). Open the upgrade tool to see what's new and install it."
                Send-Alert 'upgrades' "OpenClaw $latest is out" "You have $installed."
                Set-StateValue 'lastNotifiedVersion' $latest
            }
        } catch {
            Write-Log "version check failed: $($_.Exception.Message)"
        }
    }

    if ($SecurityEveryHours -gt 0) { try { Update-Security $now } catch { Write-Log "security check failed: $($_.Exception.Message)" } }

    # Watched OpenClaw issues, every 6 hours while the gateway is up.
    try {
        Initialize-IssueFile
        $iw = Get-Content $issuesFile -Raw | ConvertFrom-Json
        $lastIss = $null
        if ($iw -and $iw.PSObject.Properties['lastCheck'] -and $iw.lastCheck) { try { $lastIss = [datetime]$iw.lastCheck } catch {} }
        if ($iw -and @($iw.issues).Count -and (-not $lastIss -or ($now - $lastIss).TotalHours -ge 6)) {
            foreach ($ev in @(Update-WatchedIssues)) {
                Write-Log "ISSUE: #$($ev.Number) $($ev.Text)"
                Send-Toast $ev.Title ($ev.Text -replace '\s*\("[^"]*"\)', '')
                Send-Alert 'issues' $ev.Title "$($ev.Text)`n$($ev.Url)"
            }
        }
    } catch { Write-Log "watched issues check failed: $($_.Exception.Message)" }

    # Not while it's struggling: then the question itself takes too long, and it's asked again later.
    if ($ChannelEveryMin -lt 0) { $ChannelEveryMin = $(if ((Get-WatchdogPref 'checkChannels') -eq $false) { 0 } else { 30 }) }
    if ($ChannelEveryMin -gt 0 -and -not $heavy) { try { Update-Channels $now } catch { Write-Log "channel check failed: $($_.Exception.Message)" } }
    if ($JobEveryMin -lt 0) { $JobEveryMin = $(if ((Get-WatchdogPref 'checkChannels') -eq $false) { 0 } else { 120 }) }
    if ($JobEveryMin -gt 0 -and -not $heavy) { try { Update-Jobs $now } catch { Write-Log "scheduled jobs check failed: $($_.Exception.Message)" } }

    # Backups: report what the last one did, then start one if it's due -- but not while the gateway
    # is struggling, when it would only make things worse.
    try {
        $bc = $null; $bs = $null
        if (Test-Path -LiteralPath $backupConfigFile) { $bc = Get-Content -LiteralPath $backupConfigFile -Raw | ConvertFrom-Json }
        if ($bc -and $bc.enabled) {
            if (Test-Path -LiteralPath $backupStatusFile) { $bs = Get-Content -LiteralPath $backupStatusFile -Raw | ConvertFrom-Json }
            $get = { param($o, $n) if ($o -and $o.PSObject.Properties[$n]) { $o.$n } else { $null } }
            $here = Test-Path -LiteralPath $backupScript
            $okAt = & $get $bs 'lastOk'
            # Not an ISO date: pwsh would read that back as a date object, which never matches.
            $okKey = $(if ($okAt) { ([datetime]$okAt).ToString('yyyyMMdd-HHmmss') } else { '' })
            if ($okKey -and $okKey -ne "$(& $get $state 'backupLogged')") {
                Write-Log ("BACKUP: OpenClaw backed up ({0:N0} MB, {1})." -f ([double](& $get $bs 'lastBytes') / 1MB), $(if ((& $get $bs 'copyOk') -eq $true) { 'second copy made' } elseif ((& $get $bs 'copyOk') -eq $false) { 'second copy failed' } else { 'no second copy set up' }))
                Set-StateValue 'backupLogged' $okKey
            }
            $since = $(if ($okAt) { " The last good backup is from $(([datetime]$okAt).ToString('MMM d'))." } else { ' There is no good backup from this schedule yet.' })
            $err = $(if (-not $here) { "openclaw-backup.ps1 isn't next to the watchdog, so no backups are made. Run the upgrade tool's installer again." } else { "$(& $get $bs 'error')" })
            foreach ($n in @(@('backupFailNotified', $err, 'OpenClaw backup failed', "$err.$since"),
                             @('backupCopyNotified', $(if ((& $get $bs 'copyOk') -eq $false) { "$(& $get $bs 'copyError')" } else { '' }), 'OpenClaw backup: no second copy', "The backup was made, but copying it failed: $(& $get $bs 'copyError'). It's tried again with the next backup."))) {
                if ($n[1] -and -not (& $get $state $n[0])) {
                    Write-Log "BACKUP: $($n[2]): $($n[1])"
                    Send-Toast $n[2] ($n[3] -replace '\.\.', '.')
                    Send-Alert 'backup' $n[2] ($n[3] -replace '\.\.', '.')
                    Set-StateValue $n[0] $true
                } elseif (-not $n[1] -and (& $get $state $n[0])) { Set-StateValue $n[0] $false }
            }
            if ($here -and -not $heavy -and (Test-BackupDue $bc $bs $now)) {
                # Same PowerShell as this one: Windows PowerShell started from pwsh can't load its modules.
                $psi = New-Object System.Diagnostics.ProcessStartInfo (Get-Process -Id $PID).Path, "-NoProfile -ExecutionPolicy Bypass -File `"$backupScript`""
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $bp = [System.Diagnostics.Process]::Start($psi)
                try { $bp.PriorityClass = 'BelowNormal' } catch {}
                Write-Log "BACKUP: started the scheduled backup."
            }
        }
    } catch { Write-Log "backup check failed: $($_.Exception.Message)" }
    Set-StateValue 'noGatewayYet' $false
} elseif (Test-NoGatewayYet) {
    if (-not ($state.PSObject.Properties['noGatewayYet'] -and $state.noGatewayYet)) {
        Write-Log "WAITING: OpenClaw isn't set up on this PC yet, so there's no gateway to watch. The upgrade tool can install it."
        Set-StateValue 'noGatewayYet' $true
    }
} else {
    Set-StateValue 'noGatewayYet' $false
    $firstFailure = ($state.lastKnownUp -ne $false -or -not $state.downSince)
    if ($firstFailure) {
        $state.downSince = $now.ToString('o')
    }
    Set-StateValue 'heavyRuns' 0
    $downSince = [datetime]$state.downSince
    $downMin = ($now - $downSince).TotalMinutes

    $lh = $null
    $holder = try { $lh = Get-LockHolder; $lh.Text } catch { "unknown: $($_.Exception.Message)" }
    if (-not $lh) { $lh = [pscustomobject]@{ State = 'unknown'; Pid = 0 } }
    Write-Log ("DOWN: gateway unreachable at {0}, down for {1:N1} min. Lock: {2}" -f $gatewayUrl, $downMin, $holder)
    # Why it's down, in plain words: logged when it changes, and put in the alerts.
    $cause = $null
    try { $cause = Get-DownCause $lh } catch { Write-Log "cause check failed: $($_.Exception.Message)" }
    if ($firstFailure) { foreach ($k in 'downCause', 'downCauseCode', 'autoFixed') { Set-StateValue $k $null } }
    if ($cause) {
        $prevCode = if ($state.PSObject.Properties['downCauseCode']) { "$($state.downCauseCode)" } else { '' }
        if ($cause.Code -ne $prevCode) { Write-Log "CAUSE ($($cause.Code)): $($cause.Text)" }
        Set-StateValue 'downCauseCode' $cause.Code
        if (-not ($state.PSObject.Properties['downCause'] -and $state.downCause)) { Set-StateValue 'downCause' $cause.Text }
    }
    if ($firstFailure) {
        try {
            $snap = New-GatewaySnapshot 'first failed probe of this outage (watchdog)' $false
            if ($snap) { Write-Log "snapshot saved: $snap" }
        } catch { Write-Log "snapshot failed: $($_.Exception.Message)" }
    }

    if ($downMin -ge $alertAfterMin -and -not $state.lastAlertSent) {
        Write-Log "Sending down-alert toast."
        if ($cause) {
            Send-Toast 'OpenClaw gateway DOWN' ("Down {0:N0}+ min: {1}" -f $downMin, $cause.Text)
            Send-Alert 'down' 'OpenClaw gateway is DOWN' ("Unreachable for {0:N0}+ min. Cause: {1}{2}" -f $downMin, $cause.Text, $(if ($cause.Hint) { " $($cause.Hint)" } else { " The watchdog restarts it at $restartAfterMin min." }))
        } else {
            Send-Toast 'OpenClaw gateway DOWN' ("Unreachable for {0:N0}+ min. Watchdog will attempt an automatic restart shortly." -f $downMin)
            Send-Alert 'down' 'OpenClaw gateway is DOWN' ("Unreachable for {0:N0}+ min. The watchdog restarts it at {1} min. Lock: {2}" -f $downMin, $restartAfterMin, $holder)
        }
        $state.lastAlertSent = $now.ToString('o')
    }

    $canRestart = $true
    if ($state.lastRestartAttempt) {
        $sinceLastRestart = ($now - [datetime]$state.lastRestartAttempt).TotalMinutes
        if ($sinceLastRestart -lt $restartCooldownMin) { $canRestart = $false }
    }

    # Safe automatic fixes, once per outage, once the gateway has been down long enough to restart:
    # - the gateway's task was turned off (doctor --fix has left it that way), so nothing can start it;
    # - a lock left by a process that's gone, seen with the same PID on two checks in a row.
    if ($AutoFix -and $cause -and $downMin -ge $restartAfterMin) {
        $done = if ($state.PSObject.Properties['autoFixed'] -and $state.autoFixed) { "$($state.autoFixed)" } else { '' }
        if ($cause.Code -eq 'task-disabled' -and $done -notmatch 'task') {
            Set-StateValue 'autoFixed' "$done task"
            try {
                Enable-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop | Out-Null
                Write-Log "AUTOFIX: turned the '$GatewayTaskName' task back on -- it was off, so nothing could start the gateway."
                Send-Toast 'OpenClaw gateway task turned back on' "It was turned off, so nothing could start the gateway. Starting it now."
                Send-Alert 'autofix' 'OpenClaw gateway task turned back on' "The gateway's scheduled task was turned off, so nothing could start the gateway. The watchdog turned it back on and is starting it."
                $canRestart = $true
            } catch {
                Write-Log "AUTOFIX FAILED: couldn't turn the '$GatewayTaskName' task back on: $($_.Exception.Message)"
                Send-Toast 'OpenClaw gateway task is off' "The watchdog couldn't turn it back on. Open the upgrade tool > Diagnose & Fix."
                Send-Alert 'autofix' 'OpenClaw gateway task is off' "The gateway's scheduled task is turned off and the watchdog couldn't turn it back on ($($_.Exception.Message)). Open the upgrade tool > Diagnose & Fix, or turn it on in Task Scheduler as an administrator."
            }
        } elseif ($cause.Code -eq 'stale-lock' -and $done -notmatch 'lock' -and $lh.Pid -and
                  $state.PSObject.Properties['staleLockPid'] -and [int]$state.staleLockPid -eq [int]$lh.Pid) {
            Set-StateValue 'autoFixed' "$done lock"
            try {
                $again = Get-LockHolder
                if ($again.State -eq 'stale' -and [int]$again.Pid -eq [int]$lh.Pid) {
                    $snap = New-GatewaySnapshot "before removing a stale gateway lock (PID $($lh.Pid))" $true
                    Remove-Item -LiteralPath $lockPath -Force -ErrorAction Stop
                    Write-Log ("AUTOFIX: removed a stale gateway lock (PID {0} {2}). Snapshot: {1}" -f $lh.Pid, $snap, $(if ($again.NowIs) { "is $($again.NowIs) now" } else { 'is gone' }))
                    Send-Alert 'autofix' 'OpenClaw gateway lock cleared' "A gateway lock was left behind by a process that's gone (PID $($lh.Pid)). The watchdog removed it and is starting the gateway."
                    $canRestart = $true
                }
            } catch { Write-Log "AUTOFIX FAILED: couldn't remove the stale gateway lock: $($_.Exception.Message)" }
        }
    }
    Set-StateValue 'staleLockPid' $(if ($cause -and $cause.Code -eq 'stale-lock') { [int]$lh.Pid } else { 0 })

    # Auto-unblock (real incidents 2026-12-11, twice): with the gateway down, OpenClaw commands
    # run OpenClaw themselves and take its state lock, and every restart then waits behind them.
    # Only ever stops a confirmed non-gateway OpenClaw command, never one whose command line
    # can't be read, and only after it has held on for $UnblockAfterMin minutes.
    if ($UnblockAfterMin -gt 0 -and $downMin -ge $restartAfterMin) {
        try {
            $h = Get-LockHolder
            $heldMin = if ($h.Started) { ($now - $h.Started).TotalMinutes } else { 0 }
            if ($h.State -eq 'blocker' -and $h.Kind -and $heldMin -ge $UnblockAfterMin) {
                $snap = New-GatewaySnapshot "before auto-unblock of openclaw $($h.Kind) PID $($h.Pid)" $true
                $null = & taskkill.exe /T /F /PID $h.TopPid 2>&1
                if ($h.TopPid -ne $h.Pid) { try { Stop-Process -Id $h.Pid -Force -ErrorAction Stop } catch {} }
                Start-Sleep -Seconds 1
                if (Get-Process -Id $h.Pid -ErrorAction SilentlyContinue) {
                    Write-Log ("UNBLOCK FAILED: couldn't stop {0} (held the lock {1:N0} min). Snapshot: {2}" -f $h.Text, $heldMin, $snap)
                } else {
                    Write-Log ("UNBLOCK: stopped {0} -- it held the gateway lock for {1:N0} min. Snapshot: {2}" -f $h.Text, $heldMin, $snap)
                    Send-Toast 'OpenClaw gateway unblocked' ("Stopped openclaw {0} (PID {1}), which had kept the gateway from starting for {2:N0} min." -f $h.Kind, $h.Pid, $heldMin)
                    Send-Alert 'autofix' 'OpenClaw gateway unblocked' ("Stopped openclaw {0} (PID {1}), which had kept the gateway from starting for {2:N0} min. Restarting the gateway now." -f $h.Kind, $h.Pid, $heldMin)
                    $canRestart = $true   # the last restart attempt was waiting on that lock
                }
            } elseif ($h.State -eq 'blocker' -and -not $h.Kind) {
                Write-Log "Lock holder PID $($h.Pid) not stopped: its command line can't be read (elevated?), so it can't be confirmed as an OpenClaw command."
            }
        } catch { Write-Log "auto-unblock failed: $($_.Exception.Message)" }
    }

    # Stuck gateway (real incident 2026-12-15): after an upgrade the gateway process sat in
    # startupPhase "starting" for ~30 min with its main thread stalled, never listening. The
    # restart at 8 min did nothing -- the task's gateway was still alive -- so the outage lasted
    # until the process died on its own. Restart only a process that has been alive at least
    # $StuckAfterMin minutes, so a freshly (re)started gateway always gets that long to come up.
    if ($StuckAfterMin -gt 0 -and $downMin -ge $StuckAfterMin) {
        try {
            $h = Get-LockHolder
            $aliveMin = if ($h.Started) { ($now - $h.Started).TotalMinutes } else { 0 }
            if ($h.State -eq 'gateway' -and $aliveMin -ge $StuckAfterMin) {
                $snap = New-GatewaySnapshot "before restarting stuck gateway PID $($h.Pid)" $true
                $null = & taskkill.exe /T /F /PID $h.TopPid 2>&1
                if ($h.TopPid -ne $h.Pid) { try { Stop-Process -Id $h.Pid -Force -ErrorAction Stop } catch {} }
                Start-Sleep -Seconds 2
                if (Get-Process -Id $h.Pid -ErrorAction SilentlyContinue) {
                    Write-Log ("STUCK RESTART FAILED: couldn't stop {0}. Snapshot: {1}" -f $h.Text, $snap)
                } else {
                    Write-Log ("STUCK: stopped {0} -- alive {1:N0} min, gateway unreachable {2:N0} min. Snapshot: {3}" -f $h.Text, $aliveMin, $downMin, $snap)
                    Send-Toast 'OpenClaw gateway restarted' ("The gateway process (PID {0}) was stuck and hadn't answered for {1:N0} min, so the watchdog restarted it." -f $h.Pid, $downMin)
                    Send-Alert 'autofix' 'OpenClaw gateway was stuck -- restarted' ("The gateway process (PID {0}) hadn't answered for {1:N0} min{2}, so the watchdog stopped it and is starting it again." -f $h.Pid, $downMin, $(if ($h.Phase) { " (phase: $($h.Phase))" } else { '' }))
                    # If the gateway task still counts as running, a start request would be ignored.
                    try {
                        if ((Get-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop).State -eq 'Running') {
                            Stop-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop
                        }
                    } catch { Write-Log "stop gateway task failed: $($_.Exception.Message)" }
                    $canRestart = $true
                }
            }
        } catch { Write-Log "stuck-gateway check failed: $($_.Exception.Message)" }
    }

    if ($downMin -ge $restartAfterMin -and $canRestart) {
        Write-Log "Attempting automatic restart via '$GatewayTaskName' scheduled task (non-blocking)."
        Send-Toast 'OpenClaw gateway' 'Attempting automatic restart...'
        try {
            Start-ScheduledTask -TaskName $GatewayTaskName -ErrorAction Stop
            Update-GatewaySpeed 20
        } catch {
            Write-Log "restart invocation failed: $_"
        }
        $state.lastRestartAttempt = $now.ToString('o')
    }

    $state.lastKnownUp = $false
    # Not gone, only too busy to answer in time: asked again right away. Otherwise a moment like that counts as an
    # outage until the next run, five minutes or more.
    if ($firstFailure -and $AskAgainSec -gt 0 -and $cause -and $cause.Code -eq 'frozen' -and (Test-PortListening) -and (Test-Gateway $AskAgainSec)) {
        Write-Log "RECOVERED: gateway responding again (was down since $($state.downSince)). It was only too busy to answer."
        $state.lastKnownUp = $true; $state.downSince = $null; foreach ($k in 'downCause', 'downCauseCode', 'autoFixed') { Set-StateValue $k $null }
    }
    # Down only just now, or the PC has just started: a gateway that shows up in the next moments gets full
    # speed for its whole start-up, not from the next run on.
    if ($downMin -lt $alertAfterMin) { Update-GatewaySpeed 45 }
}

$state | ConvertTo-Json -Depth 5 | Set-Content -Path $stateFile

} finally {
    $mutex.ReleaseMutex()
}
