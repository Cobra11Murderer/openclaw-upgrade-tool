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
    Check 'back up: the cause is cleared' (-not (Read-Json $script:wdState).downCause); Stop-Server $s
    # A lock file that says "starting" for good, as OpenClaw 2026.12.20 writes it.
    $b = Start-Process $NodeExe -ArgumentList '-e', '"setTimeout(()=>{},90000)"' -PassThru -WindowStyle Hidden; [void]$script:procs.Add($b)
    Set-Content $lock "{`"pid`":$($b.Id),`"role`":`"gateway`",`"startupPhase`":`"starting`"}"; & $down 2; $r = Invoke-Watchdog $port $task
    Check 'a gateway that has never answered is still starting' ($r.Log -match "CAUSE \(starting\): .*PID $($b.Id)\) has been starting for") $r.Log
    & $down 2 @{ answered = $b.Id }; $r = Invoke-Watchdog $port $task
    Check 'one that has answered before is not, whatever its lock file says' ($r.Log -match "CAUSE \(frozen\): .*PID $($b.Id)\) still runs, but doesn't listen" -and $r.Log -notmatch 'starting') $r.Log
    $s = Start-Server $port; Set-WatchdogState; $r = Invoke-Watchdog $port $task; Check 'which gateway has answered is kept' ((Read-Json $script:wdState).answered -eq $b.Id) (Get-Content $script:wdState -Raw); Stop-Server $s; Stop-Server $b; Remove-Item $lock
    $s = Start-Server $port '' 'slow'; Set-WatchdogState; $r = Invoke-Watchdog $port $task '-SlowProbeSec 0'
    Check 'too busy to answer in time: asked again in the same run, and back up at once' ($r.Log -match '(?s)DOWN:.*CAUSE \(frozen\).*RECOVERED: .*only too busy' -and $r.Log -notmatch 'toast' -and (Read-Json $script:wdState).lastKnownUp -and -not (Read-Json $script:wdState).downSince) $r.Log; Stop-Server $s
    $s = Start-Server $port '' 'slow'; Set-WatchdogState; $r = Invoke-Watchdog $port $task '-SlowProbeSec 20'
    Check 'a slow answer on a busy PC: asked again, and no outage' ($r.Log -match 'SLOW: the gateway needed 1\d s and a second try' -and $r.Log -notmatch 'DOWN:' -and (Read-Json $script:wdState).lastKnownUp) $r.Log

    # The tool is here, and OpenClaw isn't yet.
    $port = 18958; Remove-Item $script:wdState, $lock, "$h\.openclaw\gateway.cmd" -ErrorAction SilentlyContinue; $r = Invoke-Watchdog $port
    Check "a PC without a gateway yet: no outage, no alert, and it says that it waits" ($r.Log -match 'WAITING: OpenClaw' -and $r.Log -notmatch 'DOWN|toast' -and -not $r.Posts -and -not (Read-Json $script:wdState).downSince) $r.Log
    $r = Invoke-Watchdog $port; Check '... once' (-not $r.Log -and -not $r.Posts) $r.Log
    $r = Invoke-Watchdog $port $task; Check 'as soon as there is a task for one, it is watched' ($r.Log -match 'DOWN: gateway unreachable' -and (Read-Json $script:wdState).downSince) $r.Log
    Remove-Item $script:wdState; Set-WatchdogState @{ installedVersion = '2026.12.16' }; $r = Invoke-Watchdog $port; Check 'a gateway that was here before and lost its task is an outage' ($r.Log -match 'DOWN: gateway unreachable' -and $r.Log -match 'CAUSE \(no-task\)') $r.Log
}
