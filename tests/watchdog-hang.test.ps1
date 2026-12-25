# A hung watchdog run must not keep the next ones from working, and old tasks are switched off VBScript.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'hang'; $mx = "Global\OCUT-WD-$PID"
    $stub = "`$m = New-Object Threading.Mutex(`$false, '$mx'); [void]`$m.WaitOne(); Set-Content '$h\held.txt' `$PID; Start-Sleep 600"
    function Try-Hang($name, $path, $extra, $age, $expect, $limit = 0.1) {   # minutes; 10 for real
        Remove-Item "$h\held.txt" -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null; Set-Content $path $stub
        $p = Start-Process $ThisHost -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$path`"$extra" -PassThru -WindowStyle Hidden; [void]$script:procs.Add($p)
        while (-not (Test-Path "$h\held.txt")) { Start-Sleep -Milliseconds 100 }; Start-Sleep $age
        Initialize-Watchdog @{ '.TotalMinutes -lt 10) { continue }' = ".TotalMinutes -lt $limit) { continue }" }; Remove-Item $script:wdState -ErrorAction SilentlyContinue
        $r = Invoke-Watchdog 18949
        Check $name ($p.HasExited -eq $expect -and (Test-Path $script:wdState) -eq $expect -and ($r.Log -match 'WATCHDOG: ended') -eq $expect) "ended $($p.HasExited)"; Stop-Server $p
    }
    # Invoke-Watchdog passes switches; the real task doesn't, and only a run without any is ever ended.
    $wd = "$h\.openclaw\gateway-watchdog.ps1"
    Try-Hang 'a stuck run is ended, and this one does its work' $wd '' 9 $true
    Try-Hang 'a run that just started is left alone' $wd '' 0 $false 10
    Try-Hang 'a snapshot the tool asked for is left alone' $wd ' -SnapshotOnly' 9 $false
    Try-Hang 'the same script elsewhere is left alone' "$h\other\gateway-watchdog.ps1" '' 9 $false

    . ([scriptblock]::Create((Get-ScriptText 'speedSrc'))); Import-Function 'upgrade-gui.ps1' 'Update-WatchdogTaskAction'; function script:Log($m) {}; $script:watchdogTaskName = "OCUT switch $PID"; $script:tasks += $script:watchdogTaskName; $base = $wd -replace '\.ps1$', ''
    function Old($arg) { Register-ScheduledTask -TaskName $script:watchdogTaskName -Action (New-ScheduledTaskAction -Execute 'wscript.exe' -Argument $arg) -Trigger (New-ScheduledTaskTrigger -Once -At (Get-Date).AddDays(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)) -Settings (New-ScheduledTaskSettingsSet -Hidden -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries) -Force | Out-Null }
    function Now { $t = Get-ScheduledTask -TaskName $script:watchdogTaskName; "$(Split-Path $t.Actions[0].Execute -Leaf) $($t.Settings.ExecutionTimeLimit) $($t.Triggers[0].Repetition.Interval) $($t.State)" }
    Old "`"$base.vbs`""; Update-WatchdogTaskAction; Check 'an old task is switched over, schedule kept' ((Now) -eq 'conhost.exe PT10M PT5M Ready') (Now)
    Old "`"$base.vbs`""; Disable-ScheduledTask -TaskName $script:watchdogTaskName | Out-Null; Update-WatchdogTaskAction; Check 'one that was turned off stays off' ((Now) -eq 'conhost.exe PT10M PT5M Disabled') (Now)
    Old '"C:\somewhere\my-own.vbs"'; Update-WatchdogTaskAction; Check "someone's own launcher is left alone" ((Now) -like 'wscript.exe PT72H*') (Now)
}
