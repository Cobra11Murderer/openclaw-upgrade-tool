# The low-disk warning.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Function 'gateway-watchdog.ps1' 'Get-DiskLevel', 'Get-DiskTrend', 'Get-FolderGB', 'Get-ClearableSpace'
    foreach ($c in @(@(30, 10, 0, 0), @(9.9, 10, 0, 1), @(4.3, 10, 1, 1), @(1.9, 10, 1, 2), @(2.5, 10, 2, 2), @(3.5, 10, 2, 1), @(11, 10, 1, 1), @(12.5, 10, 1, 0), @(0.5, 0, 0, 0), @(0.8, 1, 0, 2))) { $g = Get-DiskLevel $c[0] $c[1] $c[2]; Check "$($c[0]) GB free, limit $($c[1]), level before $($c[2]): level $($c[3])" ($g -eq $c[3]) "got $g" }
    $now = [datetime]'2026-01-10 09:00'
    Check 'trend: a week ago' ((Get-DiskTrend @('2026-01-01,40.0', '2026-01-03,29.2', '2026-01-09,6.0') 4.3 $now) -eq '; it was 29 GB a week ago')
    Check 'trend: yesterday' ((Get-DiskTrend @('2026-01-09,16.0', '2026-01-10,4.3') 4.3 $now) -eq '; it was 16 GB yesterday')
    Check 'trend: nothing to say' ((Get-DiskTrend @('2026-01-04,4.6') 4.3 $now) -eq '' -and (Get-DiskTrend @() 4.3 $now) -eq '')
    $h = New-TestHome 'disk'; Initialize-Watchdog; [void](Start-Server 18944); [void](Start-Server 18945 $script:posts); Set-Webhook 18945; Set-WatchdogState
    $big = { param($p, $mb) New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null; $s = [IO.File]::Create($p); $s.SetLength($mb * 1MB); $s.Close() }
    & $big "$h\AppData\Local\npm-cache\_cacache\a.bin" 300; & $big "$h\OpenClawBackups\b.tar.gz" 150; & $big "$h\.openclaw-before-restore-2026-01-01_000000\c.bin" 200
    $c = @(Get-ClearableSpace); Check 'finds what could be cleared, biggest first' ($c.Count -eq 3 -and $c[0].Name -like 'npm*' -and $c[1].Name -like '*before-restore*' -and $c[2].Name -eq 'OpenClaw backups') "$($c.Name -join '; ')"
    $r = Invoke-Watchdog 18944 'x' '-LowDiskGB 500000'
    Check 'warns once it is under the limit' ($r.Log -match 'DISK: .* Only [\d.,]+ GB free' -and $r.Log -match 'toast: Drive .* is getting full' -and $r.Posts -match 'You could clear: npm') $r.Log
    $r = Invoke-Watchdog 18944 'x' '-LowDiskGB 500000'; Check 'once, not every 5 minutes' ($r.Log -notmatch 'DISK' -and -not $r.Posts)
    Save-Json @{ lowDiskGB = 0 } "$h\.openclaw\upgrade-tool-watchdog.json"; Set-WatchdogState; $r = Invoke-Watchdog 18944 'x' '-LowDiskGB -1'; Check 'off when set to 0' ($r.Log -notmatch 'DISK')
    Check 'keeps one line a day' (@(Get-Content "$h\.openclaw\logs\disk-history.csv").Count -eq 2)
}
