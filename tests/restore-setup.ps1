# Shared by the restore tests: a home with a stand-in gateway that runs, and the restore job made to use it.
# Dot-sourced after $Name and $port are set.
$h = New-TestHome $Name; $oc = "$h\.openclaw"; $b = "$h\OpenClawBackups"; $task = "OCUT $Name gateway $PID"; $dog = "OCUT $Name watchdog $PID"
New-Item -ItemType Directory -Force "$oc\state", "$oc\workspace", "$oc\scripts", "$oc\onlyhere", "$h\.agents\skills\animate" | Out-Null
foreach ($f in @{ 'openclaw.json' = '{"made":"LIVE"}'; 'state\openclaw.sqlite' = 'LIVE'; 'state\openclaw.sqlite-wal' = 'LIVE journal'; 'workspace\live.md' = 'LIVE'; 'gateway.cmd' = 'LIVE'; 'scripts\upgrade-gui.ps1' = 'LIVE'; 'logs\live.log' = 'LIVE'; 'onlyhere\x.txt' = 'LIVE' }.GetEnumerator()) { Set-Content "$oc\$($f.Key)" $f.Value }
Set-Content "$h\.agents\skills\animate\SKILL.md" 'skill'; Copy-Script 'openclaw-backup.ps1' "$oc\openclaw-backup.ps1"
New-FakeGateway $h $port $task; New-TestTask $task; New-TestTask $dog; & $NodeExe "$h\start-gateway.js"
function Wait-Up { for ($i = 0; $i -lt 600; $i++) { if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) { return $true }; Start-Sleep -Milliseconds 200 }; $false }
if (-not (Wait-Up)) { $i = Get-ScheduledTaskInfo -TaskName $task; throw "the stand-in gateway did not start: task $((Get-ScheduledTask -TaskName $task).State), last run $($i.LastRunTime), result $($i.LastTaskResult), process started: $(Test-Path "$h\gateway.pid")" }
$text = Get-ScriptText 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'packageSwapSrc', 'upgradeHistorySrc', 'channelSrc', 'pluginFitSrc', 'restoreJobScriptText'
foreach ($r in @(@('$l.Port -eq 18789', "`$l.Port -eq $port"), @('"OpenClaw Gateway Watchdog"', "`"$dog`""), @('Wait-GatewayPort 300 2700', 'Wait-GatewayPort ([int]$env:OCUT_SOFT) ([int]$env:OCUT_HARD)'))) { if (-not $text.Contains($r[0])) { throw "the restore job doesn't contain $($r[0])" }; $text = $text.Replace($r[0], $r[1]) }
$text = Add-DirectStart $text $h
# In a runspace of its own, as the tool does it.
function Restore([string]$Archive, [bool]$Workspace = $true, [int]$Soft = 60, [int]$Hard = 60) {
    $env:OCUT_SOFT = $Soft; $env:OCUT_HARD = $Hard; $ps = [powershell]::Create(); [void]$ps.AddScript($text); foreach ($a in $Archive, "$oc\openclaw-backup.ps1", $task, $Workspace, $false) { [void]$ps.AddArgument($a) }
    try { @($ps.Invoke() | ForEach-Object { "$_" }) -join "`n" } finally { $ps.Dispose() }
}
function Tree([string]$Dir) { $t = @{}; foreach ($f in [IO.Directory]::GetFiles("\\?\$Dir", '*', 'AllDirectories')) { $r = $f.Substring($Dir.Length + 5); if ($r -notmatch '^logs') { $t[$r] = [BitConverter]::ToString([Security.Cryptography.MD5]::Create().ComputeHash([IO.File]::ReadAllBytes($f))) } }; $t }
function Changed($a, $b) { @(@($a.Keys | Where-Object { $a[$_] -ne $b[$_] }) + @($b.Keys | Where-Object { -not $a.ContainsKey($_) })) }
function Left { @(Get-ChildItem $h -Force -Directory | Where-Object { $_.Name -match '^(OpenClawRestore-|\.openclaw-before-restore-)' } | ForEach-Object { $_.Name }) }
function Made { (Read-Json "$oc\openclaw.json").made }
