# The watchdog waits while the tool is at work, and takes over when that was cut off.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'cut-off'; $port = 18934; $lock = "Global\OCUT-work-$PID"; $dog = "OCUT cut-off watchdog $PID"; New-TestTask $dog; $file = "$h\.openclaw\upgrade-tool-at-work.json"
    Initialize-Watchdog @{ 'Global\OpenClawUpgradeToolAtWork' = $lock }; [void](Start-Server 18933 $script:posts); Set-Webhook 18933
    $job = (Get-ScriptText 'invokeOpenClawCommandSrc').Replace('"OpenClaw Gateway Watchdog"', "`"$dog`"").Replace('Global\OpenClawUpgradeToolAtWork', $lock)
    # The tool, as a program of its own: it pauses the watchdog, and carries on when it's told to.
    Set-Content "$h\tool.ps1" ($job + "`r`n`$x = Suspend-GatewayWatchdog 'the switch to OpenClaw 2026.12.20'; Set-Content '$h\ready.txt' `$x; while (-not (Test-Path '$h\go.txt')) { Start-Sleep -Milliseconds 200 }; Resume-GatewayWatchdog; Set-Content '$h\done.txt' 1")
    function Wait-File([string]$Name) { for ($i = 0; $i -lt 300; $i++) { if (Test-Path "$h\$Name") { Start-Sleep -Milliseconds 100; return "$(Get-Content "$h\$Name")" }; Start-Sleep -Milliseconds 200 }; "no $Name" }
    function Start-Tool { Remove-Item "$h\ready.txt", "$h\go.txt", "$h\done.txt" -ErrorAction SilentlyContinue; $p = Start-Process $ThisHost -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$h\tool.ps1`"" -PassThru -WindowStyle Hidden; [void]$script:procs.Add($p); $script:said = Wait-File 'ready.txt'; $p }
    $on = { (Get-ScheduledTask -TaskName $dog).State -ne 'Disabled' }

    Set-WatchdogState @{ lastKnownUp = $false; downSince = (Get-Date).AddMinutes(-6).ToString('o') }
    $p = Start-Tool; $r = Invoke-Watchdog $port; Check 'while the tool is at work: waits, and stays switched on' ($script:said -eq 'True' -and (Test-Path $file) -and (& $on) -and -not $r.Log -and -not $r.Posts) "$($script:said) / $($r.Log)"
    Stop-Process -Id $p.Id -Force; [void]$p.WaitForExit(5000); $r = Invoke-Watchdog $port
    Check 'cut off: says so, and watches the gateway again' ($r.Log -match "CUT OFF: the switch to OpenClaw 2026\.12\.20 from \w+ \d+, .* didn't finish" -and $r.Log -match 'DOWN' -and $r.Posts -match 'The switch to OpenClaw 2026\.12\.20 didn' -and -not (Test-Path $file)) "$($r.Log) / $($r.Posts)"
    $r = Invoke-Watchdog $port; Check 'once' ($r.Log -notmatch 'CUT OFF') $r.Log
    # Diagnose & Fix offers to finish it, until such a run has gone through
    $note = "$h\.openclaw\upgrade-tool-cut-off.json"; $n = $(if (Test-Path $note) { Read-Json $note }); Check 'written down for Diagnose & Fix' ("$($n.what)" -eq 'the switch to OpenClaw 2026.12.20' -and [math]::Abs(((Get-Date) - [datetime]$n.at).TotalMinutes) -lt 10) "$($n.what) $($n.at)"
    Import-Function 'upgrade-gui.ps1' 'Clear-CutOff'; function script:Log($m) {}
    Clear-CutOff 'restart'; Clear-CutOff 'node'; $a = Test-Path $note; Clear-CutOff 'doctor'; Check 'settled by doctor, not by a restart' ($a -and -not (Test-Path $note))
    Save-Json @{ what = 'the restore of a backup'; at = '2026-12-24T03:00:00' } $note; Clear-CutOff 'doctor'; $a = Test-Path $note; Clear-CutOff 'restore'; Check 'a cut-off restore only by a restore' ($a -and -not (Test-Path $note))

    $p = Start-Tool; Set-Content "$h\go.txt" 1; $d = Wait-File 'done.txt'; $r = Invoke-Watchdog $port; Check 'finished as usual: nothing to say' ($d -eq '1' -and -not (Test-Path $file) -and (& $on) -and $r.Log -notmatch 'CUT OFF') "$d / $($r.Log)"

    Save-Json @{ what = 'the switch to OpenClaw 2026.12.20'; at = '2026-12-24T03:00:00' } $file; Set-Content "$h\openclaw.mjs" 'setTimeout(() => {}, 60000)'
    $n = Start-Process $NodeExe -ArgumentList "`"$h\openclaw.mjs`"", 'doctor', '--fix' -PassThru -WindowStyle Hidden; [void]$script:procs.Add($n); Start-Sleep -Milliseconds 500; $r = Invoke-Watchdog $port
    Check 'its doctor still works on the databases: waits for that' (-not $r.Log -and (Test-Path $file)) $r.Log
    (Get-Item $file).LastWriteTime = (Get-Date).AddHours(-3); $r = Invoke-Watchdog $port; Check 'but not for hours' ($r.Log -match 'CUT OFF' -and -not (Test-Path $file)) $r.Log; Save-Json @{ what = 'the switch to OpenClaw 2026.12.20'; at = '2026-12-24T03:00:00' } $file
    Stop-Process -Id $n.Id -Force; [void]$n.WaitForExit(5000); $r = Invoke-Watchdog $port; Check 'and then takes over' ($r.Log -match 'CUT OFF: .* from Dec 24, 3:00 AM' -and -not (Test-Path $file)) $r.Log

    # In the second in which two versions change places
    $npm = "$env:APPDATA\npm"; if ($npm -notlike "$h\*") { throw 'not the test home' }; $was = "$npm\.openclaw-previous\node_modules\openclaw"; New-Item -ItemType Directory -Force $was, "$npm\node_modules" | Out-Null; Set-Content "$was\openclaw.mjs" '//'; Save-Json @{ name = 'openclaw'; version = '2026.12.19' } "$was\package.json"
    Remove-Item "$npm\node_modules\openclaw" -Recurse -Force -ErrorAction SilentlyContinue
    Save-Json @{ what = 'the switch to OpenClaw 2026.12.20'; at = '2026-12-24T03:00:00' } $file; $r = Invoke-Watchdog $port
    Check 'no OpenClaw left: the version from before is put back' ((Test-Path "$npm\node_modules\openclaw\openclaw.mjs") -and -not (Test-Path $was) -and $r.Log -match 'OpenClaw 2026\.12\.19 is back in its place' -and $r.Posts -match 'OpenClaw 2026\.12\.19, from before, is back') "$($r.Log) / $($r.Posts)"
    New-Item -ItemType Directory -Force $was | Out-Null; Set-Content "$was\openclaw.mjs" '//'; Save-Json @{ what = 'the plugin update'; at = '2026-12-24T03:00:00' } $file; $r = Invoke-Watchdog $port
    Check 'one that is there is left alone' ((Test-Path "$was\openclaw.mjs") -and $r.Log -match 'CUT OFF: the plugin update' -and $r.Log -notmatch 'back in its place') $r.Log

    # An older watchdog doesn't know about it, and one that the user switched off stays off.
    Set-Content "$h\.openclaw\gateway-watchdog.ps1" '# an older one'; $p = Start-Tool; $off = -not (& $on); Set-Content "$h\go.txt" 1; $d = Wait-File 'done.txt'
    Check 'an older watchdog is switched off meanwhile' ($off -and $d -eq '1' -and (& $on) -and -not (Test-Path $file)) "$off / $d"
    Disable-ScheduledTask -TaskName $dog | Out-Null; $p = Start-Tool; Set-Content "$h\go.txt" 1; [void](Wait-File 'done.txt'); Check "one the user switched off isn't touched" ($script:said -eq 'False' -and -not (Test-Path $file))
}
