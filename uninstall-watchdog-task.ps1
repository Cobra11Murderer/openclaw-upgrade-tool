try {
    Unregister-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -Confirm:$false -ErrorAction Stop
} catch {
    # Fine if it was never installed, or already removed.
}
# "Start with Windows" logon task (Settings). It runs elevated, so removing it can need admin:
# ask once (UAC) only if it exists and the plain attempt was refused.
$tray = 'OpenClaw Upgrade Tool (tray)'
if (Get-ScheduledTask -TaskName $tray -ErrorAction SilentlyContinue) {
    try {
        Unregister-ScheduledTask -TaskName $tray -Confirm:$false -ErrorAction Stop
    } catch {
        try {
            Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-Command', "Unregister-ScheduledTask -TaskName '$tray' -Confirm:`$false")
        } catch {}
    }
}
exit 0
