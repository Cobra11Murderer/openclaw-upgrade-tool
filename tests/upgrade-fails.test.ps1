# Upgrades that go wrong: the version that was there is back and running. And what Clear Cache removes.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $Name = 'upgrade-fails'; $port = 18939; . "$PSScriptRoot\upgrade-setup.ps1"

    $o = Upgrade '2026.12.18'; $o = Upgrade '2026.12.16'; Check 'ready: 2026.12.16, with 2026.12.18 kept' ((Version) -eq '2026.12.16' -and (Version "$kept\node_modules\openclaw") -eq '2026.12.18') $o
    [void](Up); $id = Get-Content "$h\gateway.pid"; $same = { (Version) -eq '2026.12.16' -and (Version "$kept\node_modules\openclaw") -eq '2026.12.18' -and (Left) -eq '.openclaw-previous' -and (Get-Content "$npm\openclaw.cmd") -eq 'launcher of 2026.12.16' -and (& $watched) }
    $env:FAKE_NPM = 'fail'; $o = Upgrade '2026.12.19'; Check 'npm fails: the gateway was never stopped' ($o -match '__RESULT__:FAIL' -and $o -match 'ENOTFOUND' -and $o -match 'Nothing was changed' -and (& $same) -and (Get-Content "$h\gateway.pid") -eq $id) $o
    $env:FAKE_NPM = 'broken'; $o = Upgrade '2026.12.19'; Check "a version that can't run here: found out before anything is stopped" ($o -match '__RESULT__:FAIL' -and $o -match "doesn't start here: .*needs another Node\.js|doesn't start here" -and (& $same) -and (Get-Content "$h\gateway.pid") -eq $id) $o
    $env:FAKE_NPM = ''; $lock = [IO.File]::Open("$pkg\node_modules\some-part\index.js", 'Open', 'Read', 'Read'); try { $o = Upgrade '2026.12.19' } finally { $lock.Close() }
    Check 'the current version is in use: it stays, and runs again' ($o -match '__RESULT__:FAIL' -and $o -match 'something is using it' -and (& $same) -and (Up) -and (Get-Content "$h\gateway.pid") -ne $id) $o
    $lock = [IO.File]::Open("$pkg\node_modules\some-part\index.js", 'Open', 'Read', 'Read'); try { $o = Upgrade '2026.12.18' } finally { $lock.Close() }
    Check 'the same with the kept version: it stays kept' ($o -match '__RESULT__:FAIL' -and (& $same) -and (Up)) "$(Left) $o"
    $env:FAKE_VERSION_SAYS = 'cannot find module'; $o = Upgrade '2026.12.19'; $env:FAKE_VERSION_SAYS = ''
    Check "a new version that doesn't start once it's in place is taken out again" ($o -match '__RESULT__:FAIL' -and $o -match 'is back in place' -and (& $same) -and (Up)) "$(Left) $o"

    # A linked source folder isn't touched: npm does it, as before.
    Move-Item $pkg "$h\source"; & cmd.exe /d /c mklink /J "$pkg" "$h\source" | Out-Null; $o = Upgrade '2026.12.19'
    Check 'not an ordinary npm install: npm replaces it in place' ($o -match '__RESULT__:OK' -and (Installs)[-1] -eq "2026.12.19 $npm stopped" -and $o -match 'in place, with the gateway stopped') $o

    # Clear Cache: old leftovers of OpenClaw's own updater go, what it may be working with stays.
    $deep = "$npm\node_modules\.openclaw.update-stage-abc\$('x' * 120)\$('y' * 120)"; [void][IO.Directory]::CreateDirectory("\\?\$deep"); New-Item -ItemType Directory "$npm\node_modules\.openclaw.package-backup-12-34", "$npm\node_modules\.openclaw.update-stage-new", "$npm\node_modules\.openclaw.other" | Out-Null
    foreach ($x in '.openclaw.update-stage-abc', '.openclaw.package-backup-12-34', '.openclaw.other') { $d = Get-Item -Force "$npm\node_modules\$x"; $d.CreationTime = $d.LastWriteTime = (Get-Date).AddDays(-20) }
    $ps = [powershell]::Create(); [void]$ps.AddScript((Get-ScriptText 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'clearCacheScriptText')); $o = @($ps.Invoke()) -join "`n"; $ps.Dispose(); $now = @(Get-ChildItem "$npm\node_modules" -Force | ForEach-Object { $_.Name } | Sort-Object) -join ','
    Check 'Clear Cache removes old update leftovers and the kept version, nothing else' ($now -eq '.openclaw.other,.openclaw.update-stage-new,openclaw' -and -not (Left) -and $o -match '__RESULT__:OK') "$now / $(Left) / $o"
}
