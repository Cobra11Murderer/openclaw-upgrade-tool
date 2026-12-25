# What doctor --fix said: the notes that ask something of the user, out of the tool's own run log.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'doctor-notes'; . ([scriptblock]::Create((Get-ScriptText 'doctorNotesSrc'))); $log = "$h\runs.log"
    # A box as doctor draws it, $Wide characters wide.
    $box = { param([string]$Title, [string[]]$Text, [int]$Wide = 60)
        "o  $Title $('-' * ($Wide - $Title.Length))+"; "|$(' ' * ($Wide + 3))|"; $Text | ForEach-Object { "|  $("$_".PadRight($Wide))|" }; "|$(' ' * ($Wide + 3))|"; "+$('-' * ($Wide + 3))+"; '|' }
    $job = { & $box 'Cron' @('Access review (nothing was changed).', "$($args[0]) automation will lose access at the next run:", '- morning-news (36d6e800-827e-4857-b7fd-d4f2b4055499): this.', '  And a tool that it had until now', 'Short line.', 'Another.') }
    $build = { & $box 'Doctor warnings' @('Plugin runtime compatibility: [some-rule] @x/y@1.2.3', 'dist/a.js:1:20 (Function): this plugin was not built so well.', 'Compiled hosts could not take it.', 'Plugin runtime compatibility: [some-rule] @x/z@1.2.3 dist/b.js:4', '(fetch): use another one.') }
    $disk = { & $box 'Disk space' @("$($args[0]) GB are free.") }
    $write = { param([object[]]$Runs) $o = @(); foreach ($r in $Runs) { $o += "$($r[0])  ==== $($r[1]) ===="; $o += @($r[2] | ForEach-Object { "$($r[0])    $_" }); $o += "$($r[0])  ==== finished: fine ====" }; Set-Content $log $o -Encoding UTF8 }

    $first = @('2026-12-19 10:56:51', 'Upgrade Now started (target: 2026.12.16)', @(@('Doctor: startup') + (& $job 1) + (& $disk 80) + (& $build)))
    & $write @(, $first); $d = Get-LastDoctorNotes $log; $n = @($d.Notes)
    Check 'finds the run and its boxes' ($n.Count -eq 3 -and $d.Latest -and $d.What -eq 'the upgrade to 2026.12.16' -and $d.At -eq [datetime]'2026-12-19T10:56:51') "$($n.Count) $($d.What) $($d.At)"
    Check 'one of them asks something, and comes first' (@($n | Where-Object { $_.Ask }).Count -eq 1 -and $n[0].Title -eq 'Cron' -and $n[0].Ask) (@($n | ForEach-Object { "$($_.Title)=$($_.Ask)" }) -join ' ')
    Check 'in plain words' ($n[0].Short -like 'A scheduled job may do less*' -and $n[0].Means) $n[0].Short
    Check 'broken lines are put together again' ($n[0].Text -match '(?m)^- morning-news \(36d6e800[^)]*\): this\. And a tool that it had until now\r?$' -and $n[0].Text -match '(?m)^Short line\.\r?$') $n[0].Text
    $x = @($n | Where-Object { $_.Title -eq 'Doctor warnings' })[0]; Check 'how a plugin is built asks nothing of the user' (-not $x.Ask -and $x.Text -notmatch 'dist/' -and $x.Short) "$($x.Ask) $($x.Text)"
    Check 'the first run there is: nothing counts as new' (-not @($n | Where-Object { $_.New }))

    & $write @($first, @('2026-12-22 07:41:53', 'Rollback to 2026.12.15 started (automatic)', @((& $job 2) + (& $disk 71) + (& $box 'Tokens' @('- Warning: the token for the camera expires in 3 days.', '- Run: openclaw something')))), @('2026-12-22 09:00:00', 'Restart Gateway started', @('nothing')))
    $d = Get-LastDoctorNotes $log; $n = @($d.Notes)
    Check 'a later run without any does not hide them' ($d -and -not $d.Latest -and $d.What -eq 'the rollback to 2026.12.15') "$($d.What) $($d.Latest)"
    Check 'only what the run before did not say is new, whatever the numbers' (@($n | Where-Object { $_.New }).Title -join ',' -eq 'Tokens') (@($n | ForEach-Object { "$($_.Title)=$($_.New)" }) -join ' ')
    Check 'one that has no plain words says what doctor said' ($n[0].Title -eq 'Tokens' -and $n[0].Short -eq 'Warning: the token for the camera expires in 3 days.' -and -not $n[0].Means) "$($n[0].Title): $($n[0].Short)"

    # The same with real line-drawing characters, and what the tool writes after a run.
    $draw = @(& $job 1 | ForEach-Object { $_ -replace '^o  ', "$([char]0x25C7)  " -replace '^\|', "$([char]0x2502)" -replace '\|$', "$([char]0x2502)" -replace '-{4,}\+$', "$([string][char]0x2500 * 9)$([char]0x256E)" -replace '^\+-+.*$', "$([char]0x251C)$([string][char]0x2500 * 9)$([char]0x256F)" })
    & $write @($first, @('2026-12-23 08:00:00', 'Run Doctor started', $draw)); $d = Get-LastDoctorNotes $log
    Check 'reads real line-drawing characters too' (@($d.Notes).Count -eq 1 -and $d.Notes[0].Ask -and -not $d.Notes[0].New -and $d.What -eq "'Run Doctor'") "$(@($d.Notes).Count) $($d.What)"
    Import-Function 'upgrade-gui.ps1' 'Write-DoctorNotes'; $script:runLogFile = $log; $script:said = @(); function script:Append-Log($m) { $script:said += $m }
    & $write @($first, @('2026-12-24 08:00:00', 'Upgrade Now started (target: 2026.12.20)', @((& $job 1) + (& $box 'Tokens' @('The token has expired.')))))
    $new = @(Write-DoctorNotes)[-1]; Check 'after a run: how many, which ones are new' ($new -eq 1 -and $said.Count -eq 3 -and $said[0] -like 'Doctor left 2 notes worth a look (1 new since the last time)*' -and $said[1] -eq '  - The token has expired. (new)' -and $said[2] -like '  - A scheduled job*' -and $said[2] -notlike '*(new)') ($said -join ' / ')
    $script:said = @(); & $write @($first, @('2026-12-25 08:00:00', 'Upgrade Now started (target: 2026.12.21)', @('nothing'))); Check 'and nothing if this run had none' (@(Write-DoctorNotes)[-1] -eq 0 -and -not $said) ($said -join ' / ')
    $script:said = @(); & $write @(, @('2026-12-25 08:00:00', 'Upgrade Now started (target: 2026.12.21)', @(& $disk 5))); Check 'or none that asks something' (@(Write-DoctorNotes)[-1] -eq 0 -and -not $said) ($said -join ' / ')

    # Notes the user has hidden: gone from the count for as long as doctor says the same.
    $again = { param([string[]]$More) & $write @($first, @('2026-12-24 08:00:00', 'Upgrade Now started (target: 2026.12.20)', @((& $job 7) + $More))) }
    $token = & $box 'Tokens' @('The token has expired.'); & $again $token; $k = @((Get-LastDoctorNotes $log).Notes | Where-Object { $_.Title -eq 'Cron' })[0].Key; Set-HiddenNote $log $k $true
    $n = @((Get-LastDoctorNotes $log).Notes); $script:said = @(); $new = @(Write-DoctorNotes)[-1]
    Check 'a hidden note is not counted or mentioned' ($n[0].Title -eq 'Tokens' -and @($n | Where-Object { $_.Hidden }).Title -eq 'Cron' -and @($n | Where-Object { $_.Ask }).Count -eq 1 -and $new -eq 1 -and $said.Count -eq 2 -and $said[0] -like 'Doctor left 1 note worth a look*') "$($said -join ' / ')"
    Check 'only a fingerprint of it is kept' ((Get-Content "$h\doctor-notes-hidden.json" -Raw) -match '^\["[0-9a-f]{24}"\]\s*$') (Get-Content "$h\doctor-notes-hidden.json" -Raw)
    & $write @($first, @('2026-12-24 08:00:00', 'Upgrade Now started (target: 2026.12.20)', @(& $box 'Cron' @('Access review (nothing was changed).', '1 automation will lose access at the next run:', '- evening-news: this.'))))
    $n = @((Get-LastDoctorNotes $log).Notes); Check 'the same about another job shows up again' ($n[0].Ask -and -not $n[0].Hidden) "$($n[0].Short)"
    & $again $token; $t = @((Get-LastDoctorNotes $log).Notes | Where-Object { $_.Title -eq 'Tokens' })[0].Key; Set-HiddenNote $log $t $true; Set-HiddenNote $log $t $true; Set-HiddenNote $log $k $false
    $n = @((Get-LastDoctorNotes $log).Notes); Check 'and one can be shown again, the others stay hidden' (@($n | Where-Object { $_.Hidden }).Title -eq 'Tokens' -and $n[0].Title -eq 'Cron' -and $n[0].Ask) (@($n | ForEach-Object { "$($_.Title)=$($_.Ask)/$($_.Hidden)" }) -join ' ')
    Set-Content "$h\doctor-notes-hidden.json" 'nonsense'; Check 'a damaged list hides nothing' (@((Get-LastDoctorNotes $log).Notes | Where-Object { $_.Ask }).Count -eq 2)
    Remove-Item $log; Check 'no log yet: no error' (-not (Get-LastDoctorNotes $log))
}
