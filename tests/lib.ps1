# Shared by the *.test.ps1 files; run them all with run-tests.ps1. Nothing here touches the real
# OpenClaw: every test gets its own home folder, runs copies of the scripts with their locks renamed
# and notifications switched off, and finds a stand-in "openclaw" first on PATH.
$ErrorActionPreference = 'Stop'
$Repo = Split-Path $PSScriptRoot -Parent
$Fakes = Join-Path $PSScriptRoot 'fakes'
$Root = Join-Path $(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }) "ocut-$PID"
$ThisHost = (Get-Process -Id $PID).Path          # each test runs under Windows PowerShell and pwsh
$NodeExe = (Get-Command node.exe -CommandType Application | Select-Object -First 1).Source
$script:passed = 0; $script:failed = 0; $script:procs = New-Object System.Collections.ArrayList; $script:tasks = @()

function Check([string]$Name, $Ok, [string]$Detail = '') {
    if ($Ok) { $script:passed++; Write-Host "  ok    $Name" }
    else { $script:failed++; Write-Host "  FAIL  $Name$(if ($Detail) { "  [$Detail]" })"; if ($env:GITHUB_ACTIONS) { Write-Host "::error::$([IO.Path]::GetFileName($MyInvocation.ScriptName)): $Name $Detail" } }
}
# A virus scanner can still be looking at a program that was only just made: a few tries.
function Remove-Folder([string]$Path) { for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $Path); $i++) { if ($i) { Start-Sleep -Milliseconds 250 }; & cmd.exe /d /c "rd /s /q `"\\?\$Path`" >nul 2>nul" } }

# A home folder of its own, with OpenClaw $Version "installed" in it.
function New-TestHome([string]$Name, [string]$Version = '2026.12.16') {
    $h = Join-Path $Root $Name; Remove-Folder $h
    New-Item -ItemType Directory -Force "$h\.openclaw\logs", "$h\OpenClawBackups", "$h\AppData\Roaming\npm\node_modules\openclaw", "$h\AppData\Local" | Out-Null
    Set-Content "$h\AppData\Roaming\npm\node_modules\openclaw\package.json" "{`"version`":`"$Version`"}"
    $env:USERPROFILE = $h; $env:APPDATA = "$h\AppData\Roaming"; $env:LOCALAPPDATA = "$h\AppData\Local"
    $env:PATH = "$Fakes;$(Split-Path $NodeExe);$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"
    $env:FAKE_MODE = ''; $env:FAKE_GATEWAY_PID = "$h\gateway.pid"
    $h
}
# Notifications go to the log instead of the screen, and locks don't collide with the real ones.
function Copy-Script([string]$Name, [string]$To, [hashtable]$Replace = @{}) {
    $t = [IO.File]::ReadAllText((Join-Path $Repo $Name))
    $all = @{ 'Global\OpenClawGatewayWatchdog' = "Global\OCUT-WD-$PID"; 'Global\OpenClawUpgradeToolBackup' = "Global\OCUT-BK-$PID"
              'function Send-Toast($title, $text) {' = 'function Send-Toast($title, $text) { Write-Log "toast: $title - $text"; return' }
    foreach ($k in $Replace.Keys) { if (-not $t.Contains($k)) { throw "$Name doesn't contain: $k" }; $all[$k] = $Replace[$k] }
    foreach ($k in $all.Keys) { $t = $t.Replace($k, $all[$k]) }
    [IO.File]::WriteAllText($To, $t)
}
# Functions out of a script, without running it.
function Import-Function([string]$Script, [string[]]$Names) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Repo $Script), [ref]$null, [ref]$null)
    foreach ($n in $Names) {
        $f = $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }.GetNewClosure(), $true)
        if (-not $f) { throw "$Script has no function $n" }
        . ([scriptblock]::Create(($f[0].Extent.Text -replace "^function\s+$n", "function script:$n")))
    }
}
# The watchdog's window on Windows (its embedded C#): process list, priorities, memory.
function Import-Native {
    $s = [IO.File]::ReadAllText((Join-Path $Repo 'gateway-watchdog.ps1')); $i = $s.IndexOf("`$nativeSrc = @'"); $j = $s.IndexOf("`n'@", $i)
    . ([scriptblock]::Create($s.Substring($i, $j - $i + 3))); Add-Type -TypeDefinition $nativeSrc
}
# The text of variables that hold a script, evaluated in order (one can be built from another).
function Get-ScriptText([string[]]$Names) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Repo 'upgrade-gui.ps1'), [ref]$null, [ref]$null)
    foreach ($n in $Names) {
        $a = $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] -and "$($x.Left)" -eq "`$$n" }.GetNewClosure(), $true)
        if (-not $a) { throw "upgrade-gui.ps1 has no `$$n" }
        . ([scriptblock]::Create($a[0].Extent.Text))
    }
    Get-Variable $Names[-1] -ValueOnly
}
# A web server that answers 200 and writes down what's posted to it: the gateway, or Discord.
# 'silent' takes connections and never answers.
function Start-Server([int]$Port, [string]$File = "$Root\server.txt", [string]$Mode = 'answer') {
    $p = Start-Process $NodeExe -ArgumentList "`"$Fakes\server.js`"", $Port, "`"$File`"", $Mode -PassThru -WindowStyle Hidden
    [void]$script:procs.Add($p)
    for ($i = 0; $i -lt 100; $i++) { if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { return $p }; Start-Sleep -Milliseconds 100 }
    throw "nothing listens on port $Port"
}
function Stop-Server($P) { if ($P -and -not $P.HasExited) { Stop-Process -Id $P.Id -Force; [void]$P.WaitForExit(5000) } }
# A gateway that a scheduled task starts, like the real one, as long as $Home\gateway-works exists, and
# that "openclaw gateway stop" ends.
function New-FakeGateway([string]$HomeDir, [int]$Port, [string]$Task) {
    # Started through Node, not PowerShell: on a PC whose slow cores are busy, a task that needs a second of
    # CPU to get going can take over a minute.
    $j = { param($s) ConvertTo-Json -InputObject "$s" }
    # The one that listens says so itself: a second one, started too late, can't take its place in the file.
    Set-Content "$HomeDir\start-gateway.js" "const f = require('fs'); if (f.existsSync($(& $j "$HomeDir\gateway-works"))) { const p = require('child_process').spawn(process.execPath, [$(& $j "$Fakes\server.js"), '$Port', $(& $j "$HomeDir\gateway.txt"), '', $(& $j "$HomeDir\gateway.pid")], { detached: true, stdio: 'ignore', windowsHide: true }); p.unref(); }"
    Set-Content "$HomeDir\gateway-works" 1
    New-TestTask $Task 'conhost.exe' "--headless `"$NodeExe`" `"$HomeDir\start-gateway.js`""
}
# For a job's text: starting the stand-in's task starts the stand-in directly as well. On a PC whose slow cores
# are busy, each start through Task Scheduler can take over a minute. The module comes first: loaded later, it
# would put its own Start-ScheduledTask in the place of this one.
function Add-DirectStart([string]$Text, [string]$HomeDir) {
    $x = 'function Out($m) { Write-Output $m }'; if (-not $Text.Contains($x)) { throw "the job doesn't contain $x" }
    $Text.Replace($x, "$x; Import-Module ScheduledTasks; function Start-ScheduledTask { [CmdletBinding()]param([string]`$TaskName) ScheduledTasks\Start-ScheduledTask -TaskName `$TaskName -ErrorAction Stop; & '$NodeExe' '$HomeDir\start-gateway.js' }")
}
function Stop-FakeGateway { try { $p = Get-Process -Id ([int](Get-Content -LiteralPath $env:FAKE_GATEWAY_PID)) -ErrorAction Stop; if ($p.ProcessName -eq 'node') { $p | Stop-Process -Force } } catch {} }
# A scheduled task under a test name, removed at the end.
function New-TestTask([string]$Name, [string]$Exe = 'cmd.exe', [string]$Arguments = '/c exit 0') {
    $script:tasks += $Name
    Register-ScheduledTask -TaskName $Name -Action (New-ScheduledTaskAction -Execute $Exe -Argument $Arguments) -Force | Out-Null
}
# One of the tool's jobs in a runspace of its own, as the tool does it. Each line with the second it came in.
function Invoke-Job([string]$Text, [object[]]$With) {
    $ps = [powershell]::Create(); [void]$ps.AddScript($Text); foreach ($a in $With) { [void]$ps.AddArgument($a) }
    $o = New-Object 'System.Management.Automation.PSDataCollection[psobject]'; $in = New-Object 'System.Management.Automation.PSDataCollection[psobject]'; $in.Complete()
    $at = [Diagnostics.Stopwatch]::StartNew(); $run = $ps.BeginInvoke($in, $o); $script:when = @{}; $n = 0
    while (-not $run.IsCompleted -or $n -lt $o.Count) { while ($n -lt $o.Count) { $script:when["$($o[$n])"] = $at.Elapsed.TotalSeconds; $n++ }; Start-Sleep -Milliseconds 100; if ($at.Elapsed.TotalSeconds -gt 500) { $ps.Stop(); throw "the upgrade job hung: $(@($o) -join ' / ')" } }
    try { $ps.EndInvoke($run) } catch { "$($_.Exception.Message)" }; $errs = @($ps.Streams.Error | ForEach-Object { "ERROR $_" }); $ps.Dispose(); (@($o | ForEach-Object { "$_" }) + $errs) -join "`n"
}
function Save-Json($Value, [string]$Path) { ConvertTo-Json -InputObject $Value -Depth 8 | Set-Content -LiteralPath $Path -Encoding UTF8 }
function Read-Json([string]$Path) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
function New-Backup([string]$Stamp, [string]$Version = '2026.12.16', [string]$Mode = '', [string]$Dir = "$env:USERPROFILE\OpenClawBackups", [string]$ForHome = $env:USERPROFILE) {
    & $NodeExe --no-warnings "$Fakes\make-backup.js" $ForHome $Dir $Stamp $Version $Mode | Out-Null
    if ($LASTEXITCODE) { throw 'make-backup.js failed' }
    "$Dir\$Stamp-openclaw-backup.tar.gz"
}

