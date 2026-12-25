# Making a backup, proving it can be restored, the second copy, and tidying up.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'backup'; $b = "$h\OpenClawBackups"; $nas = "$Root\nas"; New-Item -ItemType Directory -Force $nas | Out-Null
    $bk = "$h\.openclaw\openclaw-backup.ps1"; Copy-Script 'openclaw-backup.ps1' $bk
    function Run { @(& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $bk @args) }
    function Status { Read-Json "$h\.openclaw\upgrade-tool-backup-status.json" }
    function Settings($v) { Save-Json $v "$h\.openclaw\upgrade-tool-backup.json" }
    function Names($dir) { @(Get-ChildItem "$dir\*.tar.gz" | Sort-Object Name | ForEach-Object { $_.Name }) }
    function Why($o) { "$(@($o -match "can't be restored|FAILED")[0])" }
    foreach ($d in 1, 2, 3) { $p = New-Backup "2026-01-0${d}T04-00-00.000-06-00"; (Get-Item -LiteralPath $p).LastWriteTime = [datetime]"2026-01-0$d 04:00" }
    Set-Content "$b\my own notes.txt" 'x'; Set-Content "$nas\holiday.jpg" 'x'

    Settings @{ enabled = $true; keep = 3; test = $true; copyTo = $nas }; $o = Run
    Check 'made, tested, copied, oldest deleted' ($o[-1] -eq '__BACKUP__:ok' -and (Names $b).Count -eq 3 -and (Names $nas).Count -eq 3 -and -not (Test-Path "$b\2026-01-01*")) "$($o -join ' / ')"
    Check 'an OpenClaw that may not know the option is not given it' ((Get-Content "$h\backup-args.txt") -notmatch 'exclude')
    Check 'every database opened' ("$o" -match '\d+ files unpacked, 2 of 2 databases opened')
    Check 'other files left alone' ((Test-Path "$b\my own notes.txt") -and (Test-Path "$nas\holiday.jpg"))
    Rename-Item $nas 'nas-off'; Start-Sleep 1; $o = Run
    Check 'second folder offline: backup kept, copy reported' ($o[-1] -eq '__BACKUP__:copyfail' -and (Status).lastOk -and (Status).copyOk -eq $false -and -not (Status).error) (Status).copyError
    Rename-Item "$Root\nas-off" 'nas'; Start-Sleep 1; $o = Run
    Check 'back online: catches up' ($o[-1] -eq '__BACKUP__:ok' -and ((Names $b) -join '') -eq ((Names $nas) -join '')) "$((Names $b) -join ' ') / $((Names $nas) -join ' ')"

    $before = (Names $b) -join ''; $env:FAKE_MODE = 'fail'; $o = Run
    Check 'openclaw refuses: its reason is kept, nothing deleted' ($o[-1] -eq '__BACKUP__:fail' -and (Status).error -like 'Invalid config at C:\x*' -and ((Names $b) -join '') -eq $before) (Status).error
    $ok = "$((Status).lastOk)"; $env:FAKE_MODE = 'baddb'; $o = Run
    Check 'a damaged database counts as failed' ($o[-1] -eq '__BACKUP__:fail' -and "$((Status).lastOk)" -eq $ok -and (Status).error -match 'damaged|opened') (Status).error
    Check 'and the old ones are kept' ((Names $b).Count -eq 4); $env:FAKE_MODE = ''
    foreach ($m in 'cut', 'noconfig', 'pg', 'flip') { $p = New-Backup '2026-02-01T00-00-00.000-06-00' '2026.12.16' $m; $o = Run -Test $p; Check "the restore test catches: $m" ($o[-1] -eq '__BACKUP__:fail') (Why $o); Remove-Item -LiteralPath $p }
    $p = New-Backup '2026-02-02T00-00-00.000-06-00'; $r = $p -replace '2026-02-02', '2026-02-03'; Rename-Item -LiteralPath $p ([IO.Path]::GetFileName($r)); $o = Run -Test $r
    Check 'the restore test catches: renamed' ($o[-1] -eq '__BACKUP__:fail') (Why $o); Remove-Item -LiteralPath $r
    Settings @{ keep = 3; copyTo = "$h\.openclaw\inside" }; [void](Run); Check 'second folder inside .openclaw refused' ((Status).copyError -match "can't be inside") (Status).copyError
    Settings @{ keep = 3; copyTo = "$b\" }; [void](Run); Check 'same folder twice refused' ((Status).copyError -match 'same as the first') (Status).copyError
    Settings @{ keep = 2 }; $old = (Names $b)[0]; Set-Content "$h\.openclaw\logs\upgrade-history.jsonl" "{`"id`":`"1`",`"kind`":`"upgrade`",`"backup`":`"C:\\x\\$old`"}"; $o = Run
    Check 'the backup from before the last upgrade is never tidied up' ((Names $b).Count -eq 3 -and (Names $b)[0] -eq $old -and "$o" -match "Keeping $([regex]::Escape($old)) too") "$((Names $b) -join ' ')"
    $big = "$b\2026-12-31T04-00-00.000-06-00-openclaw-backup.tar.gz"; [IO.File]::Create($big).Close(); & fsutil.exe sparse setflag $big | Out-Null; $f = [IO.File]::OpenWrite($big); $f.SetLength(4TB); $f.Close(); (Get-Item $big).LastWriteTime = (Get-Date).AddMinutes(5)
    Settings @{ keep = 3 }; $o = Run; Check 'too little space: refused up front' ($o[-1] -eq '__BACKUP__:fail' -and (Status).error -match '^only .* GB free') (Status).error; Remove-Item $big
    $m = New-Object Threading.Mutex($false, "Global\OCUT-BK-$PID"); [void]$m.WaitOne(); $o = Run; $m.ReleaseMutex(); Check 'one at a time' ($o[-1] -eq '__BACKUP__:busy')

    $doc = "$env:APPDATA\npm\node_modules\openclaw\docs\cli"; New-Item -ItemType Directory -Force $doc | Out-Null; Set-Content "$doc\backup.md" 'Use `--exclude-migration-backups` to omit them.'
    $o = Run; Check 'one that knows it leaves out its old database copies' ($o[-1] -eq '__BACKUP__:ok' -and (Get-Content "$h\backup-args.txt") -match ' --json --exclude-migration-backups$') (Get-Content "$h\backup-args.txt")
    Settings @{ keep = 3; copyTo = $nas }; $j = "$(Run -List)" | ConvertFrom-Json
    Check 'the list knows what was tested' (@($j.backups).Count -ge 3 -and $j.secondReachable -and @($j.backups | Where-Object { $_.Tested -eq $true }).Count -ge 1)
    $u = "$(@(Run -Unpack "$b\$((Names $b)[-1])" -To "$Root\unpacked")[-1])" | ConvertFrom-Json
    Check 'unpacks odd names and very long paths' ($u.ok -and (Test-Path "$($u.stateDir)\openclaw.json") -and @($u.links).Count -eq 2 -and [IO.Directory]::GetFiles("\\?\$($u.stateDir)\workspace", '*', 'AllDirectories').Count -eq 4) "$($u.error)"
    Check 'no test folders left behind' (-not @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'openclaw-restore-test-*' | Where-Object { $_.CreationTime -gt (Get-Process -Id $PID).StartTime }).Count)
}
