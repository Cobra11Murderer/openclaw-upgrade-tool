# What froze the gateway: the reason, and who is named for it.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Function 'gateway-watchdog.ps1' 'Get-FreezeCause', 'Compare-CpuSnapshot', 'Compare-CoreTimes', 'Save-CpuSnapshot', 'Read-CpuSnapshot', 'Format-Program', 'Format-HotFrame', 'Add-HotFrames'
    Import-Native
    $now = Get-Date

    # The reason, from numbers like the ones seen for real
    $load = { param([double]$cpu, [double]$busy, $faults = 0, $prog = @(), [double]$ended = 0, $fresh = @(), $age = 600, $base = 6)
        [pscustomobject]@{ Sec = 300.0; Busy = $busy; Ended = $ended; Programs = @($prog | ForEach-Object { [pscustomobject]@{ n = $_[0]; p = $_[1] } }); Fresh = $fresh
                           Gateway = [pscustomobject]@{ Cpu = $cpu; HardFaults = $faults; BasePriority = $base; Started = $now.AddMinutes(-$age) } } }
    $c = Get-FreezeCause 220 (& $load 4 97 0 @(@('rustc', 71), @('MsMpEng', 12), @('cargo', 1))) 40 80 @{} $now
    Check 'busy PC: names the programs' ($c.Code -eq 'cpu' -and $c.Text -match '97% of its CPU' -and $c.Text -match 'rustc 71%, MsMpEng \(Microsoft Defender\) 12%') $c.Text
    Check 'busy PC: says the gateway comes last' ($c.Text -match 'below-normal priority' -and $c.Low)
    $c = Get-FreezeCause 220 (& $load 4 97 0 @(, @('rustc', 71)) 0 @() 600 8) 40 80 @{} $now; Check 'at normal priority it does not say that' ($c.Code -eq 'cpu' -and $c.Text -notmatch 'below-normal' -and -not $c.Low) $c.Text
    $c = Get-FreezeCause 220 (& $load 4 90 0 @(@('rustc', 9), @('svchost', 3)) 74 @('rustc')) 40 80 @{} $now; Check 'programs that came and went' ($c.Text -match 'short-lived programs such as rustc 74%') $c.Text
    $c = Get-FreezeCause 100 (& $load 92 30) 40 80 @{ 'prepareCold@openclaw:dist/archive.mjs:9' = 60.0; 'x@openclaw:dist/y.mjs:1' = 5.0 } $now; Check 'OpenClaw itself: names the code' ($c.Code -eq 'own' -and $c.Text -match 'prepareCold in archive\.mjs') $c.Text
    $c = Get-FreezeCause 100 (& $load 92 98) 40 80 @{} $now; Check 'OpenClaw itself, on a busy PC too' ($c.Code -eq 'own') $c.Text
    $c = Get-FreezeCause 100 (& $load 3 20 9000) 40 80 @{} $now; Check 'memory read back from disk' ($c.Code -eq 'memory' -and $c.Text -match 'first to go') $c.Text
    $c = Get-FreezeCause 100 (& $load 3 20 10) 0.6 16 @{} $now; Check 'hardly any free memory' ($c.Code -eq 'memory') $c.Text
    $c = Get-FreezeCause 100 (& $load 3 20 10) 40 80 @{} $now; Check 'none of these: says it does not know' ($c.Code -eq 'waiting') $c.Text
    $c = Get-FreezeCause 200 (& $load 150 95 0 @() 0 @() 9) 40 80 @{} $now; Check 'just started' ($c.Code -eq 'startup' -and $c.Text -match '9 min') $c.Text
    # A processor with slow and fast cores: 4 slow ones, 16 fast ones
    $hybrid = { param([double]$slow, [double]$fast, $full = $false, $l = (& $load 3 30)) $l | Add-Member Kinds ([pscustomobject]@{ SlowBusy = $slow; FastBusy = $fast; Slow = 4; Fast = 16 }); $l | Add-Member Services @('MsMpEng', 'svchost'); $l.Gateway | Add-Member FullSpeed $full; $l }
    $c = Get-FreezeCause 200 (& $hybrid 71 18) 40 80 @{} $now; Check 'kept on the slow cores: says how busy both kinds were' ($c.Code -eq 'slowcores' -and $c.Low -and $c.Text -match '4 slow cores, which were 71% busy \(the 16 fast ones: 18%\)' -and $c.Text -match 'MsMpEng \(Microsoft Defender\), svchost' -and $c.Who[0] -match 'MsMpEng') $c.Text
    $c = Get-FreezeCause 200 (& $hybrid 71 18 $true) 40 80 @{} $now; Check 'not when it has full speed' ($c.Code -eq 'waiting') $c.Text
    $c = Get-FreezeCause 200 (& $hybrid 97 95 $false (& $load 4 95 0 @(, @('rustc', 71)))) 40 80 @{} $now; Check 'nor when all cores were busy' ($c.Code -eq 'cpu') $c.Text
    $c = Get-FreezeCause 200 (& $hybrid 20 5) 40 80 @{} $now; Check 'nor when the slow ones were mostly idle' ($c.Code -eq 'waiting') $c.Text
    $c = Get-FreezeCause 200 (& $hybrid 90 10 $false (& $load 60 30 0 @() 0 @() 9)) 40 80 @{} $now; Check 'a start-up on the slow cores says so' ($c.Code -eq 'startup' -and $c.Text -match '4 slow cores, which were 90% busy') $c.Text
    $c = Get-FreezeCause 100 (& $hybrid 90 10 $false (& $load 92 30)) 40 80 @{} $now; Check 'OpenClaw working all the time is still OpenClaw' ($c.Code -eq 'own') $c.Text
    $k = Compare-CoreTimes @(100.0, 400.0, 4.0, 1000.0, 1600.0, 16.0) @(130.0, 520.0, 4.0, 1432.0, 2080.0, 16.0); Check 'how busy each kind was' ([math]::Abs($k.SlowBusy - 75) -lt 0.1 -and [math]::Abs($k.FastBusy - 10) -lt 0.1 -and $k.Slow -eq 4 -and $k.Fast -eq 16) "$k"
    Check 'cores all alike, or Windows restarted: nothing to say' ($null -eq (Compare-CoreTimes $null $null) -and $null -eq (Compare-CoreTimes @(100.0, 400.0, 4.0, 1000.0, 1600.0, 16.0) @(1.0, 4.0, 4.0, 10.0, 16.0, 16.0)))
    Check 'no gateway process, no reason' ($null -eq (Get-FreezeCause 100 ([pscustomobject]@{ Gateway = $null }) 40 80 @{} $now))
    Check 'code names' ((Format-HotFrame '[native] in writeConsoleLine@openclaw:dist/subsystem.mjs:3') -eq 'writeConsoleLine in subsystem.mjs' -and (Format-HotFrame '(garbage collector)@:0') -match 'garbage collection' -and (Format-HotFrame 'Worker@node:internal/worker:203') -eq 'Worker in worker')

    # CPU between two runs
    $script:cpuFile = "$Root\cpu.csv"; $t0 = $now.AddMinutes(-5)
    $ft = { param($t) $t.ToUniversalTime().ToFileTimeUtc() }
    $p = { param($id, $name, $cpu, $at, $hf = 0) [pscustomobject]@{ Id = $id; Name = $name; Cpu = [double]$cpu; Started = (& $ft $at); HardFaults = $hf; BasePriority = 6; Parent = 0; Session = $(if ($name -like 'svc*') { 0 } else { 1 }) } }
    $old = $now.AddHours(-9)
    Save-CpuSnapshot @((& $p 0 'Idle' 10000 $old), (& $p 10 'node.exe' 50 $old 7), (& $p 11 'game,1.exe' 100 $old), (& $p 12 'gone.exe' 40 $old), (& $p 13 'tiny.exe' 0.1 $old)) $t0
    $r = Compare-CpuSnapshot (Read-CpuSnapshot) @((& $p 0 'Idle' 10600 $old), (& $p 10 'node.exe' 53 $old 9), (& $p 11 'game,1.exe' 1300 $old), (& $p 13 'tiny.exe' 0.2 $old), (& $p 12 'reused.exe' 6 $now.AddMinutes(-1)), (& $p 20 'rustc.exe' 60 $now.AddMinutes(-1))) $now 10 10
    Check 'share of the PC in use' ([math]::Abs($r.Busy - 80) -lt 0.1) "$($r.Busy)"
    Check 'the gateway: its own CPU and memory reads' ([math]::Abs($r.Gateway.Cpu - 3) -lt 0.01 -and $r.Gateway.HardFaults -eq 2)
    Check 'programs by share, a comma in the name and all' ($r.Programs[0].n -eq 'game,1' -and $r.Programs[0].p -eq 40 -and $r.Programs[1].n -eq 'rustc' -and $r.Programs[1].p -eq 2) (($r.Programs | ForEach-Object { "$($_.n)=$($_.p)" }) -join ' ')
    Check 'time used by programs that have ended' ([math]::Abs($r.Ended - 37.7) -lt 0.2) "$($r.Ended)"
    Check 'a reused process number is a new program' ($r.Fresh[0] -eq 'rustc')
    Save-CpuSnapshot @((& $p 0 'Idle' 1 $old), (& $p 30 'svc.exe' 10 $old)) $t0 @(100.0, 400.5, 4.0, 1000.0, 1600.0, 16.0)
    $r = Compare-CpuSnapshot (Read-CpuSnapshot) @((& $p 0 'Idle' 2 $old), (& $p 30 'svc.exe' 60 $old), (& $p 31 'svc-idle.exe' 1 $old), (& $p 32 'game.exe' 300 $old)) $now 10 10 @(130.0, 520.5, 4.0, 1432.0, 2080.0, 16.0)
    Check 'the core times and the background programs, through the file' ([math]::Abs($r.Kinds.SlowBusy - 75) -lt 0.1 -and "$($r.Services)" -eq 'svc') "$($r.Kinds) / $($r.Services)"
    Check 'too long ago to compare' ($null -eq (Compare-CpuSnapshot (Read-CpuSnapshot) @() $now.AddHours(3) 10 10) -and $null -eq (Compare-CpuSnapshot $null @() $now 10 10))

    # Windows' own list
    $l = [OCWatch.Native]::Processes(); $me = @($l | Where-Object { $_.Id -eq $PID })[0]; $gp = Get-Process -Id $PID
    Check 'reads every process' ($l.Count -gt 20 -and $l[0].Name -eq 'Idle' -and $me.Name -eq [IO.Path]::GetFileName($ThisHost)) "$($l.Count) processes"
    Check 'with the right CPU time and start' ([math]::Abs($me.Cpu - $gp.TotalProcessorTime.TotalSeconds) -lt 2 -and [math]::Abs(([datetime]::FromFileTimeUtc($me.Started) - $gp.StartTime.ToUniversalTime()).TotalSeconds) -lt 1)
    $k = [OCWatch.Native]::CoreTimes(); Check 'slow and fast cores, if there are both' ($null -eq $k -or ($k.Count -eq 6 -and ($k[2] + $k[5]) -eq [Environment]::ProcessorCount -and $k[1] -gt $k[0] -and $k[4] -gt $k[3])) "$k"
    $m = [OCWatch.Native]::MemoryGB(); Check 'free and total memory' ($m[0] -gt 0.1 -and $m[1] -gt $m[0]) "$($m -join ' of ')"

    # A whole run: OpenClaw's log has 200 s of stalls in the last 5 minutes
    $h = New-TestHome 'freezes'; Initialize-Watchdog; $srv = Start-Server 18955; [void](Start-Server 18956 $script:posts); Set-Webhook 18956; Set-WatchdogState
    $dir = "$h\.openclaw\tmp\openclaw"; New-Item -ItemType Directory -Force $dir | Out-Null; Set-Content "$dir\gateway.state.lock" "{`"pid`":$($srv.Id),`"role`":`"gateway`"}"
    $stalls = { param($n, $minAgo) $d = (Get-Date).ToUniversalTime().AddMinutes(-$minAgo).ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); 1..$n | ForEach-Object { "{`"0`":`"x`",`"1`":`"main-thread stall: elapsedMs=20000 task=unattributed`",`"_meta`":{`"date`":`"$d`"}}" } }
    & $stalls 10 1 | Set-Content "$dir\openclaw-$(Get-Date -Format 'yyyy-MM-dd').log"; $hist = "$h\.openclaw\logs\freeze-history.jsonl"
    [void](Invoke-Watchdog 18955); Check 'first run: nothing to compare with yet' (-not (Test-Path $hist) -and (Test-Path "$h\.openclaw\logs\cpu-snapshot.csv"))
    $snap = "$h\.openclaw\logs\cpu-snapshot.csv"; $s = [IO.File]::ReadAllLines($snap); $t = $s[0].Split(','); $t[0] = ([long]$t[0] - [TimeSpan]::FromMinutes(5).Ticks).ToString(); $s[0] = $t -join ','; [IO.File]::WriteAllLines($snap, $s)
    $r = Invoke-Watchdog 18955; $rec = @(Get-Content $hist -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json })
    Check 'recorded with its reason' ($rec.Count -eq 1 -and $rec[0].frozen -eq 200 -and $rec[0].code -eq 'startup' -and $null -ne $rec[0].busy -and $rec[0].fullSpeed -eq $false) "$(@(Get-Content $hist -ErrorAction SilentlyContinue)) $($r.Log)"
    Remove-Item "$dir\gateway.state.lock"; Update-WatchdogState @{ freezeCause = 'The PC was busy (97% of its CPU in use): rustc 71%.'; freezeCauseAt = (Get-Date).AddMinutes(-5).ToString('o') }
    & $stalls 15 7 | Add-Content "$dir\openclaw-$(Get-Date -Format 'yyyy-MM-dd').log"; $r = Invoke-Watchdog 18955 'x' '-StallWarnSec 240'
    Check 'the warning says why' ($r.Log -match 'STRUGGLING: Frozen 500 s .*rustc 71%' -and $r.Posts -match 'rustc 71%') $r.Log
    Update-WatchdogState @{ struggleSince = $null; freezeCauseAt = (Get-Date).AddMinutes(-40).ToString('o') }; $r = Invoke-Watchdog 18955 'x' '-StallWarnSec 240'; Check 'but not with an old reason' ($r.Log -match 'STRUGGLING: Gateway main thread frozen' -and $r.Log -notmatch 'rustc') $r.Log
}
