# The watchdog tells about a known security hole in OpenClaw, its plugins or Node.js, once, and what closes it. All made up.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'watchdog-security'; $port = 18972; $site = 18974; $s = New-HoleSite $site; $pkg = "$h\AppData\Roaming\npm\node_modules\openclaw\package.json"; $cache = "$h\.openclaw\upgrade-tool-security.json"
    Initialize-Watchdog @{ 'https://api.github.com/repos/openclaw/openclaw/security-advisories' = "http://127.0.0.1:$site/gh/repos/openclaw/openclaw/security-advisories"; 'https://registry.npmjs.org' = "http://127.0.0.1:$site/npm"; 'https://nodejs.org' = "http://127.0.0.1:$site/node" }
    [void](Start-Server $port "$h\gateway.txt"); [void](Start-Server 18973 $script:posts); Set-Webhook 18973; Set-WatchdogState @{ lastVersionCheck = (Get-Date).AddDays(-1).ToString('o'); installedVersion = '2026.12.16'; nodeVersion = '26.13.0' }
    New-Item -ItemType Directory "$h\tools" | Out-Null; Set-Content "$h\tools\node.exe" ''; Set-Content "$h\.openclaw\gateway.cmd" "`"$h\tools\node.exe`" C:\x\openclaw\dist\index.js gateway --port $port"   # one that doesn't say which version it is
    function Look { Invoke-Watchdog $port 'OCUT no such task' '-SecurityEveryHours 24 -SlowProbeSec 40' }
    function Set-Earlier([int]$Hours) { $st = Read-Json $script:wdState; $st.security.at = ([datetime]$st.security.at).AddHours(-$Hours).ToString('s'); Save-Json $st $script:wdState; if (Test-Path $cache) { $c = Read-Json $cache; $c.at = ([datetime]$c.at).AddHours(-$Hours).ToString('s'); Save-Json $c $cache } }
    function Known { @((Read-Json $script:wdState).security.known | ForEach-Object { "$_".Substring(5, 4) } | Sort-Object) -join ',' }
    $lines = { param($r, $What) @($r.Log -split "`n" | Where-Object { $_ -match $What }) }

    $r = Look
    Check 'the first look: each hole in the log, one message for all of them' (@(& $lines $r '\] SECURITY: OpenClaw 2026\.12\.16 has a known security hole').Count -eq 3 -and @(& $lines $r 'toast: OpenClaw 2026\.12\.16: 3 known').Count -eq 1 -and (Known) -eq 'aaaa,bbbb,cccc') $r.Log
    Check 'and Node.js' ($r.Log -match 'SECURITY: Node\.js 26\.15\.0 closes security holes that Node 26\.13\.0 still has' -and $r.Posts -match 'Node\.js 26\.15\.0 closes security holes') $r.Log
    Check 'the message has the worst one, and what closes how many' ($r.Posts -match '3 known security holes \(1 high, 1 medium, 1 low\)' -and $r.Posts -match 'The worst: Example one of a hole \(high\)\. OpenClaw 2026\.12\.19 closes 2 of them\. Security Check') $r.Posts
    $r = Look; Check 'each only once, and one look a day' ($r.Log -notmatch 'SECURITY' -and -not $r.Posts) $r.Log
    Set-Earlier 25; $n = @(Get-Content "$s\asked.txt").Count; $r = Look; Check 'the next day it looks again, and has nothing new to say' (@(Get-Content "$s\asked.txt").Count -gt $n -and $r.Log -notmatch 'SECURITY' -and -not $r.Posts) $r.Log

    Set-Content $pkg '{"version":"2026.12.19"}'; $r = Look; Check 'an update: looked at right away, and says what it closed' ($r.Log -match 'SECURITY: the update closed 2 known security holes\.' -and -not $r.Posts -and (Known) -eq 'cccc') "$($r.Log) / $(Known)"
    New-TestPlugin 'discord' '2026.12.16'; $r = Look; Check 'a plugin with one: named' ($r.Log -match 'SECURITY: @openclaw/discord 2026\.12\.16 has a known security hole \(medium\): Example of a plugin\. Fixed in 2026\.12\.18\. GHSA-dddd-4444-dddd' -and $r.Posts -match 'An update closes it\.') "$($r.Log) / $($r.Posts)"

    # Nobody answers: no news, and another try two hours later.
    $dirs = "$s\gh", "$s\npm"; foreach ($x in $dirs) { Rename-Item $x "$(Split-Path $x -Leaf)-gone" }; Remove-Item $cache; Set-Earlier 25; $r = Look; $r2 = Look; $k = Known; $at = [datetime](Read-Json $script:wdState).security.at
    Check 'nobody answers: nothing is claimed, and nothing forgotten' ($r.Log -notmatch 'SECURITY' -and $r2.Log -notmatch 'SECURITY' -and $k -eq 'cccc,dddd') "$($r.Log) / $k"
    Check 'and it tries again in two hours, not in a day' ([math]::Abs(((Get-Date) - $at).TotalHours - 22) -lt 0.2) "$at"
    foreach ($x in $dirs) { Rename-Item "$x-gone" (Split-Path $x -Leaf) }; Set-Earlier 3; $r = Look; Check 'which works, with nothing new' ($r.Log -notmatch 'SECURITY' -and (Known) -eq 'cccc,dddd' -and (Test-Path $cache)) $r.Log

    # Only a minor one is left: that's no message.
    $st = Read-Json $script:wdState; $st.security.known = @(); $st.security.at = (Get-Date).AddHours(-25).ToString('s'); Save-Json $st $script:wdState; Remove-Folder "$h\.openclaw\npm"
    $r = Look; Check 'a minor one is only noted' ($r.Log -match 'SECURITY: OpenClaw 2026\.12\.19 has a known security hole \(low\)' -and $r.Log -notmatch 'toast: OpenClaw') $r.Log

    # The extended-stable line
    Save-Json @{ releases = 'extended-stable' } "$h\.openclaw\upgrade-tool-watchdog.json"; $st = Read-Json $script:wdState; $st.lastVersionCheck = (Get-Date).AddDays(-1).ToString('o'); $st.lastNotifiedVersion = ''; Save-Json $st $script:wdState; Set-Content $pkg '{"version":"2026.11.30"}'
    $r = Look; Check 'a new extended-stable release is told, the newest one is not' ($r.Log -match 'UPDATE: OpenClaw 2026\.11\.35 is available \(installed: 2026\.11\.30, going with extended-stable\)' -and $r.Log -notmatch 'UPDATE: OpenClaw 2026\.12') $r.Log
}
