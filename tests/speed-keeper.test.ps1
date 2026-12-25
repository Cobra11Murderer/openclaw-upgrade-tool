# Full speed for what the tool starts and for a gateway that has just started, and the speed test.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Native; . ([scriptblock]::Create((Get-ScriptText 'speedSrc'))); Import-Function 'upgrade-gui.ps1' 'Start-BackgroundScript', 'Update-SpeedKeeper'
    $h = New-TestHome 'keeper'; $port = 18961; $prefs = "$h\.openclaw\upgrade-tool-watchdog.json"; $script:said = @(); function script:Log($m) { $script:said += $m }
    $speed = { param($id) $p = [OCWatch.Native]::GetSpeed($id); $(if ($p) { "{0:X} {1} {2} {3}" -f $p[0], $p[1], $p[2], $p[3] } else { 'gone' }) }; $full = '20 2 5 1'
    $wait = { param($id, $sec = 15) for ($i = 0; $i -lt $sec * 5 -and (& $speed $id) -ne $full; $i++) { Start-Sleep -Milliseconds 200 }; & $speed $id }
    # Starts two programs after a second, one of them with a priority of its own; writes down who they are.
    New-Item -ItemType Directory -Force "$h\dist" | Out-Null
    Set-Content "$h\dist\index.js" "const c=require('child_process'),o=require('os'),f=process.env.OCUT_KIDS;setTimeout(()=>{const s=()=>c.spawn(process.execPath,['-e','setTimeout(()=>{},90000)'],{stdio:'ignore'}),a=s(),b=s(),p=c.spawn('ping',['-n','90','127.0.0.1'],{stdio:'ignore'});o.setPriority(b.pid,19);require('fs').writeFileSync(f,[process.pid,a.pid,b.pid,p.pid].join(' '))},1000);setTimeout(()=>{},90000)"
    $kids = { param($f) for ($i = 0; $i -lt 150 -and -not (Test-Path -LiteralPath $f); $i++) { Start-Sleep -Milliseconds 100 }; Start-Sleep -Milliseconds 200; $k = @((Get-Content -LiteralPath $f) -split ' ' | ForEach-Object { [int]$_ }); $script:procs.AddRange(@($k | ForEach-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })); $k }
    $start = { param($p, $f) $env:OCUT_KIDS = "$h\$f"; $q = Start-Process $NodeExe -ArgumentList "`"$h\dist\index.js`"", 'gateway', '--port', $p -PassThru -WindowStyle Hidden; [void]$script:procs.Add($q); $q.Id }

    # A gateway that starts while the tool runs
    [OCTool.Keeper]::Port = $port; $a = & $start $port 'a.txt'; [void][OCWatch.Native]::SetSpeed($a, 0x4000, 1, 2, 0)
    Update-SpeedKeeper; Start-Sleep -Seconds 2; Check 'nothing is changed unless it was asked for' ((& $speed $a) -ne $full -and -not [OCTool.Keeper]::Gateway)
    Save-Json @{ fullSpeed = $true } $prefs; Update-SpeedKeeper; $r = & $wait $a; Check 'the gateway gets full speed' ($r -eq $full) $r
    $k = & $kids "$h\a.txt"; $r = & $wait $k[1]; Check 'and so does a program it starts' ($r -eq $full) $r; Check 'but not one with a priority of its own' ((& $speed $k[2]) -like '40 *') (& $speed $k[2])
    $b = & $start $port 'b.txt'; $c = & $start 18962 'c.txt'; $r = & $wait $b; Check 'the next gateway too, within seconds' ($r -eq $full) $r
    Check 'a gateway on another port is left alone' ((& $speed $c) -ne $full) (& $speed $c)
    Update-SpeedKeeper; Check 'said in the log, once for each' (@($script:said -match 'the gateway \(PID \d+\) runs at full speed, \d+ s after it started').Count -eq 2) ($script:said -join ' / ')
    Save-Json @{ fullSpeed = $false } $prefs; Update-SpeedKeeper; $d = & $start $port 'd.txt'; Start-Sleep -Seconds 6; Check 'switched off: the next one is left alone' ((& $speed $d) -ne $full) (& $speed $d)

    # What a job of the tool starts. The tool itself is this test.
    $env:OCUT_KIDS = "$h\j.txt"; Set-Content "$h\job.js" ([IO.File]::ReadAllText("$h\dist\index.js"))
    $free = Start-Process $NodeExe -ArgumentList '-e', '"setTimeout(()=>{},90000)"' -PassThru -WindowStyle Hidden; [void]$script:procs.Add($free); Start-Sleep -Milliseconds 1500
    Check 'without a job, nothing the tool started is touched' ((& $speed $free.Id) -ne $full) (& $speed $free.Id)
    $run = Start-BackgroundScript 'param($n, $f) $p = [Diagnostics.Process]::Start((New-Object Diagnostics.ProcessStartInfo -Property @{ FileName = "cmd.exe"; Arguments = "/c `"`"$n`" `"$f`"`""; UseShellExecute = $false; CreateNoWindow = $true })); $p.WaitForExit(8000) | Out-Null' @($NodeExe, "$h\job.js")
    $k = & $kids "$h\j.txt"; $r = & $wait $k[0] 5; Check 'a program a job runs gets full speed' ($r -eq $full) $r; $r = & $wait $k[1] 5; Check 'and what that starts' ($r -eq $full) $r
    Check 'the PC is kept awake while a job runs' ([OCTool.Keeper]::Awake)
    Check 'but not one with a priority of its own, or one that is not part of the job''s tools' ((& $speed $k[2]) -like '40 *' -and (& $speed $k[3]) -ne $full) "$(& $speed $k[2]) / $(& $speed $k[3])"
    for ($i = 0; $i -lt 100 -and -not $run.Async.IsCompleted; $i++) { Start-Sleep -Milliseconds 100 }; $run.PS.Dispose()
    for ($i = 0; $i -lt 50 -and [OCTool.Keeper]::Awake; $i++) { Start-Sleep -Milliseconds 100 }; Check 'and no longer than that' ($run.Async.IsCompleted -and -not [OCTool.Keeper]::Awake)

    # The speed test, through the real Task Scheduler
    $wd = "$h\.openclaw\gateway-watchdog.ps1"; Copy-Script 'gateway-watchdog.ps1' $wd; $file = "$h\.openclaw\upgrade-tool-speedtest.json"
    $o = "$(& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $wd -SpeedTest)"; $t = $(try { $o | ConvertFrom-Json } catch {})
    Check 'speed test: measures both ways' ($t -and $t.asIs.work -gt 0 -and $t.full.work -gt 0 -and $t.asIs.fast -ge 0 -and $t.full.fast -ge 50) $o
    Check 'speed test: at full speed at least about as fast' ($t -and $t.full.work -ge 0.7 * $t.asIs.work) $o
    Check 'speed test: remembered' ((Test-Path $file) -and (Read-Json $file).asIs.work -eq $t.asIs.work); Check 'speed test: leaves no task behind' (-not (Get-ScheduledTask -TaskName 'OpenClaw Upgrade Tool (speed test*' -ErrorAction SilentlyContinue | Where-Object { "$($_.Actions[0].Arguments)".Contains($h) }))
    $n = [OCTool.Speed]::SlowCores(); $build = "$([Environment]::OSVersion.Version)"; $save = { param($f, $w, $b = $build) Save-Json @{ slow = $n; asIs = @{ fast = $f; work = $w }; full = @{ fast = 100; work = 3000 }; at = '2026-03-08T09:00:00'; build = $b } $file }
    & $save 0 1000; $x = Format-SpeedTest (Get-SpeedTest); Check 'speed test: says it when they are held back' ($x -match 'keeps background programs on the slow cores.*: 0% of.*At full speed it was 100%, and full speed got 3\.0 times as much done') $x
    & $save 98 2900; $x = Format-SpeedTest (Get-SpeedTest); Check 'speed test: and when they are not' ($x -match 'lets background programs use the fast cores.*98%.*about as much') $x
    & $save 0 1000 '10.0.1.0'; Check 'speed test: one from another Windows build no longer counts' ($null -eq (Get-SpeedTest))
}
