# Installing OpenClaw on a PC that doesn't have it: what is found, which steps are left, and the job that gets Node.js and
# the npm package. Node.js, npm and both websites are stand-ins, and so is the user's PATH.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $port = 18963; $site = 18964; $h = New-TestHome 'install'; $oc = "$h\.openclaw"; $npm = "$h\AppData\Roaming\npm"; $nodes = "$h\AppData\Local\Programs\nodejs"
    $s = New-FakeSite $site '26.15.1'; $env:FAKE_LAUNCHERS = 'real'; $env:FAKE_NPM = ''
    $bare = "$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"; $env:PATH = $bare; Remove-Folder $npm
    $fresh = { $env:PATH = $bare; foreach ($x in $npm, "$h\AppData\Local\Programs", "$h\tools", $oc) { Remove-Folder $x }; Remove-Item "$h\.npmrc", "$h\npm.txt" -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force $oc | Out-Null; $env:FAKE_NPM = ''; Set-TestPath '%USERPROFILE%\bin;C:\Keep this' }
    $src = Use-TestPlaces ((Get-ScriptText 'openClawProcSrc') + "`r`n" + (Get-ScriptText 'openClawFindSrc')) $port $site
    . ([scriptblock]::Create($src)); Import-Function 'upgrade-gui.ps1' 'Get-InstallSteps'
    $nodeInfo = Use-TestPlaces (Get-ScriptText 'nodeInfoSrc') $port $site; $checkText = Use-TestPlaces (Get-ScriptText 'openClawProcSrc', 'openClawFindSrc', 'installCheckSrc') $port $site
    $job = Use-TestPlaces (Get-ScriptText 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'packageSwapSrc', 'nodeFetchSrc', 'openClawFindSrc', 'installScriptText') $port $site
    $whole = { param($Dir, $Version) New-Item -ItemType Directory -Force $Dir | Out-Null; Set-Content "$Dir\package.json" "{`"version`":`"$Version`"}"; Set-Content "$Dir\openclaw.mjs" "console.log('OpenClaw $Version (fake)')" }
    # In a runspace of its own, as the tool does it; what it gives back last.
    $ask = { param($Text, $With) $ps = [powershell]::Create(); [void]$ps.AddScript($Text); foreach ($a in $With) { [void]$ps.AddArgument($a) }; $o = @($ps.Invoke()); $ps.Dispose(); $o[-1] }
    $found = { $f = Find-OpenClaw; "$($f.State) '$($f.Version)'$(if ($f.Gone) { ' gone' })$(if ($f.Data) { ' data' })" }

    # --- What's there
    & $fresh; $x = & $found; Check 'a PC without OpenClaw' ($x -eq "none ''") $x
    Set-Content "$oc\openclaw.json" '{}'; $x = & $found; Check 'the data of one that was removed' ($x -eq "none '' data") $x
    & $whole "$npm\node_modules\openclaw" '2026.12.18'; Set-Content "$npm\openclaw.cmd" '@node "%~dp0\node_modules\openclaw\openclaw.mjs" %*'
    $x = & $found; Check "one whose folder isn't on PATH is found, and this program can use it" ($x -eq "here '2026.12.18' data" -and $env:PATH -like "*;$npm") "$x $env:PATH"
    $env:PATH = $bare; Set-TestPath "$npm;C:\Keep this"; $x = & $found; Check "PATH as it is now counts, not as it was when the tool started" ($x -eq "here '2026.12.18' data" -and $env:PATH -like "*;$npm;C:\Keep this") "$x $env:PATH"
    Remove-Item "$npm\node_modules\openclaw\openclaw.mjs"; $x = & $found; Check 'one without its program files' ($x -eq "none '' gone data") $x
    & $fresh; New-Item -ItemType Directory -Force "$h\pnpm" | Out-Null; & $whole "$h\pnpm\global\5\node_modules\openclaw" '2026.12.17'; Set-Content "$h\pnpm\openclaw.cmd" '@SETLOCAL', '@node "%~dp0\global\5\node_modules\openclaw\openclaw.mjs" %*'
    $env:PATH = "$h\pnpm;$bare"; $x = & $found; Check 'one from pnpm' ($x -eq "here '2026.12.17'") $x
    & $fresh; & $whole "$oc\service\node_modules\openclaw" '2026.12.17'; Set-Content "$oc\gateway.cmd" "@`"C:\node.exe`" `"$oc\service\node_modules\openclaw\dist\index.js`" gateway"
    $f = Find-OpenClaw; Check 'a gateway from a copy without a command is left alone' ($f.State -eq 'elsewhere' -and $f.Why -like "*$oc\service\node_modules\openclaw,*") $f.Why
    Remove-Folder "$oc\service"; $x = & $found; Check 'a gateway task whose program is gone' ($x -eq "none '' gone") $x
    & $fresh; New-Item -ItemType Directory -Force "$oc\bin" | Out-Null; Set-Content "$oc\bin\openclaw.cmd" 'x'; $f = Find-OpenClaw; Check "the desktop app's own is left alone" ($f.State -eq 'elsewhere' -and $f.Why -like '*desktop app*') $f.Why
    & $fresh; $web = Start-Server $port; $f = Find-OpenClaw; Check "something on the gateway's port is left alone" ($f.State -eq 'elsewhere' -and $f.Why -like '*port 18963*program node*share a port.') $f.Why; Stop-Server $web

    # --- Which Node.js
    $asks = '>=24.16.0 <25 || >=26.1.0'; $node = { & $ask $nodeInfo @($true, $asks, $true) }
    $i = & $node; Check 'without a Node.js: the newest LTS that OpenClaw takes' (-not $i.Version -and @($i.Candidates).Count -eq 1 -and $i.Candidates[0].Version -eq '26.15.1' -and $i.Candidates[0].Fits) (ConvertTo-Json $i -Compress)
    New-FakeNode "$h\tools\node-22.24.0" '22.24.0'; $env:PATH = "$h\tools\node-22.24.0;$bare"
    $i = & $node; Check 'a Node.js that is too old' ($i.Version -eq '22.24.0' -and -not $i.Fits -and $i.Kind -eq 'portable' -and @($i.Candidates | Where-Object { $_.Fits })[0].Version -eq '26.15.1' -and $i.Error -like '*outside*') (ConvertTo-Json $i -Compress)
    New-FakeNode "$h\tools\node-25.9.0" '25.9.0'; $env:PATH = "$h\tools\node-25.9.0;$bare"; $i = & $node; Check "one that OpenClaw leaves out" (-not $i.Fits -and @($i.Candidates | Where-Object { $_.Fits })[0].Version -eq '26.15.1') (ConvertTo-Json $i -Compress)
    New-FakeNode "$h\tools\node-26.1.0" '26.1.0'; $env:PATH = "$h\tools\node-26.1.0;$bare"; $i = & $node; Check 'one that fits, with a newer one out' ($i.Fits -and $i.HasNpm -and $i.PathNode -and @($i.Candidates).Count -eq 1 -and $i.Candidates[0].Kind -eq 'same') (ConvertTo-Json $i -Compress)

    # --- The steps
    $none = [pscustomobject]@{ Config = $false; Task = $false; Up = $false; Watchdog = $false }
    $steps = { param($f, $n, $more, $now) $o = @{ State = 'none'; Version = ''; Why = ''; Data = $false; Gone = $false }; foreach ($k in @($f.Keys)) { $o[$k] = $f[$k] }
        $c = @{ Found = [pscustomobject]$o; Latest = '2026.12.19'; Error = ''; Node = $(if ($n) { [pscustomobject]$n }); FreeGB = 50; OtherUser = '' }
        if ($more) { foreach ($k in $more.Keys) { $c[$k] = $more[$k] } }; $w = $none.PSObject.Copy(); if ($now) { foreach ($k in $now.Keys) { $w.$k = $now[$k] } }; Get-InstallSteps ([pscustomobject]$c) $w }
    $fit = @{ Version = '26.1.0'; Fits = $true; PathNode = 'x'; HasNpm = $true; NodeDir = 'C:\n\node-26.1.0'; Kind = 'portable'; Engines = $asks; Manager = ''; Arch = 'x64'; Candidates = @() }; $to = [pscustomobject]@{ Version = '26.15.1'; Fits = $true }
    $old = $fit.Clone(); $old.Version = '22.1.0'; $old.Fits = $false; $old.Candidates = @($to); $no = @{ Version = $null; Fits = $false; NodeDir = $null; PathNode = $null; HasNpm = $false; Kind = 'none'; Engines = $asks; Manager = ''; Arch = 'x64'; Candidates = @($to) }
    $say = { param($r) "$($r.Do) [$($r.Button)] $(@($r.Steps | ForEach-Object { $_.State }) -join ' ') $($r.Stop)" }
    $r = & $steps @{} $no; Check 'nothing there: both, one click' ((& $say $r) -eq 'install [Install Node.js and OpenClaw] next later later later later ' -and $r.Node.Do -eq 'install' -and $r.Node.Dir -eq "$env:LOCALAPPDATA\Programs\nodejs") (& $say $r)
    $r = & $steps @{} $fit; Check 'with a Node.js: OpenClaw only' ((& $say $r) -eq 'install [Install OpenClaw] done next later later later ' -and $r.Node.Do -eq 'use') (& $say $r)
    $r = & $steps @{} $old; Check "an old one is replaced by a newer one next to it" ($r.Node.Do -eq 'install' -and $r.Node.Dir -eq 'C:\n' -and $r.Steps[0].Text -like "*doesn't fit*26.15.1 goes next to it*") $r.Steps[0].Text
    $m = $old.Clone(); $m.Kind = 'msi'; $r = & $steps @{} $m; Check "an installed one is updated by its installer" ($r.Node.Do -eq 'msi' -and $r.Node.Version -eq '26.15.1') $r.Steps[0].Text
    $m = $old.Clone(); $m.Kind = 'nvm'; $m.Manager = 'nvm install {0} ; nvm use {0}'; $r = & $steps @{} $m; Check "one of a version manager is the user's to update" (-not $r.Do -and $r.Steps[0].Text -like '*nvm install 26.15.1 ; nvm use 26.15.1' -and $r.Stop -like 'First update Node.js with nvm*') (& $say $r)
    $m = $fit.Clone(); $m.PathNode = $null; $r = & $steps @{} $m; Check "one that isn't on PATH is put there" ($r.Do -eq 'install' -and $r.Node.Do -eq 'path') (& $say $r)
    $r = & $steps @{} $no @{ Error = "npm's website can't be reached (no such host)"; Latest = '' }; Check 'no internet: says so, and offers nothing' (-not $r.Do -and $r.Stop -like "npm's website can't be reached*Check Again.") (& $say $r)
    $r = & $steps @{} $fit @{ FreeGB = 1.2 }; Check 'too little room' (-not $r.Do -and $r.Stop -like 'Only 1.2 GB is free on drive*') (& $say $r)
    $r = & $steps @{} $fit @{ OtherUser = 'Kim' }; Check "started as someone else" (-not $r.Do -and $r.Stop -like '*but Kim is signed in*') (& $say $r)
    $r = & $steps @{ State = 'elsewhere'; Why = 'It lives in WSL.' } $null; Check 'one that belongs to something else: nothing is offered' (-not $r.Do -and $r.Stop -eq 'It lives in WSL.') (& $say $r)
    $r = & $steps @{ State = 'here'; Version = '2026.12.19' } $fit; Check "then OpenClaw's own setup" ((& $say $r) -eq "onboard [Open OpenClaw's Setup] done done next later later ") (& $say $r)
    $r = & $steps @{ State = 'here' } $fit @{} @{ Config = $true }; Check 'set up, but without a gateway task' ((& $say $r) -eq 'gateway [Set Up the Gateway] done done done next later ') (& $say $r)
    $r = & $steps @{ State = 'here' } $fit @{} @{ Config = $true; Up = $true }; Check "a gateway that's only running in a window" ($r.Do -eq 'gateway' -and $r.Steps[3].Text -like '*without a background task*') (& $say $r)
    $r = & $steps @{ State = 'here' } $fit @{} @{ Config = $true; Task = $true }; Check 'a gateway that is not running' ((& $say $r) -eq 'start [Start the Gateway] done done done next later ') (& $say $r)
    $r = & $steps @{ State = 'here' } $fit @{} @{ Config = $true; Task = $true; Up = $true }; Check 'then Quick setup' ((& $say $r) -eq 'quick [Quick Setup...] done done done done next ') (& $say $r)
    $r = & $steps @{ State = 'here' } $fit @{} @{ Config = $true; Task = $true; Up = $true; Watchdog = $true }; Check 'and nothing after that' ((& $say $r) -eq ' [] done done done done done ') (& $say $r)

    # --- A new PC, from the check to an openclaw that runs
    & $fresh; $c = & $ask $checkText @($nodeInfo, 'latest'); $plan = Get-InstallSteps $c $none
    Check 'the check of a new PC' ($c.Latest -eq '2026.12.19' -and -not $c.Error -and $c.FreeGB -gt 0 -and $plan.Do -eq 'install' -and $plan.Node.Version -eq '26.15.1') (ConvertTo-Json $c -Depth 4 -Compress)
    $l = Invoke-Job $job @($c.Latest, $plan.Node); $n = "$nodes\node-26.15.1"
    Check 'the installation went through' ($l -match '__RESULT__:OK' -and $l -notmatch 'FAILED|ERROR') $l
    Check "Node.js is unpacked, after its checksum was compared" ((Test-Path "$n\node.exe") -and $l -match "SHA-256 matches" -and @(Get-ChildItem $nodes).Count -eq 1) $l
    Check 'the PATH has both folders, and what was there' ((Get-TestPath) -eq "$n;%USERPROFILE%\bin;C:\Keep this;$npm") (Get-TestPath)
    Check "npm puts programs where a Node.js update doesn't lose them" ((Get-Content "$h\.npmrc") -eq "prefix=$npm") "$(Get-Content "$h\.npmrc")"
    Check 'OpenClaw is in place, and nothing else is left' ((Test-Path "$npm\node_modules\openclaw\openclaw.mjs") -and -not @(Get-ChildItem $npm -Force | Where-Object { $_.Name -like '.openclaw*' }).Count) "$(@(Get-ChildItem $npm -Force).Name)"
    Check 'and runs' ($l -match 'Installed: OpenClaw 2026\.12\.19' -and "$(& cmd.exe /d /c 'openclaw --version')" -like 'OpenClaw 2026.12.19*') $l
    $env:PATH = $bare; $x = & $found; Check 'the tool finds it, also when it was started before' ($x -eq "here '2026.12.19'") $x
    $c = & $ask $checkText @($nodeInfo, 'latest'); $plan = Get-InstallSteps $c $none; Check "next is OpenClaw's own setup" ($plan.Do -eq 'onboard' -and $plan.Node.Do -eq 'use') (& $say $plan)
    $was = Get-TestPath; $l = Invoke-Job $job @('2026.12.19', $plan.Node); Check 'once more changes nothing' ($l -match 'is here already' -and $l -match '__RESULT__:OK' -and (Get-TestPath) -eq $was -and @(Get-Content "$h\npm.txt").Count -eq 1) $l

    # --- What can go wrong
    & $fresh; $was = Get-TestPath; $sums = "$s\node\dist\v26.15.1\SHASUMS256.txt"; $good = [IO.File]::ReadAllText($sums); [IO.File]::WriteAllText($sums, ($good -replace '(?m)^[0-9a-f]{8}(?=.*\.zip)', 'deadbeef'))
    $new = @{ Do = 'install'; Dir = $nodes; Version = '26.15.1'; Arch = $c.Node.Arch }; $l = Invoke-Job $job @('2026.12.19', $new); [IO.File]::WriteAllText($sums, $good)
    Check 'a wrong checksum: nothing is unpacked, and nothing changed' ($l -match "FAILED: the download's SHA-256 doesn't match" -and $l -match '__RESULT__:FAIL' -and -not (Test-Path $nodes) -and -not (Test-Path $npm) -and (Get-TestPath) -eq $was) $l
    $env:FAKE_NPM = 'fail'; $l = Invoke-Job $job @('2026.12.19', $new); Check "npm's own words when it can't get OpenClaw, and nothing half there" ($l -match 'npm error code ENOTFOUND' -and $l -match "FAILED: npm couldn't download" -and -not (Test-Path "$npm\node_modules\openclaw") -and -not (Test-Path "$npm\.openclaw-next")) $l
    $env:FAKE_NPM = 'broken'; $l = Invoke-Job $job @('2026.12.19', @{ Do = 'use'; Dir = $n }); Check "one that doesn't start isn't put in place" ($l -match "FAILED: OpenClaw 2026\.12\.19 doesn't start here" -and -not (Test-Path "$npm\openclaw.cmd") -and -not (Test-Path "$npm\.openclaw-next")) $l
    $env:FAKE_NPM = ''; New-Item -ItemType Directory -Force "$npm\node_modules\openclaw\dist" | Out-Null; Set-Content "$npm\node_modules\openclaw\dist\x.js" 1
    $l = Invoke-Job $job @('2026.12.19', @{ Do = 'use'; Dir = $n }); $aside = @(Get-ChildItem $npm -Directory -Filter '.openclaw-incomplete-*')
    Check 'then it works, and what was left of an old one is set aside' ($l -match '__RESULT__:OK' -and $aside.Count -eq 1 -and (Test-Path "$($aside[0].FullName)\dist\x.js") -and (Test-Path "$npm\node_modules\openclaw\openclaw.mjs")) $l
    & $fresh; New-FakeNode "$h\tools\node-22.24.0" '22.24.0'; Set-TestPath "%USERPROFILE%\bin;%USERPROFILE%\tools\node-22.24.0;C:\Keep this"; $env:PATH = "$h\tools\node-22.24.0;$bare"
    $c = & $ask $checkText @($nodeInfo, 'latest'); $plan = Get-InstallSteps $c $none; $l = Invoke-Job $job @($c.Latest, $plan.Node)
    Check 'an old Node.js: the new one takes its place on PATH, the old folder stays' ($l -match '__RESULT__:OK' -and (Get-TestPath) -eq "%USERPROFILE%\bin;$h\tools\node-26.15.1;C:\Keep this;$npm" -and (Test-Path "$h\tools\node-22.24.0\node.exe")) "$(Get-TestPath) / $l"
}