# One watchdog run in the current home: what it logged, and what it sent to "Discord".
function Initialize-Watchdog([hashtable]$Replace = @{}) {
    $script:wd = "$env:USERPROFILE\.openclaw\gateway-watchdog.ps1"; $script:wdLog = "$env:USERPROFILE\.openclaw\logs\watchdog-$(Get-Date -Format 'yyyy-MM').log"
    $script:wdState = "$env:USERPROFILE\.openclaw\watchdog-state.json"; $script:posts = "$env:USERPROFILE\posts.txt"
    # Started without the test's own folders, a copy would write to the real watchdog's files: it refuses.
    $own = '$logDir   = "$env:USERPROFILE\.openclaw\logs"'
    Copy-Script 'gateway-watchdog.ps1' $script:wd ($Replace + @{ $own = "if (-not `$SpeedProbe -and `$env:USERPROFILE -ne '$env:USERPROFILE') { throw 'a test copy, started outside its test folder' }; $own" })
    if (-not (Test-Path -LiteralPath $script:wdLog)) { New-Item -ItemType File $script:wdLog | Out-Null }
    if (-not (Test-Path "$env:USERPROFILE\.openclaw\upgrade-tool-issues.json")) { Set-Content "$env:USERPROFILE\.openclaw\upgrade-tool-issues.json" '{"issues":[]}' }
}
function Set-Webhook([int]$Port) { Save-Json @{ webhook = (ConvertTo-SecureString "http://127.0.0.1:$Port/hook" -AsPlainText -Force | ConvertFrom-SecureString) } "$env:USERPROFILE\.openclaw\upgrade-tool-alerts.json" }
# Checks that would go online are marked as just done.
function Set-WatchdogState([hashtable]$Values = @{}) {
    $n = (Get-Date).ToString('o'); $s = @{ lastKnownUp = $true; downSince = $null; lastRestartAttempt = $null; lastAlertSent = $null; lastVersionCheck = $n; lastImpactCheck = $n }
    foreach ($k in $Values.Keys) { $s[$k] = $Values[$k] }
    Save-Json $s $script:wdState
}
function Update-WatchdogState([hashtable]$Values) { $s = Read-Json $script:wdState; foreach ($k in $Values.Keys) { $s | Add-Member $k $Values[$k] -Force }; Save-Json $s $script:wdState }
function Invoke-Watchdog([int]$Port, [string]$Task = 'OCUT no such task', [string]$More = '') {
    $l = @(Get-Content -LiteralPath $script:wdLog).Count; $p = @(Get-Content -LiteralPath $script:posts -ErrorAction SilentlyContinue).Count
    $a = "-NoProfile -ExecutionPolicy Bypass -File `"$($script:wd)`" -Port $Port -GatewayTaskName `"$Task`" -SlowStartupMin 0 $More"
    if ($More -notmatch 'StallWarnSec') { $a += ' -StallWarnSec 0' }
    if ($More -notmatch 'LowDiskGB') { $a += ' -LowDiskGB 0' }
    if ($More -notmatch 'SlowProbeSec') { $a += ' -SlowProbeSec 1' }
    if ($More -notmatch 'ChannelEveryMin') { $a += ' -ChannelEveryMin 0' }
    if ($More -notmatch 'JobEveryMin') { $a += ' -JobEveryMin 0' }
    if ($More -notmatch 'SecurityEveryHours') { $a += ' -SecurityEveryHours 0' }
    $x = Start-Process $ThisHost -ArgumentList $a -PassThru -WindowStyle Hidden; if (-not $x.WaitForExit(180000)) { Stop-Process -Id $x.Id -Force; throw 'the watchdog run hung' }
    [pscustomobject]@{ Log = (@(Get-Content -LiteralPath $script:wdLog | Select-Object -Skip $l) -join "`n"); Posts = (@(Get-Content -LiteralPath $script:posts -ErrorAction SilentlyContinue | Select-Object -Skip $p) -join "`n") }
}
# A Node.js of a few KB, which says that it's $Version and hands everything else to the real one, with npm's stand-in.
function New-FakeNode([string]$Dir, [string]$Version) {
    New-Item -ItemType Directory -Force $Dir | Out-Null; $q = [char]34; $cs = "$Dir\node.cs"
    Set-Content $cs @"
using System; using System.Diagnostics;
class P { static int Main(string[] a) {
  if (a.Length == 1 && (a[0] == "-v" || a[0] == "--version")) { Console.WriteLine("v$Version"); return 0; }
  string c = Environment.CommandLine; int i = c[0] == '"' ? c.IndexOf('"', 1) + 1 : c.IndexOf(' ');
  Process p = Process.Start(new ProcessStartInfo(@"$NodeExe", i < 1 ? "" : c.Substring(i)) { UseShellExecute = false }); p.WaitForExit(); return p.ExitCode; } }
"@
    $said = & "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo "/out:$Dir\node.exe" $cs; if ($LASTEXITCODE) { throw "csc: $said" }; Remove-Item $cs
    Set-Content "$Dir\npm.cmd" '@echo off', 'set "FAKE_NPM_PREFIX=%~dp0"', "$q%~dp0node.exe$q --no-warnings $q$Fakes\npm.js$q %*", 'exit /b %ERRORLEVEL%'
}
# A stand-in for nodejs.org and npm's registry, with Node.js $Version to get from it.
function New-FakeSite([int]$Port, [string]$Version, [string]$OpenClaw = '2026.12.19') {
    $s = "$Root\site"; $arch = $(if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }); $name = "node-v$Version-win-$arch"; $d = "$s\node\dist\v$Version"
    New-Item -ItemType Directory -Force $d, "$s\npm\openclaw" | Out-Null; New-FakeNode "$Root\pack\$name" $Version
    Add-Type -AssemblyName System.IO.Compression.FileSystem; [IO.Compression.ZipFile]::CreateFromDirectory("$Root\pack", "$d\$name.zip")
    [IO.File]::WriteAllText("$d\SHASUMS256.txt", "$('0' * 64)  node-v$Version.tar.gz`n$((Get-FileHash "$d\$name.zip" -Algorithm SHA256).Hash.ToLower())  $name.zip`n")
    $all = @(foreach ($v in @('27.0.0', $false), @($Version, 'Lithium'), @('25.9.0', $false), @('24.24.0', 'Krypton'), @('22.24.0', 'Jod')) { @{ version = "v$($v[0])"; date = '2026-12-17'; lts = $v[1]; files = @("win-$arch-zip", "win-$arch-msi") } })
    Set-Content "$s\node\dist\index.json" (ConvertTo-Json -InputObject $all -Depth 4) -Encoding ASCII
    Set-Content "$s\npm\openclaw\latest" (ConvertTo-Json @{ name = 'openclaw'; version = $OpenClaw; engines = @{ node = '>=24.16.0 <25 || >=26.1.0' } }) -Encoding ASCII
    [void]$script:procs.Add((Start-Process $NodeExe -ArgumentList "`"$Fakes\site.js`"", $Port, "`"$s`"" -PassThru -WindowStyle Hidden))
    for ($i = 0; $i -lt 100; $i++) { if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { return $s }; Start-Sleep -Milliseconds 100 }
    throw "nothing listens on port $Port"
}
# A stand-in for where known security holes are looked up: GitHub, npm and nodejs.org. All of them made up.
function New-HoleSite([int]$Port) {
    $s = "$Root\holes"; Remove-Folder $s; New-Item -ItemType Directory -Force "$s\gh\repos\openclaw\openclaw", "$s\npm\-\npm\v1\security\advisories", "$s\npm\openclaw", "$s\npm\@openclaw", "$s\node\dist" | Out-Null
    $gh = { param($Id, $Severity, $Title, $Day, $Vulns) @{ ghsa_id = $Id; severity = $Severity; summary = $Title; published_at = "${Day}T10:00:00Z"; vulnerabilities = @($Vulns | ForEach-Object { @{ package = @{ ecosystem = $_[0]; name = $_[1] }; vulnerable_version_range = $_[2]; patched_versions = $_[3] } }) } }
    # The first is fixed in two lines of releases, the second only in the newest, the third in no release yet.
    Save-Json @((& $gh 'GHSA-aaaa-1111-aaaa' 'high' "Example one`n of a hole" '2026-12-10' @(@('npm', 'openclaw', '>= 2026.9.2, < 2026.11.35', '2026.11.35'), @('npm', 'openclaw', '>= 2026.12.1, < 2026.12.17', '2026.12.17')))
        (& $gh 'GHSA-bbbb-2222-bbbb' 'medium' 'Example two' '2026-12-12' @(, @('npm', 'openclaw', '< 2026.12.19', '2026.12.19')))
        (& $gh 'GHSA-cccc-3333-cccc' 'low' 'Example three' '2026-12-14' @(, @('npm', 'openclaw', '<= 2026.12.19', '')))
        (& $gh 'GHSA-dddd-4444-dddd' 'moderate' 'Example of a plugin' '2026-12-15' @(@('npm', '@openclaw/discord', '< 2026.12.18', '2026.12.18'), @('npm', '@openclaw/slack', '< 2026.12.18', '2026.12.18')))
        (& $gh 'GHSA-eeee-5555-eeee' 'critical' 'Example on a phone' '2026-12-15' @(, @('other', 'openclaw', '< 2026.12.19', '')))
        (& $gh 'not an id' 'critical' 'Example without a number' '2026-12-15' @(, @('npm', 'openclaw', '< 2027', '')))) "$s\gh\repos\openclaw\openclaw\security-advisories"
    # npm has one of those too, and one that's only there.
    Save-Json @{ openclaw = @(@{ id = 1; url = 'https://github.com/advisories/GHSA-bbbb-2222-bbbb'; title = 'npm words for two'; severity = 'moderate'; vulnerable_versions = '<2026.12.19' }, @{ id = 2; url = 'https://github.com/advisories/GHSA-ffff-6666-ffff'; title = 'Example only npm has'; severity = 'critical'; vulnerable_versions = '>=2026.12.18 <2026.12.19' })
                  'not asked for' = @(@{ id = 3; url = 'https://github.com/advisories/GHSA-9999-9999-9999'; title = 'Another'; severity = 'high'; vulnerable_versions = '*' }) } "$s\npm\-\npm\v1\security\advisories\bulk"
    Save-Json @(@{ version = 'v26.16.0'; date = '2026-12-20'; security = $false }, @{ version = 'v26.15.0'; date = '2026-12-07'; security = $true }, @{ version = 'v26.14.2'; date = '2026-12-01'; security = $false }, @{ version = 'v26.13.1'; date = '2026-11-20'; security = $true }, @{ version = 'v24.24.1'; date = '2026-12-07'; security = $true }) "$s\node\dist\index.json"
    foreach ($v in '2026.11.35', '2026.12.16', '2026.12.17', '2026.12.18', '2026.12.19') { Set-Content "$s\npm\openclaw\$v" "{`"name`":`"openclaw`",`"version`":`"$v`"}" -Encoding ASCII }; Copy-Item "$s\npm\openclaw\2026.12.19" "$s\npm\openclaw\latest"; Copy-Item "$s\npm\openclaw\2026.11.35" "$s\npm\openclaw\extended-stable"
    [void]$script:procs.Add((Start-Process $NodeExe -ArgumentList "`"$Fakes\site.js`"", $Port, "`"$s`"" -PassThru -WindowStyle Hidden))
    for ($i = 0; $i -lt 100; $i++) { if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { return $s }; Start-Sleep -Milliseconds 100 }
    throw "nothing listens on port $Port"
}
function Use-HoleSite([string]$Text, [int]$Site) { $Text.Replace('https://api.github.com', "http://127.0.0.1:$Site/gh").Replace('https://registry.npmjs.org', "http://127.0.0.1:$Site/npm").Replace('https://nodejs.org', "http://127.0.0.1:$Site/node") }
# A plugin that came from npm.
function New-TestPlugin([string]$Name, [string]$Version, [string]$Folder = "$Name-1") {
    $p = "$env:USERPROFILE\.openclaw\npm\projects\$Folder"; $m = "$p\node_modules\@openclaw\$Name"; New-Item -ItemType Directory -Force $m | Out-Null; Set-Content "$p\package.json" "{`"dependencies`":{`"@openclaw/$Name`":`"x`"}}"
    Set-Content "$m\openclaw.plugin.json" "{`"id`":`"$Name`",`"name`":`"$Name`"}"; Save-Json @{ name = "@openclaw/$Name"; version = $Version; openclaw = @{ compat = @{ pluginApi = ">=$Version" } } } "$m\package.json"
}
# Has a job's text use that site, a port and a watchdog task of the test's, and instead of the user's PATH (and the PC's) one under a key of the test's own.
$script:regKey = ''
function Use-TestPlaces([string]$Text, [int]$Port, [int]$Site) {
    $script:regKey = "Software\OCUT test $PID"; if (-not (Test-Path "HKCU:\$script:regKey")) { [void](New-Item "HKCU:\$script:regKey" -Force) }   # it would empty one that's there
    $all = [ordered]@{ '18789' = "$Port"; 'https://nodejs.org' = "http://127.0.0.1:$Site/node"; 'https://registry.npmjs.org' = "http://127.0.0.1:$Site/npm"; '"OpenClaw Gateway Watchdog"' = "'OCUT no such watchdog'"; "'OpenClaw Gateway Watchdog'" = "'OCUT no such watchdog'"
        "OpenSubKey('Environment', `$true)" = "CreateSubKey('$script:regKey')"; "OpenSubKey('Environment', `$false)" = "CreateSubKey('$script:regKey')"
        "[Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', '1', 'User'); [Environment]::SetEnvironmentVariable('OpenClawUpgradeToolPing', `$null, 'User')" = ''
        "[Environment]::GetEnvironmentVariable('Path', `$scope)" = "`$(if (`$scope -eq 'User') { (Get-ItemProperty -LiteralPath 'HKCU:\$script:regKey').Path })"; "[Environment]::GetEnvironmentVariable('Path', 'Machine')" = '$null' }
    foreach ($k in $all.Keys) { $Text = $Text.Replace($k, $all[$k]) }
    if ($Text -match "'Environment'|SetEnvironmentVariable\(|Global\\OpenClaw(?!UpgradeToolAtWork)") { throw "this would touch the real PC: $($Matches[0])" }
    $Text
}
function Set-TestPath([string]$Path) { Set-ItemProperty -LiteralPath "HKCU:\$script:regKey" -Name Path -Value $Path -Type ExpandString }
function Get-TestPath { "$((Get-Item -LiteralPath "HKCU:\$script:regKey").GetValue('Path', '', 'DoNotExpandEnvironmentNames'))" }
function Complete-Tests {
    if ($script:regKey) { Remove-Item -LiteralPath "HKCU:\$script:regKey" -Recurse -Force -ErrorAction SilentlyContinue }
    if ($env:FAKE_GATEWAY_PID -and (Test-Path -LiteralPath $env:FAKE_GATEWAY_PID)) { Stop-FakeGateway }
    foreach ($p in @($script:procs)) { try { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force } } catch {} }
    foreach ($n in $script:tasks) { Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue }
    # A stand-in gateway that was only just starting has no known process number yet; left alone, it
    # keeps its port and the same test under the next PowerShell fails. Its command line names our folder.
    if ($script:tasks) {
        for ($i = 0; $i -lt 10; $i++) {
            $mine = @(Get-CimInstance Win32_Process -Filter "Name='node.exe' OR Name='powershell.exe' OR Name='conhost.exe'" | Where-Object { $_.ProcessId -ne $PID -and "$($_.CommandLine)".Contains("$Root\") })
            if (-not $mine) { break }
            foreach ($p in $mine) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }; Start-Sleep -Milliseconds 300
        }
    }
    Start-Sleep -Milliseconds 300; Remove-Folder $Root
    Write-Host "  $($script:passed) passed, $($script:failed) failed"
    exit $(if ($script:failed -or -not $script:passed) { 1 } else { 0 })
}
New-Item -ItemType Directory -Force $Root | Out-Null
# Runs a test file's body. A mistake in it must not leave servers and tasks behind, or look like a pass.
function Invoke-Tests([scriptblock]$Body) {
    try { . $Body }
    catch { $script:failed++; $m = "stopped: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber) of $([IO.Path]::GetFileName("$($_.InvocationInfo.ScriptName)")))"; Write-Host "  FAIL  $m"; if ($env:GITHUB_ACTIONS) { Write-Host "::error::$m" } }
    finally { Complete-Tests }
}
