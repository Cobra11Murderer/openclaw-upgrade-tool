param(
    [Parameter(Mandatory)] [string]$WatchdogVbsPath,
    [string]$GatewayTaskName = "OpenClaw Gateway"
)

try {
    $action   = New-ScheduledTaskAction -Execute "wscript.exe" -Argument ('"' + $WatchdogVbsPath + '"')
    $trigger1 = New-ScheduledTaskTrigger -Once -At (Get-Date) `
        -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    $trigger2 = New-ScheduledTaskTrigger -AtLogOn
    $settings = New-ScheduledTaskSettingsSet -Hidden -MultipleInstances IgnoreNew -StartWhenAvailable

    Register-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" `
        -Action $action -Trigger $trigger1, $trigger2 -Settings $settings -Force -ErrorAction Stop | Out-Null
    exit 0
} catch {
    # Non-fatal: the upgrade tool itself still works fine without the watchdog task.
    exit 1
}
