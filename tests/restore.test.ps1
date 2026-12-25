# Restore: puts a backup in place, keeps what was there, and puts everything back if it goes wrong.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $Name = 'restore'; $port = 18947; . "$PSScriptRoot\restore-setup.ps1"
    $was = Tree $oc; $o = Restore (New-Backup '2026-01-01T04-00-00.000-06-00')
    Check 'restored' ($o -match '__RESULT__:OK' -and (Made) -like '2026-01-01*' -and [IO.File]::ReadAllText("$oc\workspace\notes [draft] (1).md") -match '2026-01-01') $o
    Check "this PC's own files are kept" (@('gateway.cmd', 'scripts\upgrade-gui.ps1', 'logs\live.log' | Where-Object { (Get-Content "$oc\$_" -Raw) -notmatch 'LIVE' }).Count -eq 0)
    Check 'no journal of the old database left next to the new one' (-not (Test-Path "$oc\state\openclaw.sqlite-wal"))
    Check 'what the backup does not have stays' (Test-Path "$oc\onlyhere\x.txt")
    Check 'linked skills are linked again' ((Get-Item "$oc\skills\animate" -Force).LinkType -eq 'Junction' -and (Test-Path "$oc\skills\animate\SKILL.md") -and $o -match 'Not linked, because what they point to is gone: skills\\odd')
    $left = @(Left); $old = if ($left.Count -eq 1) { Tree "$h\$($left[0])" } else { @{} }
    Check 'the previous state is set aside, complete' ($left.Count -eq 1 -and $left[0] -like '.openclaw-before*' -and $old['state\openclaw.sqlite-wal'] -and -not @($old.Keys | Where-Object { $_ -ne '_about.json' -and $old[$_] -ne $was[$_] }).Count) ($left -join ', ')
    Check 'the gateway runs, and so does the watchdog' ((Wait-Up) -and (Get-ScheduledTask -TaskName $dog).State -ne 'Disabled'); foreach ($x in $left) { Remove-Folder "$h\$x" }

    Remove-Item "$h\gateway-works"; Set-Content "$oc\state\later.txt" 'newer'; $was = Tree $oc; $o = Restore (New-Backup '2026-01-02T04-00-00.000-06-00') $true 4 8
    $diff = @(Changed $was (Tree $oc)); Check 'the gateway stays down: everything is put back' ($o -match '__RESULT__:FAIL' -and $diff.Count -eq 0 -and @(Left).Count -eq 0) "$($diff -join ', ') $(Left)"
    Check 'the links too' ((Get-Item "$oc\skills\animate" -Force).LinkType -eq 'Junction'); Set-Content "$h\gateway-works" 1
    $lock = [IO.File]::Open("$oc\workspace\notes [draft] (1).md", 'Open', 'Read', 'None'); try { $o = Restore (New-Backup '2026-01-03T04-00-00.000-06-00') } finally { $lock.Close() }
    Check 'a file in use half-way: everything is put back' ($o -match '__RESULT__:FAIL' -and (Made) -like '2026-01-01*' -and (Test-Path "$oc\state\later.txt") -and @(Left).Count -eq 0) $o
    $refused = { param($o, $why) $o -match $why -and $o -match 'Nothing was changed' -and $o -notmatch 'Stopping the gateway' -and @(Left).Count -eq 0 }
    $o = Restore (New-Backup '2026-01-04T04-00-00.000-06-00' '2027.1.1'); Check 'from a newer OpenClaw: refused' (& $refused $o 'Upgrade OpenClaw first') $o
    $o = Restore (New-Backup '2026-01-05T04-00-00.000-06-00' '2026.12.16' 'baddb'); Check 'damaged: refused' (& $refused $o "can't be restored: a database in it is damaged") $o
    $o = Restore (New-Backup '2026-01-06T04-00-00.000-06-00' '2026.12.16' '' $b 'C:\Users\someone'); Check "someone else's: refused" (& $refused $o 'from another PC or Windows user') $o
    Set-Content "$oc\workspace\today.md" 'today'; $env:FAKE_DOCTOR = 'starts'; $o = Restore "$b\2026-01-02T04-00-00.000-06-00-openclaw-backup.tar.gz" $false; $env:FAKE_DOCTOR = ''
    Check 'a gateway that doctor has started is not started a second time' ($o -match 'Doctor has already started the gateway again' -and $o -notmatch 'Starting scheduled task') $o
    Check "without the workspace: today's is kept, the rest restored" ($o -match '__RESULT__:OK' -and (Test-Path "$oc\workspace\today.md") -and (Made) -like '2026-01-02*') $o
}
