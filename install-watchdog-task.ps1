param(
    # Full path of gateway-watchdog.ps1.
    [Parameter(Mandatory)] [string]$WatchdogPath,
    [string]$GatewayTaskName = "OpenClaw Gateway"
)

try {
    # conhost --headless runs it with no window at all. Until v1.17.1 a VBScript launcher did that, but
    # Windows is phasing VBScript out, and on 2026-12-22 it hung for 5 minutes before starting anything.
    # Same action as Update-WatchdogTaskAction in upgrade-gui.ps1 -- keep the two in step.
    $sys = "$env:SystemRoot\System32"
    $action   = New-ScheduledTaskAction -Execute "$sys\conhost.exe" `
        -Argument "--headless `"$sys\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$WatchdogPath`""
    $trigger1 = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    # At this user's logon. A plain -AtLogOn means "any user logs on", which only an administrator
    # may register -- and the installer runs unelevated, so that made every registration fail with
    # "Access is denied" (found in v1.15.0).
    $trigger2 = New-ScheduledTaskTrigger -AtLogOn -User ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    # A run takes seconds. While one hangs, Task Scheduler skips the next ones, and its default limit is
    # 3 days; the watchdog itself ends what's left of a hung run (see its mutex).
    # Runs on battery too: Task Scheduler's default skips (and stops) tasks on battery, which on a
    # laptop means no watchdog whenever it's unplugged.
    $settings = New-ScheduledTaskSettingsSet -Hidden -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    Register-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" `
        -Action $action -Trigger $trigger1, $trigger2 -Settings $settings -Force -ErrorAction Stop | Out-Null
    exit 0
} catch {
    # Non-fatal: the upgrade tool itself still works fine without the watchdog task.
    exit 1
}
