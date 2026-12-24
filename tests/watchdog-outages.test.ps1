# What the watchdog says and does while the gateway is down.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'outages'; Initialize-Watchdog; $port = 18941; $task = "OCUT gateway $PID"; New-TestTask $task
    [void](Start-Server 18942 $script:posts); Set-Webhook 18942
    $lock = "$h\.openclaw\tmp\openclaw\gateway.state.lock"; New-Item -ItemType Directory -Force (Split-Path $lock) | Out-Null
    $down = { param([double]$min, $more = @{}) $s = @{ lastKnownUp = $false; downSince = (Get-Date).AddMinutes(-$min).ToString('o') }; foreach ($k in $more.Keys) { $s[$k] = $more[$k] }; Set-WatchdogState $s }

    & $down 6; $r = Invoke-Watchdog $port
    Check 'task missing: says so' ($r.Log -match 'CAUSE \(no-task\)'); Check 'task missing: alert has the cause' ($r.Posts -match 'is DOWN' -and $r.Posts -match 'scheduled task is missing')
    Disable-ScheduledTask -TaskName $task | Out-Null; & $down 9; $r = Invoke-Watchdog $port $task
    Check 'task turned off: turned back on' ($r.Log -match 'CAUSE \(task-disabled\)' -and $r.Log -match 'AUTOFIX: turned' -and (Get-ScheduledTask -TaskName $task).Settings.Enabled)
    Disable-ScheduledTask -TaskName $task | Out-Null; Update-WatchdogState @{ downSince = (Get-Date).AddMinutes(-14).ToString('o') }; $r = Invoke-Watchdog $port $task
    # Not its State: that can still say Running, from the start just before.
    Check 'but only once per outage' (-not (Get-ScheduledTask -TaskName $task).Settings.Enabled); Enable-ScheduledTask -TaskName $task | Out-Null
    Set-Content $lock '{"pid":999999,"role":"gateway","startupPhase":"starting"}'; & $down 6; $r = Invoke-Watchdog $port $task
    Check 'stale lock: noted first' ($r.Log -match 'CAUSE \(stale-lock\)' -and (Test-Path $lock))
    Update-WatchdogState @{ downSince = (Get-Date).AddMinutes(-9).ToString('o') }; $r = Invoke-Watchdog $port $task
    Check 'stale lock: removed on the next run' ($r.Log -match 'AUTOFIX: removed a stale gateway lock' -and -not (Test-Path $lock))
    $b = Start-Process $NodeExe -ArgumentList '-e', '"setTimeout(()=>{},90000)"' -PassThru -WindowStyle Hidden; [void]$script:procs.Add($b)
    Set-Content $lock "{`"pid`":$($b.Id),`"role`":`"cli`"}"; & $down 6; $r = Invoke-Watchdog $port $task
    Check 'another program holds the lock: named' ($r.Log -match "CAUSE \(blocked\): .*PID $($b.Id)"); Stop-Server $b; Remove-Item $lock
    $s = Start-Server $port '' 'silent'; & $down 6; $r = Invoke-Watchdog $port $task
    Check 'something listens but never answers: said' ($r.Log -match 'CAUSE \((frozen|port-taken)\)') $r.Log; Stop-Server $s
    $s = Start-Server $port; & $down 12 @{ lastAlertSent = (Get-Date).AddMinutes(-7).ToString('o'); downCause = 'no gateway process is running.'; downCauseCode = 'not-running' }; $r = Invoke-Watchdog $port $task
    Check 'back up: the alert says why it was down' ($r.Log -match 'RECOVERED' -and $r.Posts -match 'It went down because no gateway process is running')
    Check 'back up: the cause is cleared' (-not (Read-Json $script:wdState).downCause)
}
