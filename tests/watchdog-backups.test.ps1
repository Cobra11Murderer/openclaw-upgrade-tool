# Scheduled backups: when one is due, and what's said when it fails.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Function 'gateway-watchdog.ps1' 'Get-BackupSlot', 'Test-BackupDue'
    $w = [pscustomobject]@{ every = 'weekly'; day = 'Monday'; hour = 4 }; $d = [pscustomobject]@{ every = 'daily'; day = 'Monday'; hour = 4 }; $tue = [datetime]'2026-12-22 05:00'
    foreach ($c in @(@('weekly, on Tuesday', $w, $tue, '2026-12-21 04:00'), @('weekly, Monday 3:59', $w, '2026-12-21 03:59', '2026-12-14 04:00'), @('weekly, Monday 4:00', $w, '2026-12-21 04:00', '2026-12-21 04:00'), @('daily, before the hour', $d, '2026-12-22 03:00', '2026-12-21 04:00'), @('daily, after it', $d, $tue, '2026-12-22 04:00'))) { Check "last slot: $($c[0])" ((Get-BackupSlot $c[1] ([datetime]$c[2])) -eq [datetime]$c[3]) }
    $st = { param($ok, $try) [pscustomobject]@{ lastOk = $ok; lastAttempt = $try } }
    Check 'never backed up: due' (Test-BackupDue $w $null $tue); Check 'done since the slot: not due' (-not (Test-BackupDue $w (& $st '2026-12-21T04:03:00' '2026-12-21T04:01:00') $tue))
    Check 'failed an hour ago: wait' (-not (Test-BackupDue $w (& $st '2026-12-14T04:03:00' '2026-12-22T04:00:00') $tue)); Check 'failed 7 hours ago: again' (Test-BackupDue $w (& $st '2026-12-14T04:03:00' '2026-12-21T22:00:00') $tue)

    $h = New-TestHome 'scheduled'; Initialize-Watchdog; Copy-Script 'openclaw-backup.ps1' "$h\.openclaw\openclaw-backup.ps1"; [void](Start-Server 18951); [void](Start-Server 18952 $script:posts); Set-Webhook 18952; Set-WatchdogState
    Save-Json @{ enabled = $true; every = 'daily'; hour = 0; keep = 3; copyTo = "$Root\offline" } "$h\.openclaw\upgrade-tool-backup.json"; $log = "$h\.openclaw\logs\backup.log"; $status = "$h\.openclaw\upgrade-tool-backup-status.json"
    function Wait-Backup { $m = New-Object Threading.Mutex($false, "Global\OCUT-BK-$PID"); $until = (Get-Date).AddMinutes(3); while ((Get-Date) -lt $until) { Start-Sleep -Milliseconds 300; if ("$(Get-Content $log -Tail 1 -ErrorAction SilentlyContinue)" -match 'FAILED|Done in' -and $m.WaitOne(0)) { $m.ReleaseMutex(); return } }; throw "the backup didn't finish within 3 minutes; its log ends with: $(@(Get-Content $log -Tail 3 -ErrorAction SilentlyContinue) -join ' / ')" }
    $env:FAKE_MODE = 'fail'; $r = Invoke-Watchdog 18951; Check 'due: started' ($r.Log -match 'BACKUP: started') $r.Log; Wait-Backup
    $r = Invoke-Watchdog 18951; Check 'it failed: said, with the reason' ($r.Log -match 'toast: OpenClaw backup failed - Invalid config' -and $r.Posts -match 'OpenClaw backup failed' -and $r.Log -notmatch 'started') $r.Log
    $r = Invoke-Watchdog 18951; Check 'once' (-not $r.Log -and -not $r.Posts) $r.Log
    $env:FAKE_MODE = ''; $s = Read-Json $status; $s | Add-Member lastAttempt (Get-Date).AddHours(-7).ToString('o') -Force; Save-Json $s $status; Remove-Item $log
    $r = Invoke-Watchdog 18951; Check '7 hours later: tried again' ($r.Log -match 'BACKUP: started') $r.Log; Wait-Backup
    $r = Invoke-Watchdog 18951; Check 'worked, but the second copy did not: said' ($r.Log -match 'toast: OpenClaw backup: no second copy' -and $r.Posts -match 'no second copy') $r.Log
    $r = Invoke-Watchdog 18951; Check 'once too' (-not $r.Log -and -not $r.Posts) $r.Log
}
