# For the upgrade*.test.ps1 files, after lib.ps1: OpenClaw 2026.12.16 from a stand-in npm, with a gateway
# task that runs, and the tool's upgrade job as a function. $Name: the home folder's, $port: the gateway's.
$h = New-TestHome $Name; $oc = "$h\.openclaw"; $b = "$h\OpenClawBackups"; $task = "OCUT $Name gateway $PID"; $dog = "OCUT $Name watchdog $PID"
$npm = "$h\AppData\Roaming\npm"; $pkg = "$npm\node_modules\openclaw"; $kept = "$npm\.openclaw-previous"; Set-Content "$oc\openclaw.json" '{}'
$env:FAKE_NPM = ''; $env:FAKE_DOCTOR = ''; $env:FAKE_VERSION_SAYS = ''
function Version([string]$Dir = $pkg) { try { (Read-Json "$Dir\package.json").version } catch { 'none' } }
function Up([int]$Sec = 240) { for ($i = 0; $i -lt $Sec * 5; $i++) { if ((Test-Path "$h\gateway.pid") -and (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) { return $true }; Start-Sleep -Milliseconds 200 }; $false }
function Installs { @(Get-Content "$h\npm.txt" -ErrorAction SilentlyContinue) }
function Left { @(Get-ChildItem $npm -Force | Where-Object { $_.Name -like '.openclaw-*' } | ForEach-Object { $_.Name }) -join ',' }
& $NodeExe "$Fakes\npm.js" install -g 'openclaw@2026.12.16' | Out-Null; Remove-Item "$h\npm.txt"
New-FakeGateway $h $port $task; New-TestTask $task; New-TestTask $dog; & $NodeExe "$h\start-gateway.js"; if (-not (Up)) { throw 'the stand-in gateway did not start' }
# The gateway's task does nothing here: starting it starts the stand-in directly (see Add-DirectStart).
$text = Get-ScriptText 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'packageSwapSrc', 'upgradeHistorySrc', 'channelSrc', 'pluginFitSrc', 'upgradeScriptText'
$changes = @(@('$l.Port -eq 18789', "`$l.Port -eq $port"), @('-LocalPort 18789', "-LocalPort $port"), @('"OpenClaw Gateway Watchdog"', "`"$dog`""), @('Wait-GatewayPort 300 2700', 'Wait-GatewayPort 240 240'), @('[int]$Sec = 30', '[int]$Sec = 2'), @('[int]$Port = 18789', "[int]`$Port = $port")); $env:FAKE_CHANNELS = 'discord=ok;slack=The token was refused'
foreach ($r in $changes) { if (-not $text.Contains($r[0])) { throw "the upgrade job doesn't contain $($r[0])" }; $text = $text.Replace($r[0], $r[1]) }
$text = Add-DirectStart $text $h
# When each line came in is in $script:when (Invoke-Job).
function Upgrade([string]$To) { Invoke-Job $text @($To, $task, $b, $false) }
$watched = { (Get-ScheduledTask -TaskName $dog).State -ne 'Disabled' }
