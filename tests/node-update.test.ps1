# The Node.js update: a new version from (a stand-in for) nodejs.org next to the old one, gateway.cmd and the user's PATH
# pointed at it, and everything as it was when the download is no good or the gateway doesn't come back.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $port = 18965; $site = 18966; $h = New-TestHome 'node'; $oc = "$h\.openclaw"; $task = "OCUT node gateway $PID"; $s = New-FakeSite $site '26.15.1'
    $old = "$h\tools\node-26.1.0"; $new = "$h\tools\node-26.15.1"; New-FakeNode $old '26.1.0'; $env:PATH = "$Fakes;$old;$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"
    New-FakeGateway $h $port $task; New-TestTask $task; & $NodeExe "$h\start-gateway.js"
    $up = { for ($i = 0; $i -lt 300; $i++) { if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) { return $true }; Start-Sleep -Milliseconds 200 }; $false }; if (-not (& $up)) { throw 'the stand-in gateway did not start' }
    $text = Use-TestPlaces (Get-ScriptText 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'nodeFetchSrc', 'nodeJobScriptText') $port $site
    $wait = 'Wait-GatewayPort 300 2700'; if (-not $text.Contains($wait)) { throw "the job doesn't contain $wait" }; $text = Add-DirectStart $text $h
    $cmd = "@echo off`r`n`"$old\node.exe`" `"$h\x\openclaw\dist\index.js`" gateway --port $port`r`n"; [IO.File]::WriteAllText("$oc\gateway.cmd", $cmd); Set-TestPath "$old;C:\Keep this"; $arch = $(if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' })
    $run = { param($Wait) $env:PATH = "$Fakes;$old;$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"; Invoke-Job ($text.Replace('Wait-GatewayPort 300 2700', "Wait-GatewayPort $Wait $Wait")) @('26.15.1', 'portable', $old, $arch, $task) }

    $sums = "$s\node\dist\v26.15.1\SHASUMS256.txt"; $good = [IO.File]::ReadAllText($sums); [IO.File]::WriteAllText($sums, ($good -replace '(?m)^[0-9a-f]{8}(?=.*\.zip)', 'deadbeef')); $id = Get-Content "$h\gateway.pid"
    $l = & $run 240; [IO.File]::WriteAllText($sums, $good)
    Check 'a wrong checksum: nothing changed, and the gateway was never stopped' ($l -match "FAILED: the download's SHA-256 doesn't match" -and $l -match 'Nothing was changed\.' -and $l -match '__RESULT__:FAIL' -and -not (Test-Path $new) -and [IO.File]::ReadAllText("$oc\gateway.cmd") -eq $cmd -and (Get-Content "$h\gateway.pid") -eq $id) $l

    Remove-Item "$h\gateway-works"; $l = & $run 8
    Check "a gateway that doesn't come back: the old Node.js is put back" ($l -match "didn't come back up on Node 26\.15\.1" -and $l -match '__RESULT__:FAIL' -and [IO.File]::ReadAllText("$oc\gateway.cmd") -eq $cmd -and (Get-TestPath) -eq "$old;C:\Keep this") "$(Get-TestPath) / $l"

    Set-Content "$h\gateway-works" 1; $l = & $run 240
    Check 'the update went through, with the copy that was there already' ($l -match '__RESULT__:OK' -and $l -match 'already in .*no download needed' -and $l -notmatch 'FAILED|ERROR') $l
    Check 'gateway.cmd names the new one, and is kept as it was next to it' ([IO.File]::ReadAllText("$oc\gateway.cmd") -eq $cmd.Replace($old, $new) -and [IO.File]::ReadAllText("$oc\gateway.cmd.pre-node-26.15.1") -eq $cmd)
    Check 'so does the PATH; the old folder stays' ((Get-TestPath) -eq "$new;C:\Keep this" -and (Test-Path "$old\node.exe")) (Get-TestPath)
}
