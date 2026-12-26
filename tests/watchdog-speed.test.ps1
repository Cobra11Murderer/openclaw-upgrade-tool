# Giving the gateway full speed, and keeping it.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Native
    $h = New-TestHome 'speed'; Initialize-Watchdog; Set-WatchdogState; $port = 18953; $task = "OCUT speed $PID"; New-FakeGateway $h $port $task
    $dir = "$h\.openclaw\tmp\openclaw"; New-Item -ItemType Directory -Force $dir | Out-Null; $prefs = "$h\.openclaw\upgrade-tool-watchdog.json"
    $prio = { param($id) $p = [OCWatch.Native]::GetSpeed($id); "{0:X} {1} {2} {3}" -f $p[0], $p[1], $p[2], $p[3] }; $normal = '20 2 5 1'; $low = '4000 1 2 0'
    $boot = { param($id) Stop-FakeGateway; for ($i = 0; $i -lt 50 -and (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 100 }
        Remove-Item "$h\gateway.pid" -ErrorAction SilentlyContinue; Start-ScheduledTask -TaskName $task
        for ($i = 0; $i -lt 900; $i++) { if ((Test-Path "$h\gateway.pid") -and (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) { break }; Start-Sleep -Milliseconds 200 }
        $id = [int](Get-Content "$h\gateway.pid"); Set-Content "$dir\gateway.state.lock" "{`"pid`":$id,`"role`":`"gateway`"}"; $id }
    $set = { param($n, $t = $task) $o = & $ThisHost -NoProfile -ExecutionPolicy Bypass -File $script:wd -SetSpeed $n -GatewayTaskName $t; try { $o | ConvertFrom-Json } catch { [pscustomobject]@{ ok = $false; did = @(); failed = @("$o") } } }
    $taskPrio = { [int](Get-ScheduledTask -TaskName $task).Settings.Priority }

    $gw = & $boot; Check 'Task Scheduler starts it with low CPU, disk and memory priority' ((& $prio $gw) -eq $low -and (& $taskPrio) -eq 7) (& $prio $gw)
    $r = Invoke-Watchdog $port $task; Check 'left alone unless asked' ((& $prio $gw) -eq $low -and $r.Log -notmatch 'SPEED') $r.Log
    Save-Json @{ preemptRestart = $true; preemptAfterMin = 25; lowDiskGB = 0 } $prefs
    $sd = { $s = New-Object -ComObject Schedule.Service; $s.Connect(); $x = $s.GetFolder('\').GetTask($task); "$($x.GetSecurityDescriptor(5)) $($x.Definition.Principal.LogonType) $($x.Definition.Principal.RunLevel) $($x.Definition.Triggers.Count) $($x.Definition.Actions.Count)" }; $sd0 = & $sd
    $r = & $set Full; Check 'changes the running gateway' ($r.ok -and (& $prio $gw) -eq $normal) "$(& $prio $gw) $($r.failed)"; Check 'and its task' ((& $taskPrio) -eq 4) "$(& $taskPrio)"
    Check 'the rest of the task stays as it was, permissions too' ((& $sd) -eq $sd0) "$sd0 / $(& $sd)"
    Check 'the same gateway, not a restarted one' ((Get-Process -Id $gw).Id -eq [int](Get-Content "$h\gateway.pid"))
    $c = Read-Json $prefs; Check 'remembered, next to the other settings' ($c.fullSpeed -eq $true -and $c.preemptAfterMin -eq 25 -and $c.preemptRestart -eq $true)
    Check 'logged as a change to measure' ((Get-Content $script:wdLog -Raw) -match 'SPEED: gateway background -> full')
    $r = & $set Full; Check 'nothing left to do the second time' ($r.ok -and @($r.did).Count -eq 0) "$($r.did)"
    $gw = & $boot; Check 'the next start has the priority from the beginning' ((& $prio $gw) -eq '20 2 5 0') (& $prio $gw)
    $r = Invoke-Watchdog $port $task; Check 'and the rest from the next run on' ((& $prio $gw) -eq $normal -and $r.Log -match 'SPEED kept at full') "$(& $prio $gw) $($r.Log)"

    $t = Get-ScheduledTask -TaskName $task; $t.Settings.Priority = 7; Set-ScheduledTask -InputObject $t | Out-Null; $gw = & $boot
    $r = Invoke-Watchdog $port $task; Check 'put back to low by something else: kept at full' ((& $prio $gw) -eq $normal -and (& $taskPrio) -eq 4 -and $r.Log -match 'SPEED kept at full') "$(& $prio $gw) $($r.Log)"
    $r = Invoke-Watchdog $port $task; Check 'and quiet after that' ($r.Log -notmatch 'SPEED') $r.Log

    $r = & $set Background; Check 'turned off: back to how it was' ($r.ok -and (& $prio $gw) -eq $low -and (& $taskPrio) -eq 7 -and (Read-Json $prefs).fullSpeed -eq $false) "$(& $prio $gw)"
    $r = Invoke-Watchdog $port $task; Check 'and it stays off' ((& $prio $gw) -eq $low -and $r.Log -notmatch 'SPEED') $r.Log
    $r = & $set Full 'OCUT no such task'; Check 'task that cannot be changed (often it belongs to Administrators): says so, raises the running gateway' (-not $r.ok -and "$($r.failed)" -match "couldn't be changed" -and (& $prio $gw) -eq $normal) "$($r.failed)"
    $gw = & $boot; $r = Invoke-Watchdog $port 'OCUT no such task'; Check 'and the watchdog raises the next one' ((& $prio $gw) -eq $normal -and (Read-Json $prefs).fullSpeed -eq $true -and $r.Log -match "SPEED kept at full" -and $r.Log -match "couldn't be changed") "$(& $prio $gw) $($r.Log)"
    $gw = & $boot; $r = Invoke-Watchdog $port 'OCUT no such task'; Check 'saying only once that the task was refused' ((& $prio $gw) -eq $normal -and $r.Log -notmatch "couldn't be changed") $r.Log

    # What the gateway had started before gets the same; a priority a program chose itself stays.
    $js = "$h\parent.js"; Set-Content $js "const c=require('child_process'),o=require('os');const a=c.spawn('ping',['-n','60','127.0.0.1'],{stdio:'ignore'}),b=c.spawn('ping',['-n','60','127.0.0.1'],{stdio:'ignore'});o.setPriority(b.pid,19);require('fs').writeFileSync(process.argv[2],a.pid+' '+b.pid);setTimeout(()=>{},60000)"
    $q = Start-Process $NodeExe -ArgumentList "`"$js`"", "`"$h\kids.txt`"" -PassThru -WindowStyle Hidden; [void]$script:procs.Add($q)
    for ($i = 0; $i -lt 100 -and -not (Test-Path "$h\kids.txt"); $i++) { Start-Sleep -Milliseconds 100 }; Start-Sleep -Milliseconds 300; $k = (Get-Content "$h\kids.txt") -split ' ' | ForEach-Object { [int]$_ }
    $script:procs.AddRange(@($k | ForEach-Object { Get-Process -Id $_ })); foreach ($id in $q.Id, $k[0]) { [void][OCWatch.Native]::SetSpeed($id, 0x4000, 1, 2, 0) }
    Set-Content "$dir\gateway.state.lock" "{`"pid`":$($q.Id),`"role`":`"gateway`"}"; $r = & $set Full
    Check 'programs it had started get it too' ((& $prio $k[0]) -eq $normal -and (& $prio $q.Id) -eq $normal) "$(& $prio $k[0])"
    Check 'but not one with a priority of its own' ((& $prio $k[1]) -like '40 *') "$(& $prio $k[1])"

    # A gateway that's still starting has no lock file yet, and doesn't answer: known by its command line.
    Stop-FakeGateway; Remove-Item "$dir\gateway.state.lock"; New-Item -ItemType Directory -Force "$h\dist" | Out-Null; Set-Content "$h\dist\index.js" 'setTimeout(()=>{},120000)'
    $new = { param($p) $q = Start-Process $NodeExe -ArgumentList "`"$h\dist\index.js`"", 'gateway', '--port', $p -PassThru -WindowStyle Hidden; [void]$script:procs.Add($q); Start-Sleep -Milliseconds 500; $q.Id }
    $other = & $new 18999; $mine = & $new $port; $r = Invoke-Watchdog $port 'OCUT no such task'
    Check 'a gateway that is still starting gets it' ((& $prio $mine) -eq $normal -and $r.Log -match 'SPEED kept at full') "$(& $prio $mine) $($r.Log)"
    Check 'but not one on another port' ((& $prio $other) -like '* 0') (& $prio $other)

    # What it starts later gets it at the next run, without a word in the log
    Set-Content "$h\later.js" "const a=require('child_process').spawn('ping',['-n','60','127.0.0.1'],{stdio:'ignore'});require('fs').writeFileSync(process.argv[2],''+a.pid);setTimeout(()=>{},60000)"
    Stop-Process -Id $mine -Force; Set-Content "$h\dist\index.js" "setTimeout(()=>require('child_process').spawn(process.execPath,[$(ConvertTo-Json "$h\later.js"),$(ConvertTo-Json "$h\later.txt")],{stdio:'ignore'}),process.env.OCUT_LATE|0);setTimeout(()=>{},120000)"
    $env:OCUT_LATE = '15000'; $mine = & $new $port; $r = Invoke-Watchdog $port 'OCUT no such task'; Check 'the gateway first' ((& $prio $mine) -eq $normal -and -not (Test-Path "$h\later.txt")) "$(& $prio $mine)"
    for ($i = 0; $i -lt 900 -and -not (Test-Path "$h\later.txt"); $i++) { Start-Sleep -Milliseconds 100 }; Start-Sleep -Milliseconds 300; $late = [int](Get-Content "$h\later.txt"); [void]$script:procs.Add((Get-Process -Id $late))
    $was = & $prio $late; $r = Invoke-Watchdog $port 'OCUT no such task'; Check 'a program it started since: at the next run' ($was -ne $normal -and (& $prio $late) -eq $normal -and $r.Log -notmatch 'SPEED') "$was -> $(& $prio $late) $($r.Log)"

    # Down, and it comes back while the watchdog is still there: at full speed from then on. The start file shows that OpenClaw is
    # set up here: with neither that nor a task, the watchdog would only wait for its setup.
    Set-Content "$h\.openclaw\gateway.cmd" '@rem a gateway that was set up'
    Stop-Process -Id $mine -Force; Set-WatchdogState; $env:OCUT_LATE = '90000'; Start-Sleep -Milliseconds 500; $l = @(Get-Content $script:wdLog).Count
    $x = Start-Process $ThisHost -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$($script:wd)`" -Port $port -GatewayTaskName `"OCUT no such task`" -SlowStartupMin 0 -StallWarnSec 0 -LowDiskGB 0" -PassThru -WindowStyle Hidden; [void]$script:procs.Add($x)
    for ($i = 0; $i -lt 300 -and "$(Get-Content $script:wdLog -ErrorAction SilentlyContinue | Select-Object -Skip $l)" -notmatch 'DOWN: '; $i++)   # it can be writing just then
        { Start-Sleep -Milliseconds 100 }
    $mine = & $new $port; [void]$x.WaitForExit(60000); $log = "$(Get-Content $script:wdLog | Select-Object -Skip $l)"
    Check 'a gateway that starts just after it was found down gets it at once' ($x.HasExited -and (& $prio $mine) -eq $normal -and $log -match 'SPEED kept at full') "$(& $prio $mine) $log"

    # The watchdog itself, started by Task Scheduler. Nothing answers, so it stays for a minute.
    Stop-Process -Id $mine -Force; Set-WatchdogState; Start-Sleep -Milliseconds 500; $self = "OCUT speed self $PID"
    # Task Scheduler gives what it starts the user's real folders, not this test's: they're set first.
    Set-Content "$h\self.cmd" "@set USERPROFILE=$h", "@set APPDATA=$h\AppData\Roaming", "@set LOCALAPPDATA=$h\AppData\Local", "@`"$ThisHost`" -NoProfile -ExecutionPolicy Bypass -File `"$($script:wd)`" -Port $port -GatewayTaskName `"OCUT no such task`" -SlowStartupMin 0 -StallWarnSec 0 -LowDiskGB 0"
    New-TestTask $self 'conhost.exe' "--headless cmd.exe /d /c `"$h\self.cmd`""
    Start-ScheduledTask -TaskName $self; $is = 'not seen'; $me = 0
    for ($i = 0; $i -lt 400 -and $is -ne $normal; $i++) {
        if (-not $me) { $me = [int]"0$(@(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" | Where-Object { "$($_.CommandLine)" -match '-Port \d+ -GatewayTaskName' -and "$($_.CommandLine)".Contains($script:wd) })[0].ProcessId)" }
        if ($me) { try { $is = & $prio $me } catch { break } }; Start-Sleep -Milliseconds 200
    }
    Check 'the watchdog runs at full speed itself' ($is -eq $normal) $is; if ($me) { $x = Get-Process -Id $me -ErrorAction SilentlyContinue; if ($x) { [void]$x.WaitForExit(90000) } }

    # Its compiled part is kept, one for each PowerShell; a damaged one is replaced. ($older: as if the last run was 5 minutes ago)
    $older = { $f = "$h\.openclaw\logs\cpu-snapshot.csv"; $l = [IO.File]::ReadAllLines($f); $p = $l[0].Split(','); $p[0] = "$([long]$p[0] - 3000000000)"; $l[0] = $p -join ','; [IO.File]::WriteAllLines($f, $l) }
    $cache = "$h\.openclaw\cache\upgrade-tool"; $dll = @(Get-ChildItem $cache -Filter "watchdog-$($PSVersionTable.PSVersion.Major)-*.dll"); Check 'its compiled part is kept' ($dll.Count -eq 1 -and @(Get-ChildItem $cache -Filter 'new-*').Count -eq 0) "$(Get-ChildItem $cache)"
    [void](Start-Server $port); $r = Invoke-Watchdog $port; & $older; $r = Invoke-Watchdog $port; $load = @(Get-Content "$h\.openclaw\logs\pc-load.csv"); Check 'how busy the PC was is recorded' ($load[0] -eq 'time,busyPercent' -and $load[-1] -match '^\d{4}-\d\d-\d\dT\d\d:\d\d,\d{1,3}$') ($load[-1])
    Set-Content $dll[0].FullName 'damaged'; $n = $load.Count; & $older; $r = Invoke-Watchdog $port; Check 'a damaged one does no harm' ($r.Log -notmatch 'CPU check failed' -and @(Get-Content "$h\.openclaw\logs\pc-load.csv").Count -eq $n + 1) $r.Log
    $r = Invoke-Watchdog $port; Check 'and is replaced' ((Get-Item $dll[0].FullName).Length -gt 5000 -and $r.Log -notmatch 'CPU check failed') $r.Log
}
