<#
Installs the freshly built installer on a clean Windows machine and checks what it did, then
uninstalls it. Run by the GitHub Actions build (.github/workflows/build-installer.yml) before the
installer is attached to a release.

Why: until v1.15.0 the installer's watchdog option never registered the scheduled task, and nothing
noticed, because every PC it was tried on already had one.

It replaces the "OpenClaw Gateway Watchdog" task and ~\.openclaw\gateway-watchdog.ps1, so it won't
run outside GitHub Actions. -UnelevatedOnly is safe anywhere: it only registers, and removes, a task
with a test name.
#>
param(
    [string]$Installer = '',
    [string]$Tag = '',
    [switch]$UnelevatedOnly
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$script:failed = 0
function Check([string]$Name, $Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  ok    $Name$(if ($Detail) { "  ($Detail)" })" }
    else { $script:failed++; Write-Host "  FAIL  $Name$(if ($Detail) { "  ($Detail)" })"; if ($env:GITHUB_ACTIONS) { Write-Host "::error::Install test: $Name $Detail" } }
}
function Note([string]$Text) { Write-Host "  note  $Text"; if ($env:GITHUB_ACTIONS) { Write-Host "::warning::Install test: $Text" } }
function Wait-For([scriptblock]$Test, [int]$Seconds) {
    $end = (Get-Date).AddSeconds($Seconds)
    do { if (& $Test) { return $true }; Start-Sleep -Milliseconds 500 } while ((Get-Date) -lt $end)
    $false
}
$taskName = 'OpenClaw Gateway Watchdog'
function Get-Task([string]$Name) { Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue }

# The installer runs without administrator rights, but a build machine's account has them. So the
# task script is also run with them taken away (runas's "basic user" level), under a test name.
# The control does the same with the old all-users logon trigger, which must be refused; if it
# isn't, this machine can't show the difference.
function Test-Unelevated {
    Write-Host "Registering the watchdog task without administrator rights"
    $dir = Join-Path ([IO.Path]::GetTempPath()) "ocut-unelevated-$PID"
    New-Item -ItemType Directory -Force $dir | Out-Null
    $src = Get-Content (Join-Path $repo 'install-watchdog-task.ps1') -Raw
    $real = $src.Replace('"OpenClaw Gateway Watchdog"', '"OpenClaw Install Test"')
    $old = [regex]::Replace($src.Replace('"OpenClaw Gateway Watchdog"', '"OpenClaw Install Test (control)"'), '-AtLogOn -User \([^\r\n]+\)', '-AtLogOn')
    Check 'test copies of the task script made' ($real -ne $src -and $old -notmatch '-AtLogOn -User')
    Set-Content "$dir\real.ps1" $real -Encoding ASCII; Set-Content "$dir\old.ps1" $old -Encoding ASCII
    try {
        foreach ($k in 'real', 'old') {
            Set-Content "$dir\$k.cmd" "@echo off", "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$dir\$k.ps1`" -WatchdogPath `"$dir\none.ps1`"", "(echo %ERRORLEVEL%)> `"$dir\$k.tmp`"", "net session >nul 2>&1 && (echo admin> `"$dir\$k.who`") || (echo user> `"$dir\$k.who`")", "ren `"$dir\$k.tmp`" $k.txt" -Encoding ASCII
            & runas.exe /trustlevel:0x20000 "`"$dir\$k.cmd`"" | Out-Null
            [void](Wait-For { Test-Path "$dir\$k.txt" } 60)
        }
        $exit = { param($k) if (Test-Path "$dir\$k.txt") { "$(Get-Content "$dir\$k.txt" -Raw)".Trim() } else { 'no answer' } }
        $who = $(if (Test-Path "$dir\real.who") { "$(Get-Content "$dir\real.who" -Raw)".Trim() } else { 'unknown' })
        $r = & $exit 'real'; $o = & $exit 'old'
        if ($r -eq 'no answer') { Note 'runas gave no answer here, so registering without administrator rights was not tested'; return }
        Check 'task script works without administrator rights' ($r -eq '0' -and (Get-Task 'OpenClaw Install Test')) "exit $r, ran as $who"
        if ($o -eq '0') { Note "the all-users trigger was accepted too (ran as $who), so this machine can't show the difference" }
        else { Check 'the old all-users trigger is refused (control)' ($o -eq '1') "exit $o" }
    } finally {
        foreach ($n in 'OpenClaw Install Test', 'OpenClaw Install Test (control)') { Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue }
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($UnelevatedOnly) { Test-Unelevated; Write-Host "$($script:failed) failed"; exit $(if ($script:failed) { 1 } else { 0 }) }
if (-not $env:GITHUB_ACTIONS) { throw "This installs over the real watchdog, so it only runs in GitHub Actions. (-UnelevatedOnly is safe anywhere.)" }

if (-not $Installer) { $Installer = "$((Get-ChildItem (Join-Path $repo 'dist\*.exe') | Sort-Object LastWriteTime | Select-Object -Last 1).FullName)" }
if (-not (Test-Path -LiteralPath $Installer)) { throw "No installer found in dist\" }
$app = Join-Path $env:LOCALAPPDATA 'OpenClawUpgradeTool'
$oc = Join-Path $env:USERPROFILE '.openclaw'

Write-Host "Version numbers"
$ver = (Select-String -Path (Join-Path $repo 'upgrade-gui.ps1') -Pattern '^\$toolVersion = "([\d.]+)"').Matches[0].Groups[1].Value
Check 'installer.iss matches the tool' ((Select-String -Path (Join-Path $repo 'installer.iss') -Pattern '#define MyAppVersion "([\d.]+)"').Matches[0].Groups[1].Value -eq $ver) "v$ver"
Check 'launcher exe matches the tool' ((Get-Item (Join-Path $repo 'OpenClawUpgradeTool.exe')).VersionInfo.FileVersion -eq "$ver.0")
if ($Tag) { Check 'tag matches the tool' ($Tag -eq "v$ver") $Tag }

Write-Host "Installing $(Split-Path $Installer -Leaf)"
Check 'nothing installed yet' (-not (Test-Path $app) -and -not (Get-Task $taskName))
$log = Join-Path ([IO.Path]::GetTempPath()) 'ocut-install.log'
$p = Start-Process $Installer -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"" -PassThru -Wait
Check 'installer finished' ($p.ExitCode -eq 0) "exit $($p.ExitCode)"
Check 'versions before v1.18.0 accept its file name' ((Split-Path $Installer -Leaf) -match '^OpenClawUpgradeTool-Setup-[\d.]+\.exe$') (Split-Path $Installer -Leaf)
foreach ($f in 'OpenClawUpgradeTool.exe', 'upgrade-gui.ps1', 'upgrade-gui.vbs', 'elevate-hidden.vbs', 'app.ico', 'gateway-watchdog.ps1', 'openclaw-backup.ps1', 'install-watchdog-task.ps1', 'uninstall-watchdog-task.ps1') { Check "installed: $f" (Test-Path (Join-Path $app $f)) }
foreach ($f in 'gateway-watchdog.ps1', 'openclaw-backup.ps1') { Check "watchdog in .openclaw: $f" (Test-Path (Join-Path $oc $f)) }

Write-Host "The watchdog task"
$t = Get-Task $taskName
Check 'registered' $t
if ($t) {
    $logon = @($t.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
    Check 'runs the watchdog in .openclaw' ("$($t.Actions[0].Arguments)" -like "*-File*$oc\gateway-watchdog.ps1*")
    Check 'without VBScript' ("$($t.Actions[0].Execute)" -like '*\conhost.exe') "$($t.Actions[0].Execute)"
    Check 'a hung run is stopped after 10 minutes' ("$($t.Settings.ExecutionTimeLimit)" -eq 'PT10M') "$($t.Settings.ExecutionTimeLimit)"
    Check 'every 5 minutes' (@($t.Triggers | Where-Object { $_.Repetition.Interval -eq 'PT5M' }).Count -eq 1)
    Check "at this user's logon only" ($logon.Count -eq 1 -and "$($logon[0].UserId)") "$($logon | ForEach-Object { $_.UserId })"
    Check 'also on battery' (-not $t.Settings.DisallowStartIfOnBatteries -and -not $t.Settings.StopIfGoingOnBatteries)
    Check 'without administrator rights' ("$($t.Principal.RunLevel)" -eq 'Limited')
}
$state = Join-Path $oc 'watchdog-state.json'
if ($t) { Start-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue }
if (Wait-For { Test-Path $state } 60) { Check 'a run through the task works' $true }
else {
    Note 'the task did not run the watchdog here (no logged-on desktop?), so it was started directly'
    Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$oc\gateway-watchdog.ps1`"" -WindowStyle Hidden -Wait
    Check 'a run works' (Wait-For { Test-Path $state } 90)
}
# There's no OpenClaw here, so a working run ends with the state saved, and no outage in it.
$st = $null; if (Test-Path $state) { $st = Get-Content $state -Raw | ConvertFrom-Json }
Check 'it noticed that OpenClaw is not here yet, and calls that no outage' ($st -and $st.noGatewayYet -eq $true -and -not $st.downSince) "cause: $($st.downCauseCode)"
$j = "$(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$oc\gateway-watchdog.ps1" -ImpactOnly)"
Check 'upgrade results answer' ($j.Trim() -eq '[]') $j

$b = "$(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$oc\openclaw-backup.ps1" -List)"
Check 'the backup script answers' ($b -match '^\{"backups":\[\]') $b

Test-Unelevated

Write-Host "The tool itself"
$guiLog = Join-Path $app 'upgrade-gui.log'
$g = Start-Process powershell.exe -ArgumentList '-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$app\upgrade-gui.ps1`"", '-Tray' -PassThru
$up = Wait-For { $g.HasExited -or ((Test-Path $guiLog) -and (Select-String -Path $guiLog -Pattern 'Shown handler completed|SHOWN HANDLER ERROR' -Quiet)) } 180
$text = $(if (Test-Path $guiLog) { Get-Content $guiLog -Raw } else { '' })
Check 'starts in the tray' ($up -and -not $g.HasExited -and $text -match 'Shown handler completed' -and $text -notmatch 'SHOWN HANDLER ERROR')
if (-not $g.HasExited) { Stop-Process -Id $g.Id -Force; [void]$g.WaitForExit(15000) }
$errs = @($text -split "`r?`n" | Where-Object { $_ -match 'ERROR' })
if ($errs.Count) { Note "$($errs.Count) error line(s) in its log: $($errs[0])" }

function Test-Uninstall {
Write-Host "Uninstalling"
$un = Get-ChildItem $app -Filter 'unins*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
Check 'uninstaller present' $un
if ($un) {
    $p = Start-Process $un.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -PassThru -Wait
    Check 'program files removed' (Wait-For { -not (Test-Path (Join-Path $app 'OpenClawUpgradeTool.exe')) -and -not (Test-Path (Join-Path $app 'upgrade-gui.ps1')) } 60)
    Check 'watchdog task removed' (Wait-For { -not (Get-Task $taskName) } 30)
    Check 'watchdog files left in .openclaw' (Test-Path "$oc\gateway-watchdog.ps1")
}
}
Test-Uninstall

# Until v1.18.0 this was called OpenClaw Upgrade Tool. Updating from the last version with that name,
# the way that version does it, has to replace it, not leave two tools or shortcuts to nothing.
Write-Host "Updating from v1.17.1, under the old name"
$old = Join-Path ([IO.Path]::GetTempPath()) 'OpenClawUpgradeTool-Setup-1.17.1.exe'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'
Invoke-WebRequest 'https://github.com/Cobra11Murderer/openclaw-upgrade-tool/releases/download/v1.17.1/OpenClawUpgradeTool-Setup-1.17.1.exe' -OutFile $old -UseBasicParsing
$menu = [Environment]::GetFolderPath('Programs'); $desk = [Environment]::GetFolderPath('Desktop'); $new = 'Unofficial Upgrade Tool for OpenClaw'
function Get-Installed { @(Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue | Where-Object { "$($_.DisplayName)" -like '*Upgrade Tool*' }) }
if ((Get-FileHash $old -Algorithm SHA256).Hash -ne '7BF1445DB647B9DF442D8792352603BC9F445B625506432AE5D036BA3FCF8509') { Check 'v1.17.1 downloaded' $false 'wrong checksum' }
else {
    $p = Start-Process $old -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/TASKS="desktopicon,installwatchdog"' -PassThru -Wait
    Check 'v1.17.1 installed, with its shortcuts' ($p.ExitCode -eq 0 -and (Test-Path "$menu\OpenClaw Upgrade Tool\OpenClaw Upgrade.lnk") -and (Test-Path "$desk\OpenClaw Upgrade.lnk")) "exit $($p.ExitCode)"
    $p = Start-Process $Installer -ArgumentList '/SP-', '/SILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -PassThru -Wait
    $e = @(Get-Installed)
    Check 'updated in place: one entry, under the new name' ($p.ExitCode -eq 0 -and $e.Count -eq 1 -and "$($e[0].DisplayName)" -like "$new*" -and "$($e[0].DisplayVersion)" -eq $ver) "$(@($e | ForEach-Object { "$($_.DisplayName) $($_.DisplayVersion)" }) -join '; ')"
    Check 'shortcuts under the new name' ((Test-Path "$menu\$new\$new.lnk") -and (Test-Path "$desk\$new.lnk"))
    Check 'none left under the old one' (-not (Test-Path "$menu\OpenClaw Upgrade Tool") -and -not (Test-Path "$desk\OpenClaw Upgrade.lnk"))
    Check 'one watchdog task' (@(Get-ScheduledTask | Where-Object { $_.TaskName -like '*Gateway Watchdog*' }).Count -eq 1)
    Test-Uninstall
    Check 'new shortcuts removed too' (-not (Test-Path "$menu\$new") -and -not (Test-Path "$desk\$new.lnk"))
}

if ($script:failed) {
    foreach ($l in $log, $guiLog) { if (Test-Path $l) { Write-Host "--- $l (last 60 lines)"; Get-Content $l -Tail 60 } }
    Write-Host "$($script:failed) check(s) failed"; exit 1
}
Write-Host "All checks passed"
exit 0
