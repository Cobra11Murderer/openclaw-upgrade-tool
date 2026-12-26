# The uptime history: outages from the watchdog's log, and the ones the user doesn't count.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'uptime'; $n = Get-Date; $n = $n.AddTicks(-($n.Ticks % 10000000)); $c = [Globalization.CultureInfo]::InvariantCulture
    . ([scriptblock]::Create((Get-ScriptText 'uptimeSrc'))); Import-Function 'upgrade-gui.ps1' 'Set-OutageIgnored'; function script:Log($m) { $script:said = $m }
    # Two outages: 30 minutes five days ago, 10 minutes two days ago. And one that isn't over.
    $line = { param($t, $m) "[$($t.ToString('yyyy-MM-dd HH:mm:ss'))] $m" }; $l = @(& $line $n.AddDays(-7) 'OK: started')
    $a = $n.AddDays(-5); $b = $n.AddDays(-2)
    foreach ($x in @($a, 30), @($b, 10)) { for ($i = 0; $i -lt $x[1]; $i += 5) { $l += & $line $x[0].AddMinutes($i) ("DOWN: gateway unreachable at http://127.0.0.1/, down for {0}.0 min. Lock: none" -f $i) }; $l += & $line $x[0].AddMinutes($x[1]) "RECOVERED: gateway responding again (was down since $($x[0].AddMilliseconds(400).ToString('MM/dd/yyyy HH:mm:ss', $c)))." }
    $log = "$h\.openclaw\logs\watchdog-$($n.ToString('yyyy-MM')).log"; Set-Content $log $l
    $x = Get-OutageHistory; $u = Get-UptimePercent $x 6
    Check 'both outages count' (@($x.Outages).Count -eq 2 -and @($x.Ignored).Count -eq 0 -and $u.Count -eq 2 -and [math]::Abs($u.DownMinutes - 40) -lt 1) "$($u.Count), $($u.DownMinutes) min"
    Set-OutageIgnored (@($x.Outages) | Sort-Object Start)[0].Start $true; $x = Get-OutageHistory; $u = Get-UptimePercent $x 6
    Check "one that isn't counted: still known, but not in the numbers" (@($x.Outages).Count -eq 1 -and @($x.Ignored).Count -eq 1 -and $x.Ignored[0].Cause -and $u.Count -eq 1 -and [math]::Abs($u.DownMinutes - 10) -lt 1) "$($u.Count), $($u.DownMinutes) min"
    Set-OutageIgnored $x.Outages[0].Start $true; $u = Get-UptimePercent (Get-OutageHistory) 6; Check 'nor any: 100%' ($u.Percent -eq 100 -and $u.Count -eq 0) "$($u.Percent)"
    Initialize-Watchdog; Set-Content $log ($l + (& $line $n.AddDays(-3) 'VERSION: OpenClaw 1.0.9 -> 1.1.0'))
    $rows = { @((& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $script:wd -ImpactOnly) -join '' | ConvertFrom-Json | ForEach-Object { $_ })[-1].Rows | Where-Object { $_.Name -match 'outage|down' } | ForEach-Object { "$($_.Before) > $($_.After)" } }
    $no = & $rows; Set-OutageIgnored $a $false; Set-OutageIgnored $b $false; $yes = & $rows
    Check "the watchdog's upgrade results skip them too" ("$no" -ne "$yes" -and "$no" -notmatch '[1-9]') "without: $no / with: $yes"
    Check 'counted again' ((Get-UptimePercent (Get-OutageHistory) 6).Count -eq 2 -and @(Get-IgnoredOutages).Count -eq 0)
    Add-Content $log (& $line $n.AddMinutes(-3) 'DOWN: gateway unreachable at http://127.0.0.1/, down for 0.0 min. Lock: none'); Set-OutageIgnored $n.AddMinutes(-3) $true; $x = Get-OutageHistory
    Check "one that isn't over always counts" (@($x.Outages).Count -eq 3 -and @($x.Ignored).Count -eq 0)

    $report = { param($lines) Set-Content $log $lines; & ([scriptblock]::Create((Get-ScriptText 'uptimeSrc', 'freezeSrc', 'securitySrc', 'reportSrc'))) '' }
    $r = & $report @((& $line $n.AddDays(-9) "CHANNEL: Slack isn't connected: no connection."), (& $line $n.AddDays(-6) "CHANNEL: Discord isn't connected: The token was refused."), (& $line $n.AddDays(-6).AddMinutes(10) "CHANNEL: Discord still isn't connected -- notified."),
        (& $line $n.AddDays(-6).AddMinutes(40) 'CHANNEL: Discord is connected again.'), (& $line $n.AddDays(-5) "CHANNEL: Discord isn't connected: no connection."), (& $line $n.AddDays(-5).AddMinutes(20) 'CHANNEL: Discord is connected again.'),
        (& $line $n.AddMinutes(-30) "CHANNEL: Telegram isn't connected: it isn't running."), (& $line $n.AddDays(-1) "CUT OFF: the switch to OpenClaw 2026.12.20 from Dec 24, 3:00 AM didn't finish: the PC restarted, or the tool was closed. Watching the gateway again."))
    $m = "$(@($r.Markdown -split "`r`n" | Where-Object { $_ -match 'Lost channels' }))"; Check 'weekly report: lost channels, how often and how long' ($m -match "Discord 2 times, $([regex]::Escape((Format-Minutes 60))); Telegram once, \S.* and still gone$" -and $m -notmatch 'Slack' -and $r.Discord -match 'Lost channels: Discord 2 times') $m
    Check 'weekly report: a run that was cut off' ($r.Markdown -match 'Cut off in the middle, noticed .*: the switch to OpenClaw 2026\.12\.20\r' -and $r.Discord -match 'Cut off in the middle') $r.Discord
    $r = & $report @((& $line $n.AddDays(-4) "JOB: 'Morning brief' has failed 2 times in a row: The model is gone."), (& $line $n.AddDays(-3) "JOB: 'It's a job' has to be allowed again before it can run."), (& $line $n.AddDays(-2) "JOB: 'Morning brief' works again."))
    Check 'weekly report: scheduled jobs in trouble' ("$($r.Markdown)" -match "Scheduled jobs in trouble:\*\* Morning brief \(works again\); It's a job" -and "$($r.Discord)" -match 'Scheduled jobs in trouble: Morning brief') "$($r.Discord)"
    $r = & $report @(& $line $n.AddDays(-7) 'OK: started'); Check 'weekly report: nothing about it otherwise' ("$($r.Markdown) $($r.Discord)" -notmatch 'Lost channels|Cut off|Scheduled jobs|Security')
    $info = @{ at = $n.AddHours(-3).ToString('s'); asked = @('openclaw@2026.12.16', 'node@26.13.0'); from = @('github', 'npm'); node = @{ version = '26.13.0'; fixedIn = ''; day = '' }; list = @() }; $holes = "$env:USERPROFILE\.openclaw\upgrade-tool-security.json"
    Save-Json $info $holes; $r = & $report @(& $line $n.AddDays(-7) 'OK: started'); Check 'weekly report: no known security holes' ("$($r.Markdown)" -match '- \*\*Security:\*\* no known holes in OpenClaw, its plugins and Node\.js \(as of ' -and "$($r.Discord)" -notmatch 'Security') "$($r.Markdown)"
    $info.list = @(@{ id = 'GHSA-aaaa-1111-aaaa'; package = 'openclaw'; severity = 'high'; title = 'Example one'; range = '< 2026.12.17'; fixed = '2026.12.17'; day = '2026-12-10' }); $info.node.fixedIn = '26.15.0'
    Save-Json $info $holes; $r = & $report @(& $line $n.AddDays(-7) 'OK: started'); Check 'weekly report: one that is open, and Node.js' ("$($r.Discord)" -match 'Security: 1 known security hole \(high\), the worst: Example one \(OpenClaw 2026\.12\.16, fixed in 2026\.12\.17\); Node\.js 26\.15\.0 closes security holes that 26\.13\.0 has\.' -and "$($r.Markdown)" -match '\*\*Security:\*\* 1 known') "$($r.Discord)"
}
