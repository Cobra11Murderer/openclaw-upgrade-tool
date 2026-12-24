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
}
