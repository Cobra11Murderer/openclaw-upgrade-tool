# Upgrade and roll-back: the new version is made ready while the gateway runs, then the two change places.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $Name = 'upgrade'; $port = 18931; . "$PSScriptRoot\upgrade-setup.ps1"

    New-Item -ItemType Directory -Force "$pkg\docs\cli" | Out-Null; Set-Content "$pkg\docs\cli\backup.md" 'Use `--exclude-migration-backups` to omit them.'
    $env:FAKE_DOCTOR = 'slow'; $o = Upgrade '2026.12.17'; $env:FAKE_DOCTOR = ''
    Check 'upgraded' ($o -match '__RESULT__:OK' -and $o -match 'Installed: OpenClaw 2026\.12\.17' -and (Version) -eq '2026.12.17' -and $o -notmatch 'ERROR') $o
    Check 'which channels are connected is noted before it goes offline' ($o -match '(?s)Connected now: Discord\..*already before this run: Slack \(The token was refused\).*__CHANNELS__:\[\{[^\]]*discord/default[^\]]*\}\].*Stopping the gateway') $o
    Check 'npm ran while the gateway did, next to the current version' ((Installs) -join '|' -eq "2026.12.17 $npm\.openclaw-next running") ((Installs) -join '|')
    Check 'its launchers are the new ones' ((Get-Content "$npm\openclaw.cmd") -eq 'launcher of 2026.12.17' -and (Get-Content "$npm\openclaw") -eq 'launcher of 2026.12.17')
    Check 'the version before is kept, with its launchers, and nothing else' ((Version "$kept\node_modules\openclaw") -eq '2026.12.16' -and (Get-Content "$kept\openclaw.ps1") -eq 'launcher of 2026.12.16' -and (Left) -eq '.openclaw-previous' -and $o -match 'OpenClaw 2026\.12\.16 is kept') (Left)
    Check 'a backup was made' (@(Get-ChildItem $b -Filter '*.tar.gz').Count -eq 1 -and $o -match 'Backup OK' -and (Get-Content "$h\backup-args.txt") -match ' --verify --exclude-migration-backups$') (Get-Content "$h\backup-args.txt")
    Check 'the gateway and the watchdog run again' ((Up) -and (& $watched))
    $first = @($script:when.Keys | Where-Object { $_ -match 'First look' })[0]; $second = @($script:when.Keys | Where-Object { $_ -match 'Doctor changes -' })[0]
    Check "doctor's lines show as they come" ($first -and $second -and $script:when[$second] - $script:when[$first] -ge 8) "$($script:when[$first]) / $($script:when[$second])"
    Check 'and where it was quiet is said' ($o -match "openclaw doctor --fix took (\d\d s|\d+m \d\ds)\. Longest without a word: (\d\d s|\d+m \d\ds) before 'o Doctor changes") $o
    Check 'and once only' (([regex]::Matches($o, 'Moved the database')).Count -eq 1)
    Check 'where the time went, and how long it was offline' ($o -match 'Where the time went: backup .*doctor --fix (\d\d s|\d+m \d\ds)' -and $o -notmatch 'Where the time went:[^\r\n]* 0 s' -and $o -match '__OFFLINE__:\S') $o

    Check 'a watchdog that does not know better is switched off meanwhile' ((Get-Content "$h\at-work.txt") -eq 'nothing')
    Copy-Script 'gateway-watchdog.ps1' "$oc\gateway-watchdog.ps1"; $o = Upgrade '2026.12.16'
    Check 'one that does is told what is going on, until it is done' ((Get-Content "$h\at-work.txt") -match 'the switch to OpenClaw 2026\.12\.16' -and -not (Test-Path "$oc\upgrade-tool-at-work.json") -and (& $watched)) (Get-Content "$h\at-work.txt")
    Check 'back to the kept version: without npm' ($o -match '__RESULT__:OK' -and (Version) -eq '2026.12.16' -and @(Installs).Count -eq 1 -and $o -match 'nothing to download') $o
    Check 'now the newer one is kept' ((Version "$kept\node_modules\openclaw") -eq '2026.12.17' -and (Left) -eq '.openclaw-previous' -and (Get-Content "$npm\openclaw.cmd") -eq 'launcher of 2026.12.16') (Left)
    $o = Upgrade '2026.12.18'
    Check 'on to a third version: only the one before is kept' ($o -match '__RESULT__:OK' -and (Version) -eq '2026.12.18' -and (Version "$kept\node_modules\openclaw") -eq '2026.12.16' -and (Left) -eq '.openclaw-previous') (Left)
    $env:FAKE_DOCTOR = 'starts'; $o = Upgrade '2026.12.18'; $env:FAKE_DOCTOR = ''
    Check 'a gateway that doctor has started is not started a second time' ($o -match 'Doctor has already started the gateway again' -and $o -notmatch 'Starting scheduled task' -and (Up)) $o
    Check 'the same version again: the one kept before stays' ($o -match '__RESULT__:OK' -and (Version) -eq '2026.12.18' -and (Version "$kept\node_modules\openclaw") -eq '2026.12.16' -and (Left) -eq '.openclaw-previous') $o
    $k = Read-Json "$kept\kept.json"; $k.node = '8'; Save-Json $k "$kept\kept.json"; $n = @(Installs).Count; $env:FAKE_DOCTOR = 'steps'; $o = Upgrade '2026.12.16'; $env:FAKE_DOCTOR = ''
    Check 'kept under another major Node.js: installed anew' ($o -match '__RESULT__:OK' -and @(Installs).Count -eq $n + 1 -and (Version) -eq '2026.12.16') $o
    . ([scriptblock]::Create((Get-ScriptText 'upgradeHistorySrc'))); $e = @(Read-UpgradeHistory)[-1]; Check "doctor's own steps: which took longest, in plain words" ($o -match "openclaw doctor --fix took .*The longest steps: settings and plugin updates (\d\d s|\d+m \d\ds)\." -and $o -notmatch 'Longest without a word' -and @($e.steps.doctorSteps).Count -eq 1 -and $e.steps.doctorSteps[0].name -eq 'settings and plugin updates' -and [int]$e.steps.doctorSteps[0].sec -ge 11) "$($e | ConvertTo-Json -Compress -Depth 5)"
}
