# The watchdog tells when one of OpenClaw's own scheduled jobs keeps failing.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'watchdog-jobs'; Initialize-Watchdog; $port = 18931; [void](Start-Server $port "$h\gateway.txt"); [void](Start-Server 18932 $script:posts); Set-Webhook 18932; Set-WatchdogState
    function Ask([string]$Jobs, [string]$More = '-JobEveryMin 120') { $env:FAKE_JOBS = $Jobs; Invoke-Watchdog $port 'OCUT no such task' "$More -SlowProbeSec 40" }   # it always answers, on a jammed PC just later
    function Set-Earlier([int]$Min) { $s = Read-Json $script:wdState; $s.jobs.at = ([datetime]$s.jobs.at).AddMinutes(-$Min).ToString('s'); Save-Json $s $script:wdState }
    function Known { @((Read-Json $script:wdState).jobs.list | ForEach-Object { $_.name }) -join ',' }

    $r = Ask 'Morning brief=ok;Backup=fail 1 hiccup'; Check 'nothing to say while they work, or have failed once' ((Known) -eq '' -and $r.Log -notmatch 'JOB' -and -not $r.Posts -and (Read-Json $script:wdState).jobs.at) "$($r.Log)"
    $r = Ask 'Morning brief=fail 2 The model is gone.;Backup=ok'; Check 'not asked again within two hours' ($r.Log -notmatch 'JOB') "$($r.Log)"
    Set-Earlier 120; $r = Ask 'Morning brief=fail 2 The model is gone.;Backup=ok'
    Check 'keeps failing: told, with the reason' ($r.Log -match "JOB: 'Morning brief' has failed 2 times in a row: The model is gone\.(\r?\n|$)" -and $r.Log -match "toast: .*'Morning brief'" -and $r.Posts -match 'Morning brief' -and $r.Posts -match 'The model is gone' -and $r.Posts -notmatch 'was updated to' -and (Known) -eq 'Morning brief') "$($r.Log) / $($r.Posts)"
    Set-Earlier 120; $r = Ask 'Morning brief=fail 14 The model is gone.;Backup=ok'; Check 'once, however often it fails' (-not $r.Posts -and $r.Log -notmatch 'JOB' -and (Known) -eq 'Morning brief') "$($r.Log)"
    Set-Earlier 120; $r = Ask 'down'; $kept = Known; Set-Earlier 30; $r2 = Ask 'Morning brief=ok;Backup=ok'
    Check 'no answer: nothing changes, and it asks again in half an hour' ($r.Log -notmatch 'JOB' -and $kept -eq 'Morning brief' -and $r2.Log -match "JOB: 'Morning brief' works again" -and $r2.Posts -match 'works again' -and (Known) -eq '') "$($r.Log) / $kept / $($r2.Log)"

    # After an update of OpenClaw it doesn't wait for the two hours.
    $l = Get-Content -LiteralPath $script:wdLog; Set-Content -LiteralPath $script:wdLog (@("[$((Get-Date).AddMinutes(-20).ToString('yyyy-MM-dd HH:mm:ss'))] VERSION: OpenClaw 2026.12.16 -> 2026.12.17") + @($l | Where-Object { $_ }))
    $s = Read-Json $script:wdState; $s.jobs.version = '2026.12.1'; Save-Json $s $script:wdState; $r = Ask 'Morning brief=blocked;Backup=fail 5 no access;Clock=stopped'
    Check 'right after an update: all of them in one message, which names the update' (@($r.Log -split "`n" | Where-Object { $_ -match '\] JOB: ' }).Count -eq 3 -and @($r.Log -split "`n" | Where-Object { $_ -match 'toast: ' }).Count -eq 1 -and $r.Posts -match 'trouble with 3 scheduled jobs' -and $r.Posts -match 'has to be allowed again' -and $r.Posts -match 'was updated to 2026\.12\.17') "$($r.Log) / $($r.Posts)"
    Set-Earlier 120; $r = Ask 'Backup=fail 6 no access'; Check 'jobs that were removed are forgotten without a word' (-not $r.Posts -and (Known) -eq 'Backup') "$(Known) / $($r.Log)"
    Save-Json @{ checkChannels = $false; fullSpeed = $false } "$h\.openclaw\upgrade-tool-watchdog.json"; Set-Earlier 300; $r = Ask 'Backup=ok' '-JobEveryMin -1'; $k = Known
    Remove-Item "$h\.openclaw\upgrade-tool-watchdog.json"; $r2 = Ask 'Backup=ok' '-JobEveryMin -1'; Check 'Settings turn it off, and it is on without them' ($k -eq 'Backup' -and $r.Log -notmatch 'JOB' -and $r2.Log -match "JOB: 'Backup' works again") "$k / $($r.Log) / $($r2.Log)"
}
