# What the What Froze It window and the weekly report say, from the watchdog's files.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    . ([scriptblock]::Create((Get-ScriptText 'uptimeSrc'))); . ([scriptblock]::Create((Get-ScriptText 'freezeSrc'))); . ([scriptblock]::Create((Get-ScriptText 'speedSrc')))
    $h = New-TestHome 'freezehist'; $logs = "$h\.openclaw\logs"; New-Item -ItemType Directory -Force $logs | Out-Null
    $r = Get-FreezeHistory 7 (Get-Date) $logs; Check 'no files yet: nothing, no error' ($r.Episodes.Count -eq 0 -and $r.Sec -eq 0 -and $r.Reasons.Count -eq 0)

    $now = [datetime]'2026-03-10T12:00:00'; $st = { param($t, $s) "$(([datetime]$t).ToString('yyyy-MM-ddTHH:mm')),$s" }
    $rec = { param($t, $code, $text, $who) ConvertTo-Json -Compress ([ordered]@{ t = ([datetime]$t).ToString('yyyy-MM-dd HH:mm'); frozen = 1; code = $code; text = $text; who = @($who) }) }
    Set-Content "$logs\stall-history.csv" 'time,stallSec5', (& $st '2026-03-01T10:00' 300), (& $st '2026-03-08T09:10' 60), (& $st '2026-03-08T09:00' 120), (& $st '2026-03-08T09:05' 20),   # the clock can be set back
        (& $st '2026-03-09T20:00' 200), (& $st '2026-03-09T20:05' 250), (& $st '2026-03-09T20:10' 50), (& $st '2026-03-10T08:00' 90), (& $st '2026-03-10T09:00' 10), 'garbage'
    Set-Content "$logs\startup-history.csv" 'ready,seconds,slowestPlugins,slowestPluginSec', '2026-03-10T07:55:30,600,a+b,500'
    Set-Content "$logs\freeze-history.jsonl" (& $rec '2026-03-09T20:00' 'cpu' 'busy one' @('rustc', 'MsMpEng (Microsoft Defender)')), (& $rec '2026-03-09T20:04' 'cpu' 'busy two' @('rustc')), (& $rec '2026-03-09T20:10' 'own' 'itself' @('prepareCold in archive.mjs')), '{broken', (& $rec '2026-03-01T10:00' 'cpu' 'old' @('x'))
    $r = Get-FreezeHistory 7 $now $logs; $e = $r.Episodes
    Check 'only the last 7 days' ($r.TotalSec -eq 800 -and $r.Sec -eq 770) "$($r.TotalSec) $($r.Sec)"
    Check 'close ones are one stretch' ($e.Count -eq 3 -and $e[0].Sec -eq 180 -and $e[0].Start -eq [datetime]'2026-03-08T08:55' -and $e[0].End -eq [datetime]'2026-03-08T09:10') "$($e.Count)"
    Check 'its reason: the one behind most of it, told by the worst 5 minutes' ($e[1].Code -eq 'cpu' -and $e[1].Text -eq 'busy two' -and $e[1].Runs.Count -eq 3) "$($e[1].Code) $($e[1].Text)"
    Check 'before there were reasons: not recorded' ($e[0].Code -eq '' -and (Get-FreezeName '') -eq 'Not recorded')
    Check 'or a start-up, which is known' ($e[2].Code -eq 'startup' -and $e[2].Text -match 'ready at 7:55') $e[2].Text
    Check 'time per reason, longest first' ((($r.Reasons | ForEach-Object { "$($_.Code)=$($_.Sec)" }) -join ' ') -eq 'cpu=450 =180 startup=90 own=50') (($r.Reasons | ForEach-Object { "$($_.Code)=$($_.Sec)" }) -join ' ')
    Check 'who it was, most first' ($r.Reasons[0].Who[0] -eq 'rustc' -and $r.Reasons[0].Who.Count -eq 2 -and $r.Reasons[3].Who[0] -eq 'prepareCold in archive.mjs')

    # The weekly report, on the same kind of data but recent
    $t = (Get-Date).AddHours(-5); Set-Content "$logs\stall-history.csv" 'time,stallSec5', (& $st $t 240); Set-Content "$logs\freeze-history.jsonl" (& $rec $t 'cpu' 'busy' @('rustc'))
    Set-Content "$logs\watchdog-$(Get-Date -Format 'yyyy-MM').log" "[$($t.AddMinutes(20).ToString('yyyy-MM-dd HH:mm:ss'))] SPEED: gateway background -> full"
    $src = Get-ScriptText 'uptimeSrc', 'freezeSrc', 'securitySrc', 'reportSrc'; $rep = & ([scriptblock]::Create($src)) ''; $md = "$($rep.Markdown)"
    Check 'weekly report: what froze it' ($md -match '\*\*What froze it\*\* \(1 stretch with .*the PC was busy 4 min \(rustc\)') (($md -split "`r`n" | Where-Object { $_ -match 'froze' }) -join ' ')
    Check 'weekly report: the switch to full speed' ($md -match 'gateway speed background -> full')

    # The gateway's speed, as Diagnose and the window see it, on a processor with slow cores and on one without
    $task = "OCUT freezehist $PID"; New-TestTask $task; $dir = "$h\.openclaw\tmp\openclaw"; New-Item -ItemType Directory -Force $dir | Out-Null; Import-Native
    $prefs = "$h\.openclaw\upgrade-tool-watchdog.json"; $sc = [OCTool.Speed]::SlowCores(); $ct = [OCWatch.Native]::CoreTimes()
    Check 'both scripts count the same slow cores' ($sc -eq $(if ($ct) { $ct[2] } else { 0 })) "$sc / $ct"
    $p = Get-GatewaySpeedState $task; Check 'a task as Windows makes them: held back' ($p.Low -and $p.Known -and $p.Text -match "below-normal priority") $p.Text
    $srv = Start-Server 18957; Set-Content "$dir\gateway.state.lock" "{`"pid`":$($srv.Id),`"role`":`"gateway`"}"; [void][OCWatch.Native]::SetSpeed($srv.Id, 0x4000, 2, 5, 0)
    $p = Get-GatewaySpeedState $task; Check 'running low' ($p.Low -and $p.Process -eq 'BelowNormal' -and $p.Text -match 'background program: it runs at below-normal') $p.Text
    [void][OCWatch.Native]::SetSpeed($srv.Id, 0x20, 2, 5, 0); $p = Get-GatewaySpeedState $task; Check 'normal priority: the slow cores are left, or its next start' ($p.Low -and $p.Text -match $(if ($sc) { "$sc slow cores" } else { 'next start' })) $p.Text
    [void][OCWatch.Native]::SetSpeed($srv.Id, 0x20, 2, 5, 1); $p = Get-GatewaySpeedState $task; Check 'full speed, but its task still low' ($p.Low -and $p.Full -and $p.Text -match 'next start') $p.Text
    $x = Get-ScheduledTask -TaskName $task; $x.Settings.Priority = 4; Set-ScheduledTask -InputObject $x | Out-Null
    $p = Get-GatewaySpeedState $task; Check 'all fine' (-not $p.Low -and $p.Known) $p.Text
    Save-Json @{ fullSpeed = $true } $prefs; $p = Get-GatewaySpeedState $task; Check 'kept at full speed' (-not $p.Low -and $p.Kept -and $p.Short -eq 'Full speed') $p.Text
    [void][OCWatch.Native]::SetSpeed($srv.Id, 0x4000, 1, 2, 0); $p = Get-GatewaySpeedState $task; Check 'just started: the watchdog is about to' (-not $p.Low -and $p.Text -match 'within 5 minutes') $p.Text
    # After a speed test it's no longer "possibly"
    $tested = { param($fast) Save-Json @{ slow = $sc; asIs = @{ fast = $fast; work = 1000 }; full = @{ fast = 100; work = 3000 }; at = '2026-03-08T09:00:00'; build = "$([Environment]::OSVersion.Version)" } "$h\.openclaw\upgrade-tool-speedtest.json" }
    Remove-Item $prefs; [void][OCWatch.Native]::SetSpeed($srv.Id, 0x20, 2, 5, 0); & $tested 0; $p = Get-GatewaySpeedState $task
    Check 'tested: kept on the slow cores' $(if ($sc) { $p.Low -and $p.Text -match 'it runs only on this processor' } else { -not $p.Low }) $p.Text
    & $tested 97; $p = Get-GatewaySpeedState $task; Check 'tested: not kept there, so nothing holds it back' (-not $p.Low -and $p.Short -eq 'Normal') $p.Text
    Remove-Item "$dir\gateway.state.lock"; $p = Get-GatewaySpeedState 'OCUT no such task'; Check 'nothing to go by' (-not $p.Known -and -not $p.Low)
}
