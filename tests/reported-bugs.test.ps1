# Bugs that people have reported to OpenClaw, on Windows, and what the tool and the watchdog make of them.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'reported'; $port = 18969; $task = "OCUT gateway $PID"; $oc = "$h\.openclaw"
    . ([scriptblock]::Create((Get-ScriptText 'openClawProcSrc'))); $lock = "$oc\tmp\openclaw\gateway.state.lock"; New-Item -ItemType Directory -Force (Split-Path $lock) | Out-Null

    # A lock whose process number belongs to another program since the PC restarted (openclaw #160061, #225681).
    $b = Start-Process $NodeExe -ArgumentList '-e', '"setTimeout(()=>{},90000)"' -PassThru -WindowStyle Hidden; [void]$script:procs.Add($b); $born = $b.StartTime.ToUniversalTime()
    $ms = { param([datetime]$At) [long]($At - [datetime]'1970-01-01').TotalMilliseconds }
    $write = { param($Created, $Started) Set-Content $lock (ConvertTo-Json -Compress ([ordered]@{ pid = $b.Id; ownerId = 'x'; createdAt = $Created.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'"); startupPhase = 'starting'; role = 'gateway'; port = $port; startTime = $(if ($Started) { & $ms $Started }) })) }
    & $write $born.AddSeconds(20) $born; Check 'the lock of a running gateway is its own' ((Get-GatewayLockHolder $lock).State -eq 'gateway') (Get-Content $lock)
    & $write $born.AddHours(-3) $born; Check '... also when the clock of the PC was set back after it started' ((Get-GatewayLockHolder $lock).State -eq 'gateway')
    & $write $born.AddSeconds(20) $born.AddHours(-9); $l = Get-GatewayLockHolder $lock; Check "a number that another program has now: left behind" ($l.State -eq 'stale' -and $l.NowIs -eq 'node.exe') "$($l.State) $($l.NowIs)"
    & $write $born.AddHours(-9) $null; Check '... also in the lock of an older OpenClaw, without a start time' ((Get-GatewayLockHolder $lock).State -eq 'stale')
    & $write $born.AddSeconds(20) $null; Check '... which is its own if it was written later' ((Get-GatewayLockHolder $lock).State -eq 'gateway')
    $same = { param($Name) foreach ($f in 'upgrade-gui.ps1', 'gateway-watchdog.ps1') { $t = [IO.File]::ReadAllText("$Repo\$f"); $i = $t.IndexOf("function $Name"); $t.Substring($i, $t.IndexOf("`n}", $i) - $i) } }
    foreach ($f in 'Test-LockOwner', 'Get-GatewayNodePath') { $x = @(& $same $f); Check "the tool and the watchdog use the same $f" ($x[0].Length -gt 100 -and $x[0] -ceq $x[1]) }

    # The watchdog: removes it when it has seen it twice, and leaves the other program alone.
    Initialize-Watchdog @{ '[int]$StuckAfterMin' = '[double]$StuckAfterMin' }; New-TestTask $task; & $write $born.AddHours(-9) $born.AddHours(-9)
    Set-WatchdogState @{ lastKnownUp = $false; downSince = (Get-Date).AddMinutes(-6).ToString('o') }; $r = Invoke-Watchdog $port $task '-StuckAfterMin 0.05'
    Check 'the watchdog says so' ($r.Log -match "CAUSE \(stale-lock\): .*Windows has given that number to node\.exe since" -and $r.Log -notmatch 'has been starting' -and (Test-Path $lock)) $r.Log
    Update-WatchdogState @{ downSince = (Get-Date).AddMinutes(-20).ToString('o') }; $b.Refresh(); $on = -not $b.HasExited; $r = Invoke-Watchdog $port $task '-StuckAfterMin 0.05'
    Check '... removes the lock on its next run' ($r.Log -match "AUTOFIX: removed a stale gateway lock \(PID $($b.Id) is node\.exe now\)" -and -not (Test-Path $lock)) $r.Log
    $b.Refresh(); Check "... and doesn't take the program with that number for a gateway that's stuck, which it would end" ($on -and -not $b.HasExited -and $r.Log -notmatch 'STUCK|UNBLOCK') $r.Log

    # A start file that names a Node.js which is gone (openclaw #206272).
    $start = { param($Exe) Set-Content "$oc\gateway.cmd" '@echo off', 'rem "C:\not this\node.exe"', "`"$Exe`" C:\x\openclaw\dist\index.js gateway --port 18789" }
    & $start 'C:\Users\x\AppData\Local\fnm_multishells\1_2\node.exe'; Set-WatchdogState @{ lastKnownUp = $false; downSince = (Get-Date).AddMinutes(-6).ToString('o') }; $r = Invoke-Watchdog $port $task
    Check 'the Node.js of the start file is gone: the watchdog says so' ($r.Log -match 'CAUSE \(node-gone\): .*fnm_multishells') $r.Log

    # Diagnose, with a list of blocked files as Windows writes it (openclaw #222670).
    $script:blocked = @(); $env:FAKE_CONFIG = ''
    $diag = { $t = (Get-ScriptText 'doctorNotesSrc', 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'speedSrc', 'channelSrc', 'pluginFitSrc', 'securitySrc', 'diagResultSrc', 'diagChecksSrc').Replace('18789', "$port") -replace 'https://(api\.github\.com|registry\.npmjs\.org|nodejs\.org)', 'http://127.0.0.1:9'; $i = $t.IndexOf("`n") + 1
        $t = $t.Insert($i, "function Get-WinEvent { $(@($script:blocked | ForEach-Object { "[pscustomobject]@{ TimeCreated = (Get-Date).AddHours(-2); Message = '$_' }" }) -join '; ') }`r`n")
        $ps = [powershell]::Create(); [void]$ps.AddScript($t).AddArgument($task).AddArgument("$h\runs.log"); $o = @($ps.Invoke() | Where-Object { $_.Kind -eq 'diag' }); $ps.Dispose(); $o }
    $row = { param($Id) @($rows | Where-Object { $_.Id -eq $Id }) }; $show = { @($rows | ForEach-Object { "$($_.Id)=$($_.Status)" }) -join ' ' }
    Set-Content "$h\there.cmd" 'rem'; New-TestTask "$task (gone)" 'cmd.exe' "/c `"$h\not there\gateway.cmd`""; New-TestTask "$task (dev)" 'cmd.exe' "/c `"$h\there.cmd`""
    $env:FAKE_CONFIG = 'GatewayLockNamespaceError: cannot verify Gateway ownership'
    $script:blocked = 'Code Integrity determined that a process (\Device\HarddiskVolume3\Program Files\nodejs\node.exe) attempted to load \Device\HarddiskVolume3\Users\x\AppData\Roaming\npm\node_modules\openclaw\node_modules\sqlite-vec\vec0.dll that did not meet the Enterprise signing level requirements.', 'Code Integrity determined that a process (\Device\HarddiskVolume3\Program Files\Other\other.exe) attempted to load \Device\HarddiskVolume3\openclaw\b.dll that did not meet the requirements.'
    $rows = @(& $diag)
    $x = @(& $row 'gwnode'); Check 'Diagnose: a start file with a Node.js that is gone' ($x.Count -eq 1 -and $x[0].Status -eq 'FAIL' -and $x[0].Detail -match 'fnm_multishells.*terminal window' -and $x[0].Detail -match 'gateway install --force') (& $show)
    $x = @(& $row 'gwleft'); Check 'a second gateway task whose program is gone, and not one whose program is there' ($x.Count -eq 1 -and $x[0].Finding -like "*'$task (gone)'*" -and $x[0].Detail -like '*not there\gateway.cmd*') "$(& $show) $($x.Finding)"
    $x = @(& $row 'config'); Check "a check of the settings that didn't work isn't a fault in them" ($x.Count -eq 1 -and $x[0].Status -eq 'WARN' -and $x[0].Finding -like "*couldn't check*") (& $show)
    $x = @(& $row 'blocked'); Check 'a file of its own that Windows blocked, and no others' ($x.Count -eq 1 -and $x[0].Finding -like '*vec0.dll.' -and $x[0].Detail -notmatch 'b\.dll') "$(& $show) $($x.Finding)"
    $env:FAKE_CONFIG = 'gateway.port: expected a number'; $script:blocked = @(); Unregister-ScheduledTask -TaskName "$task (gone)" -Confirm:$false; & $start $NodeExe; $rows = @(& $diag)
    Check 'real faults in the settings are still shown as such' (@(& $row 'config')[0].Status -eq 'FAIL' -and @(& $row 'config')[0].Detail -match 'expected a number') (& $show)
    Check 'and none of the others without a reason' (-not (@(& $row 'gwnode') + @(& $row 'gwleft') + @(& $row 'blocked') + @(& $row 'managed'))) (& $show); $env:FAKE_CONFIG = ''

    # OpenClaw's own updater has taken over: npm doesn't reach the gateway any more (openclaw #213334, #212874).
    Check 'an ordinary npm installation is one' (-not (Get-ManagedRelease))
    Set-Content "$oc\gateway.cmd" '@echo off', "`"$NodeExe`" `"$oc\git-install\openclaw-launcher.mjs`" gateway --port 18789"
    $pre = { $t = (Get-ScriptText 'openClawProcSrc', 'packageSwapSrc', 'upgradeHistorySrc', 'channelSrc', 'pluginFitSrc', 'securitySrc', 'releaseNotesSrc', 'preflightScriptText').Replace('18789', "$port").Replace('https://registry.npmjs.org', 'http://127.0.0.1:9').Replace('https://api.github.com', 'http://127.0.0.1:9').Replace('https://nodejs.org', 'http://127.0.0.1:9'); Invoke-Job $t @('2026.12.21', "$h\OpenClawBackups", $task) }
    $o = & $pre; Check "an upgrade doesn't start there, and says what does" ($o -match '(?m)^__BLOCK__' -and $o -match "OpenClaw's own updater looks after" -and $o -match 'openclaw update') $o
    $rows = @(& $diag); Check 'Diagnose explains it' (@(& $row 'managed').Count -eq 1 -and @(& $row 'managed')[0].Status -eq 'INFO') (& $show)
    Remove-Item "$oc\gateway.cmd"; $o = & $pre; Check 'an ordinary one is let through' ($o -notmatch '__BLOCK__' -and $o -match '__WARN__') $o
    Set-Content "$h\AppData\Roaming\npm\node_modules\openclaw\.openclaw-launcher" 'x'; Check "npm's copy that only leads there is recognised too" ([bool](Get-ManagedRelease))
    . ([scriptblock]::Create((Get-ScriptText 'openClawFindSrc').Replace("[Environment]::GetEnvironmentVariable('Path', `$scope)", "''"))); Set-Content "$h\AppData\Roaming\npm\openclaw.cmd" '@"%~dp0\node.exe" "%~dp0\node_modules\openclaw\openclaw.mjs" %*'; $env:PATH = "$h\AppData\Roaming\npm;$env:SystemRoot\System32"
    $f = Find-OpenClaw; Check "... and isn't taken for a missing OpenClaw" ($f.State -eq 'here' -and $f.Version -eq '2026.12.16') "$($f.State) $($f.Version) $($f.Why)"
}
