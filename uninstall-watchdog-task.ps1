try {
    Unregister-ScheduledTask -TaskName "OpenClaw Gateway Watchdog" -Confirm:$false -ErrorAction Stop
} catch {
    # Fine if it was never installed, or already removed.
}
exit 0
