# Going back after an upgrade that changed the databases: the older version can't read them, so the data from
# before the upgrade goes back together with it, or nothing does.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $Name = 'upgrade-back'; $port = 18929; . "$PSScriptRoot\upgrade-setup.ps1"
    . ([scriptblock]::Create((Get-ScriptText 'upgradeHistorySrc')))
    $db = "$oc\agents\main\agent\openclaw-agent.sqlite"; New-Item -ItemType Directory -Force (Split-Path $db), "$oc\workspace" | Out-Null; Copy-Script 'openclaw-backup.ps1' "$oc\openclaw-backup.ps1"
    function Set-Db([int]$Format, [string]$More = '') { Remove-Item $db -ErrorAction SilentlyContinue; $null = Invoke-NodeScript "const d = new (require('node:sqlite').DatabaseSync)(process.argv[2]); d.exec(process.argv[3]); d.close()" @($db, "create table chats(t text); insert into chats values('today'); $More pragma user_version=$Format") }
    function Format { [int](Get-DatabaseFloors).agent }
    $back = Get-ScriptText 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'packageSwapSrc', 'upgradeHistorySrc', 'channelSrc', 'pluginFitSrc', 'restoreJobScriptText'
    foreach ($r in $changes) { $back = $back.Replace($r[0], $r[1]) }
    $back = (Add-DirectStart $back $h).Replace('Wait-GatewayPort 240 240', 'Wait-GatewayPort ([int]$env:OCUT_WAIT) ([int]$env:OCUT_WAIT)'); $env:OCUT_WAIT = 240
    function Back([string]$Archive, [string]$To) { Invoke-Job $back @($Archive, "$oc\openclaw-backup.ps1", $task, $false, $false, $To) }
    function Aside { @(Get-ChildItem $h -Force -Directory | Where-Object { $_.Name -match '^(OpenClawRestore-|\.openclaw-before-restore-)' } | ForEach-Object { $_.FullName }) }

    Set-Db 47; $o = Upgrade '2026.12.17'; Set-Content "$oc\workspace\notes.md" 'before'
    Check 'same format: going back needs no old data' ($o -match '__RESULT__:OK' -and (Get-RollbackPlan '2026.12.16').Needed -eq 'no') $o
    $env:FAKE_DOCTOR = 'migrate'; $o = Upgrade '2026.12.18'; $e = @(Read-UpgradeHistory)[-1]
    Check 'the upgrade says that it changed the databases' ($o -match '__RESULT__:OK' -and (Format) -eq 48 -and $o -match "OpenClaw 2026\.12\.17 can't read them any more\. If you roll back to it, its data") $o
    Check 'and writes down what going back takes' ($e.kind -eq 'upgrade' -and $e.from -eq '2026.12.17' -and $e.to -eq '2026.12.18' -and (Test-Path $e.backup) -and $e.support.agent -eq 47 -and $e.up -and $e.offlineSec -gt 0) ($e | ConvertTo-Json -Compress)
    Check 'how long upgrades take it offline' ((Get-UsualOffline).Count -eq 2 -and (Get-UsualOffline).Last -eq $e.offlineSec)
    $p = Get-RollbackPlan '2026.12.17'; Check 'the plan: with the data, from the backup of that upgrade' ($p.Needed -eq 'yes' -and $p.Backup -eq $e.backup -and $p.Why -match 'need format 48 now, and it knows up to 47' -and $p.At) "$p"

    [void](Up); $id = Get-Content "$h\gateway.pid"; $o = Upgrade '2026.12.17'
    Check 'only the program: refused before anything is stopped' ($o -match '__RESULT__:FAIL' -and $o -match "can't read today's data" -and (Version) -eq '2026.12.18' -and (Get-Content "$h\gateway.pid") -eq $id -and (Version "$kept\node_modules\openclaw") -eq '2026.12.17' -and (& $watched)) $o

    Set-Content "$oc\workspace\notes.md" 'today'; Set-Content "$oc\today.txt" 'today'; Remove-Item "$h\gateway-works"; $env:OCUT_WAIT = 6; $o = Back $p.Backup '2026.12.17'; Set-Content "$h\gateway-works" 1; $env:OCUT_WAIT = 240
    Check "it doesn't come up: today's version and data are back" ($o -match '__RESULT__:FAIL' -and $o -match 'Everything is as it was before' -and (Version) -eq '2026.12.18' -and (Format) -eq 48 -and (Get-Content "$oc\openclaw.json") -eq '{}' -and @(Aside).Count -eq 0) $o
    Check 'and the older version is still kept' ((Version "$kept\node_modules\openclaw") -eq '2026.12.17' -and (Left) -eq '.openclaw-previous' -and (Get-Content "$npm\openclaw.cmd") -eq 'launcher of 2026.12.18' -and (& $watched)) (Left)

    & $NodeExe "$h\start-gateway.js"; [void](Up); $o = Back $p.Backup '2026.12.17'
    Check 'back to the version and its data' ($o -match '__RESULT__:OK' -and (Version) -eq '2026.12.17' -and (Format) -eq 47 -and (Up) -and (& $watched) -and $o -match '__OFFLINE__:\S' -and $o -notmatch 'ERROR') $o
    Check 'which channels were connected is noted before it goes offline' ($o -match '(?s)Connected now: Discord\..*__CHANNELS__:\[\{[^\]]*discord/default[^\]]*\}\].*Stopping the gateway' -and $o -match 'already before this run: Slack') $o
    $a = @(Aside); Check "today's data is set aside, the workspace stays as it is" ($a.Count -eq 1 -and (Test-Path "$($a[0])\agents\main\agent\openclaw-agent.sqlite") -and (Get-Content "$oc\workspace\notes.md") -eq 'today') ($a -join ', ')
    $e = @(Read-UpgradeHistory)[-1]; Check 'without a download, and the newer version is kept now' ($o -match 'nothing to download' -and (Version "$kept\node_modules\openclaw") -eq '2026.12.18' -and $e.kind -eq 'rollback' -and $e.data -and $e.to -eq '2026.12.17') ($e | ConvertTo-Json -Compress)

    # And forward again: what was set aside needs the newer version, so both come back.
    $s = @(Get-SetAside)[0]; $n = Get-SetAsideNeeds $s "$npm\node_modules\openclaw"; Check 'what was set aside needs the newer version' ($s.Version -eq '2026.12.18' -and $s.By -eq 'rollback' -and $n.Version -eq '2026.12.18' -and $n.Why -match 'format 48') "$s / $n"
    $o = Back $s.Path ''; Check 'without it: refused, nothing stopped' ($o -match '__RESULT__:FAIL' -and $o -match "2026\.12\.17 can't read it" -and $o -notmatch 'Stopping the gateway' -and (Test-Path "$($s.Path)\agents")) $o
    $o = Back $s.Path '2026.12.18'; $e = @(Read-UpgradeHistory)[-1]; $s2 = @(Get-SetAside)
    Check 'both come back, without a download' ($o -match '__RESULT__:OK' -and $o -match 'nothing to download' -and (Version) -eq '2026.12.18' -and (Format) -eq 48 -and (Up) -and (& $watched) -and $e.kind -eq 'upgrade' -and $e.to -eq '2026.12.18' -and -not $e.backup) "$($e | ConvertTo-Json -Compress) / $o"
    Check "the older data is set aside now, and going back finds the backup again" ($s2.Count -eq 1 -and $s2[0].Version -eq '2026.12.17' -and $s2[0].Path -ne $s.Path -and (Get-RollbackPlan '2026.12.17').Backup -eq $p.Backup) "$s2"

    # A gateway that was ended in the middle leaves its last changes in the journal next to the database.
    Remove-Item "$db*" -Force; $null = Invoke-NodeScript "const { DatabaseSync } = require('node:sqlite'), f = process.argv[2]; let d = new DatabaseSync(f); d.exec('pragma journal_mode=wal; create table chats(t text); pragma user_version=47'); d.close(); d = new DatabaseSync(f); d.exec('pragma wal_autocheckpoint=0; pragma user_version=48'); process.kill(process.pid, 'SIGKILL')" @($db)
    $was = @(Get-ChildItem "$db*" | ForEach-Object { "$($_.Name) $((Get-FileHash $_.FullName).Hash)" }); $temp = { @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'openclaw-tool-*').Count }; $n = & $temp; $f = Format
    Check 'a format change that is only in the journal counts, and nothing is touched' ($f -eq 48 -and $was.Count -eq 3 -and -not (Compare-Object $was @(Get-ChildItem "$db*" | ForEach-Object { "$($_.Name) $((Get-FileHash $_.FullName).Hash)" })) -and (& $temp) -eq $n) "$f / $($was.Count)"
    Remove-Item "$db*" -Force

    # A newer format that older versions can still read: the database says so itself.
    Set-Db 48 "create table schema_meta(meta_key text, min_reader integer); insert into schema_meta values('primary', 43);"
    Check 'a newer format that says older versions may read it: no old data needed' ((Format) -eq 43 -and (Get-RollbackPlan '2026.12.16' ([pscustomobject]@{ state = 42; agent = 47 })).Needed -eq 'no')
    # No record of that upgrade: the newest backup of that version or an older one.
    Set-Db 48; Remove-Item (Get-UpgradeHistoryFile); Remove-Item "$b\*"; $x = New-Backup '2026-01-02T04-00-00.000-06-00' '2026.12.15'; Start-Sleep -Milliseconds 50; [void](New-Backup '2026-01-03T04-00-00.000-06-00' '2026.12.18')
    $p = Get-RollbackPlan '2026.12.16' ([pscustomobject]@{ state = 42; agent = 47 }); Check 'without a record: the newest backup that version can read' ($p.Needed -eq 'yes' -and $p.Backup -eq $x) "$p"
    $p = Get-RollbackPlan '2026.12.14' ([pscustomobject]@{ state = 42; agent = 47 }); Check 'or none' ($p.Needed -eq 'yes' -and -not $p.Backup) "$p"
    $o = Back (Get-ChildItem $b | Sort-Object Name | Select-Object -Last 1).FullName '2026.12.16'; Check 'a backup from a newer version: refused' ($o -match '__RESULT__:FAIL' -and $o -match 'newer than 2026\.12\.16' -and $o -match 'Nothing was changed') $o
}
