# Upgrade results: which one is announced when, and OpenClaw and Node.js changes close together.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Function 'gateway-watchdog.ps1' 'Get-DueImpact'
    $now = [datetime]'2026-01-10T14:00:00'; $ev = { param($k, $a, $e) [pscustomobject]@{ Key = $k; At = $now.AddDays(-$a); End = $now.AddDays(-$e) } }; $a = & $ev 'a' 20 20
    foreach ($c in @(@('3 days old: due', @($a, (& $ev 'b' 3.1 3.05)), '', 1), @('already announced', @($a, (& $ev 'b' 3.1 3.05)), 'b', -1), @('too young', @($a, (& $ev 'b' 2.3 2.2)), '', -1), @('too old', @($a, (& $ev 'b' 9 9)), '', -1),
                     @('replaced after 2.4 days: due now', @($a, (& $ev 'b' 2.6 2.5), (& $ev 'c' 0.1 0.1)), '', 1), @('replaced after half a day: skipped', @($a, (& $ev 'b' 0.7 0.6), (& $ev 'c' 0.1 0.1)), '', -1), @('the only change', @(, (& $ev 'b' 3.5 3.5)), '', 0), @('none', @(), '', -1))) {
        $g = Get-DueImpact $c[1] 3 $c[2] $now; Check "due? $($c[0])" ($g -eq $c[3]) "got $g"
    }
    $h = New-TestHome 'results'; Initialize-Watchdog; [void](Start-Server 18943); $n = Get-Date; $f = { param($d) $n.AddDays(-$d).ToString('yyyy-MM-dd HH:mm:ss') }
    $l = @("[$(& $f 9)] VERSION: OpenClaw 1.0.9 -> 1.1.0"); foreach ($d in 5, 4, 3.5) { $l += "[$(& $f $d)] RECOVERED: gateway responding again (was down since $($n.AddDays(-$d - 0.05).ToString('MM/dd/yyyy HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)))." }
    Set-Content $script:wdLog ($l + "[$(& $f 2.55)] VERSION: OpenClaw 1.1.0 -> 1.1.1", "[$(& $f 0.04)] VERSION: OpenClaw 1.1.1 -> 1.1.2")
    Set-Content "$h\.openclaw\gateway.cmd" '@echo off', "`"$NodeExe`" x.js gateway" -Encoding ASCII
    Set-WatchdogState @{ lastImpactCheck = $null; nodeVersion = '20.0.0'; installedVersion = '2026.12.16' }; $r = Invoke-Watchdog 18943
    Check 'a replaced result is announced' ($r.Log -match 'IMPACT: OpenClaw 1\.1\.1 vs OpenClaw 1\.1\.0 after 2\.5 days \(until the next change\): better' -and $r.Log -match 'toast: OpenClaw 1\.1\.1: better') $r.Log
    Check 'a Node.js change is logged' ($r.Log -match "NODE: Node 20\.0\.0 -> $([regex]::Escape((& $NodeExe -v).TrimStart('v')))")
    Update-WatchdogState @{ lastImpactCheck = $n.AddHours(-7).ToString('o') }; $r = Invoke-Watchdog 18943; Check 'and only once' ($r.Log -notmatch 'IMPACT|NODE:')
    Set-Content $script:wdLog "[$(& $f 6)] VERSION: OpenClaw 1.0.9 -> 1.1.0", "[$(& $f 2.05)] VERSION: OpenClaw 1.1.0 -> 1.1.1", "[$(& $f 2)] NODE: Node 20.0.0 -> 22.0.0"
    $j = @((& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $script:wd -ImpactOnly) -join '' | ConvertFrom-Json | ForEach-Object { $_ })
    Check 'both changed within a day: one result naming both' ($j.Count -eq 2 -and $j[-1].Both -and $j[-1].Name -eq 'OpenClaw 1.1.1 and Node 22.0.0' -and $j[-1].Summary -match 'either could be the reason') "$($j[-1].Summary)"
    Set-Content $script:wdLog "[$(& $f 6)] VERSION: OpenClaw 1.0.9 -> 1.1.0", "[$(& $f 2)] SPEED: gateway background -> full", "[$(& $f 1.9)] SPEED kept at full: the task."
    $j = @((& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $script:wd -ImpactOnly) -join '' | ConvertFrom-Json | ForEach-Object { $_ })
    Check 'a new gateway speed is measured like an upgrade' ($j.Count -eq 2 -and $j[-1].Name -eq 'Full speed' -and $j[-1].Summary -match '^Full speed vs background speed after 2\.0 days' -and $j[-1].Change -eq 'background -> full speed') "$($j[-1].Summary)"

    # How busy the PC was: 1.1.0 for four days, then 1.1.1 for two. 150 runs in each, the second half of them at $Late.
    Set-Content $script:wdLog "[$(& $f 6)] VERSION: OpenClaw 1.0.9 -> 1.1.0", "[$(& $f 2)] VERSION: OpenClaw 1.1.0 -> 1.1.1"; $logs = "$h\.openclaw\logs"
    $fill = { param($Before, $After, [bool]$Load = $true)
        $s = @('time,stallSec5'); $b = @('time,busyPercent')
        foreach ($x in @(3.9, $Before), @(1.9, $After)) { for ($i = 0; $i -lt 150; $i++) { $q = $x[1][[int]($i -ge 75)]; $m = $n.AddDays(-$x[0]).AddMinutes(5 * $i); $s += "$($m.AddMinutes($i % 2).ToString('yyyy-MM-ddTHH:mm')),$($q[0])"; $b += "$($m.ToString('yyyy-MM-ddTHH:mm')),$($q[1])" } }
        Set-Content "$logs\stall-history.csv" $s; if ($Load) { Set-Content "$logs\pc-load.csv" $b } else { Remove-Item "$logs\pc-load.csv" -ErrorAction SilentlyContinue }
        $j = @((& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $script:wd -ImpactOnly) -join '' | ConvertFrom-Json | ForEach-Object { $_ }); $script:imp = $j[-1]; $script:row = @($j[-1].Rows | Where-Object { $_.Name -like 'Frozen time*' })[0]; "$($j[-1].Verdict) | $($row.Name) $($row.Before) $($row.After) $($row.Change) | $($j[-1].Detail)" }
    $o = & $fill @(@(5, 10), @(5, 10)) @(@(60, 85), @(60, 85)); Check 'more freezes on a busier PC: says it can''t tell' ($imp.Verdict -eq "can't tell, the PC was busier" -and $row.Change -eq 'more, but the PC was busier' -and $imp.Detail -match 'Other programs used 10% of the processor before and 85% since') $o
    Check 'and shows how busy it was' (@($imp.Rows | Where-Object { $_.Name -eq 'Other programs' -and $_.Before -eq '10%' -and $_.After -eq '85%' }).Count -eq 1)
    $o = & $fill @(@(5, 10), @(5, 10)) @(@(5, 10), @(100, 90)); Check 'the quiet hours were as good as before: about the same' ($imp.Verdict -eq 'about the same' -and $row.Name -eq 'Frozen time (PC not busy)' -and $row.Before -eq '60 s/h' -and $row.After -eq '60 s/h') $o
    $o = & $fill @(@(5, 10), @(5, 10)) @(@(60, 10), @(60, 90)); Check 'worse in the quiet hours too: worse' ($imp.Verdict -eq 'worse' -and $row.Name -eq 'Frozen time (PC not busy)') $o
    $o = & $fill @(@(60, 85), @(60, 85)) @(@(5, 10), @(5, 10)); Check 'fewer freezes on a less busy PC doesn''t count for it either' ($imp.Verdict -eq "can't tell, the PC was less busy") $o
    $o = & $fill @(@(5, 85), @(5, 85)) @(@(60, 10), @(60, 10)); Check 'more freezes although the PC was less busy: worse' ($imp.Verdict -eq 'worse' -and $row.Change -eq 'more') $o
    $o = & $fill @(@(5, 10), @(5, 10)) @(@(60, 10), @(60, 10)); Check 'just as busy: worse, and no excuse' ($imp.Verdict -eq 'worse' -and $row.Name -eq 'Frozen time' -and $imp.Detail -notmatch 'busy') $o
    $o = & $fill @(@(5, 10), @(5, 10)) @(@(60, 85), @(60, 85)) $false; Check 'not recorded (before v1.20.0): judged as before, and said' ($imp.Verdict -eq 'worse' -and $imp.Detail -match "wasn't recorded for all of that time") $o

    # Errors that OpenClaw only logs since the change.
    New-Item -ItemType Directory -Force "$logs\daily" | Out-Null; $e = [char]27
    $day = { param([int]$Ago, $Top, $Kinds = $null) $q = $n.Date.AddDays(-$Ago); $x = @{ count = 9; warnCount = 0; top = @($Top | ForEach-Object { @{ msg = $_[1]; count = $_[0] } }) }; if ($null -ne $Kinds) { $x.kinds = $Kinds }
        Save-Json @{ date = $q.ToString('yyyy-MM-dd'); firstAt = $q.ToString('s'); lastAt = $q.AddHours(20).ToString('s'); errors = $x } "$logs\daily\openclaw-$($q.ToString('yyyy-MM-dd')).json" }
    $news = { $j = @((& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $script:wd -ImpactOnly) -join '' | ConvertFrom-Json | ForEach-Object { $_ }); $script:imp = $j[-1]; @($j[-1].NewErrors | Where-Object { $_ } | ForEach-Object { "$($_.Count)x $($_.Msg)" }) -join ' | ' }
    foreach ($a in 5, 4, 3) { & $day $a @(@(6, 'Known error in # places'), @(2, '\u#b[#;#;#mdiscord gateway error: timeout\u#b[#m')) 2 }
    & $day 2 @(, @(50, 'Seen on the day of the change')) 1
    & $day 1 @(@(7, 'Known error in # places'), @(3, 'Brand new error'), @(5, 'discord gateway error: timeout'), @(2, 'Twice is no pattern'), @(9, 'Backup progress: stage=plan')) 5; & $day 0 @(@(4, 'Brand new error'), @(3, 'Another one')) 2
    $o = & $news; Check 'errors that only came with the change' ($o -eq '7x Brand new error | 3x Another one' -and $imp.Detail -match '2 kinds of error are new since then') "$o / $($imp.Detail)"
    foreach ($a in 5, 4, 3) { & $day $a @(1..8 | ForEach-Object { , @((3 + $_), "Common error $([char](64 + $_))") }) }
    $o = & $news; Check 'only the 8 most frequent are known from before: one that came up less often than those may not be new' ($o -eq '7x Known error in # places | 5x discord gateway error: timeout') $o
    foreach ($a in 5, 4, 3) { & $day $a @(1..8 | ForEach-Object { , @((3 + $_), "Common error $([char](64 + $_))") }) 8 }
    $o = & $news; Check 'all of them are known: it is' ($o -match '7x Brand new error' -and $o -match '3x Another one') $o
    Remove-Item "$logs\daily\openclaw-$($n.Date.AddDays(-5).ToString('yyyy-MM-dd')).json"; $o = & $news; Check 'two days before it are too few to say' ($o -eq '') $o

    Import-Function 'gateway-watchdog.ps1' 'Get-LogDigest', 'Add-HotFrames'; $at = (Get-Date).ToUniversalTime().ToString('o')
    Set-Content "$h\openclaw-2026-01-05.log" @(1..70 | ForEach-Object { $l = $_; 1..$(if ($l -eq 1) { 3 } else { 1 }) | ForEach-Object { "{`"0`":`"gateway`",`"1`":`"\u001b[38;5;196mFailure $([char](65 + $l % 26))$([char][int](65 + [math]::Floor($l / 26))) after 12 ms\u001b[0m`",`"_meta`":{`"logLevelName`":`"ERROR`",`"date`":`"$at`"}}" } })
    $g = Get-LogDigest "$h\openclaw-2026-01-05.log"; Check 'a digest lists 60 kinds, without colours, and how many there were' ($g.errors.count -eq 72 -and $g.errors.kinds -eq 70 -and @($g.errors.top).Count -eq 60 -and $g.errors.top[0].msg -ceq 'Failure BA after # ms' -and $g.errors.top[0].count -eq 3) "$($g.errors.count) $($g.errors.kinds) $($g.errors.top[0].msg)"
}
