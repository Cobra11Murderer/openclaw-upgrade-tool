param(
    [Parameter(Mandatory)] [string]$WatchdogVbsPath,
    [string]$GatewayTaskName = "OpenClaw Gateway"
)

try {
    $action   = New-ScheduledTaskAction -Execute "wscript.exe" -Argument ('"' + $WatchdogVbsPath + '"')
    $trigger1 = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    # At this user's logon. A plain -AtLogOn means "any user logs on", which only an administrator
    # may register -- and the installer runs unelevated, so that made every registration fail with
    # "Access is denied" (found in v1.15.0).
    $trigger2 = New-ScheduledTaskTrigger -AtLogOn -User ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    # Runs on battery too: Task Scheduler's default skips (and stops) tasks on battery, which on a
    # laptop means no watchdog whenever it's unplugged.
    $settings = New-ScheduledTaskSettingsSet -Hidden -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

    Register-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" `
        -Action $action -Trigger $trigger1, $trigger2 -Settings $settings -Force -ErrorAction Stop | Out-Null
    exit 0
} catch {
    # Non-fatal: the upgrade tool itself still works fine without the watchdog task.
    exit 1
}
