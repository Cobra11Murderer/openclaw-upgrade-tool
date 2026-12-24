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
function Remove-Folder([string]$Path) { if (Test-Path -LiteralPath $Path) { & cmd.exe /c rd /s /q "\\?\$Path" 2>$null | Out-Null } }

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
function Stop-FakeGateway { try { $p = Get-Process -Id ([int](Get-Content -LiteralPath $env:FAKE_GATEWAY_PID)) -ErrorAction Stop; if ($p.ProcessName -eq 'node') { $p | Stop-Process -Force } } catch {} }
# A scheduled task under a test name, removed at the end.
function New-TestTask([string]$Name, [string]$Exe = 'cmd.exe', [string]$Arguments = '/c exit 0') {
    $script:tasks += $Name
    Register-ScheduledTask -TaskName $Name -Action (New-ScheduledTaskAction -Execute $Exe -Argument $Arguments) -Force | Out-Null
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
    Copy-Script 'gateway-watchdog.ps1' $script:wd $Replace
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
    $x = Start-Process $ThisHost -ArgumentList $a -PassThru -WindowStyle Hidden; if (-not $x.WaitForExit(180000)) { Stop-Process -Id $x.Id -Force; throw 'the watchdog run hung' }
    [pscustomobject]@{ Log = (@(Get-Content -LiteralPath $script:wdLog | Select-Object -Skip $l) -join "`n"); Posts = (@(Get-Content -LiteralPath $script:posts -ErrorAction SilentlyContinue | Select-Object -Skip $p) -join "`n") }
}
function Complete-Tests {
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
