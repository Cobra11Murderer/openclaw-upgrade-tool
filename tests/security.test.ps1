# Known security holes, which releases this PC goes with, and the Security Check: who else can read OpenClaw's data,
# and what OpenClaw's own check says. Every hole in here is made up.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'security' '2026.12.16'; $oc = "$h\.openclaw"; $port = 18970; $site = 18971; $s = New-HoleSite $site
    & icacls.exe $h /inheritance:r /grant "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value):(OI)(CI)F" '*S-1-5-18:(OI)(CI)F' | Out-Null   # nobody else, whatever the folder for temporary files allows
    . ([scriptblock]::Create((Use-HoleSite (Get-ScriptText 'securitySrc') $site))); . ([scriptblock]::Create((Get-ScriptText 'folderAccessSrc')))
    $cache = "$oc\upgrade-tool-security.json"; $ids = { param($Holes) @($Holes | ForEach-Object { "$($_.id)".Substring(5, 4) }) -join ',' }
    function Set-CacheAge([double]$Hours) { $j = Read-Json $cache; $j.at = (Get-Date).AddHours(-$Hours).ToString('s'); Save-Json $j $cache }
    function Get-Asked { @(Get-Content -LiteralPath "$s\asked.txt" -ErrorAction SilentlyContinue).Count }

    # Versions and ranges
    $order = '2026.7.1-alpha.1', '2026.7.1-beta.2', '2026.7.1-beta.10', '2026.7.1', '2026.7.1-2', '2026.7.2', '2026.10.1'; $keys = @($order | ForEach-Object { ConvertTo-VersionKey $_ })
    $sorted = [string[]]$keys.Clone(); [array]::Sort($sorted, [StringComparer]::Ordinal); Check 'versions sort in the order they came out' (($sorted -join ' ') -ceq ($keys -join ' ')) ($keys -join ' ')
    $yes = @(@('< 2026.7.1', '2026.6.30'), @('< 2026.7.1', '2026.7.1-beta.2'), @('>= 2026.2.26, < 2026.7.1', '2026.2.26'), @('>=2026.2.26 <2026.7.1', '2026.3.1'), @('<= 2026.7.1', '2026.7.1'), @('= 2026.7.1', '2026.7.1'), @('< 2026.1.1 || >= 2026.7.1, < 2026.7.3', '2026.7.2'), @('*', '1.0.0'))
    $no = @(@('< 2026.7.1', '2026.7.1'), @('>= 2026.2.26, < 2026.7.1', '2026.2.25'), @('= 2026.7.1', '2026.7.1-2'), @('< 2026.1.1 || >= 2026.7.1, < 2026.7.3', '2026.7.3'), @('', '1.0.0'), @('something else', '1.0.0'), @('< 2026.7.1', 'unknown'))
    $bad = @($yes | Where-Object { -not (Test-HoleRange $_[0] $_[1]) }) + @($no | Where-Object { Test-HoleRange $_[0] $_[1] }); Check 'which versions a range has in it' (-not $bad) (@($bad | ForEach-Object { "$_" }) -join ' / ')

    # Looking them up
    New-TestPlugin 'discord' '2026.12.16'; New-TestPlugin 'discord' '2026.12.10' 'discord-0'; New-Item -ItemType Directory "$oc\npm\projects\discord-0\.openclaw-retained-npm-installs" | Out-Null
    $i = Update-SecurityInfo '2026.12.16' '2026.12.19' '26.13.0'
    Check 'both lists together, each hole once' ((@($i.from) -join ',') -eq 'github,npm' -and (& $ids @($i.list | Sort-Object id)) -eq 'aaaa,bbbb,cccc,dddd,ffff') "$(@($i.from) -join ',') $(& $ids $i.list)"
    Check 'worst first, with what it was fixed in, on one line' ((& $ids (Get-Holes $i '2026.12.16')) -eq 'aaaa,bbbb,cccc' -and (Get-Holes $i '2026.12.16')[0].title -eq 'Example one of a hole' -and (Get-Holes $i '2026.12.16')[0].fixed -eq '2026.11.35, 2026.12.17') "$(Get-Holes $i '2026.12.16' | ConvertTo-Json -Compress)"
    Check 'other versions have others' ((& $ids (Get-Holes $i '2026.12.18')) -eq 'ffff,bbbb,cccc' -and (& $ids (Get-Holes $i '2026.12.19')) -eq 'cccc' -and -not (Get-Holes $i '2026.12.20') -and (& $ids (Get-Holes $i '2026.11.35')) -eq 'bbbb,cccc')
    $o = @(Get-OpenHoles $i '2026.12.16'); Check 'with the plugin, in the release it has now' ((& $ids $o) -eq 'aaaa,bbbb,cccc,dddd' -and $o[3].in -eq '@openclaw/discord 2026.12.16' -and $o[0].in -eq 'OpenClaw 2026.12.16') "$($o | ConvertTo-Json -Compress)"
    Check 'in words' ((Format-Holes $o) -eq '4 known security holes (1 high, 2 medium, 1 low)' -and (Format-Holes $o[0]) -eq '1 known security hole (high)') (Format-Holes $o)
    Check 'Node.js: the newest security release of the same line' ($i.node.version -eq '26.13.0' -and $i.node.fixedIn -eq '26.15.0' -and $i.node.day -eq '2026-12-07') "$($i.node | ConvertTo-Json -Compress)"
    $a = Get-Content -LiteralPath "$s\asked.txt" -Raw; Check 'it asks with names and versions, and nothing else' ($a -match '(?m)^POST \S+/bulk \{"openclaw":\["2026\.12\.16","2026\.12\.19"\],"@openclaw/discord":\["2026\.12\.16"\]\}\s*$' -and @($a -split "`n" | Where-Object { $_.Trim() }).Count -eq 3) $a
    $n = Get-Asked; $j = Update-SecurityInfo '2026.12.16'; Check 'not asked again within a day' ((Get-Asked) -eq $n -and (& $ids $j.list) -eq (& $ids $i.list) -and $j.node.fixedIn -eq '26.15.0')
    $j = Update-SecurityInfo '2026.12.16' '2026.12.20'; Check 'but for a version it was not asked about' ((Get-Asked) -gt $n -and @($j.asked) -contains 'openclaw@2026.12.20' -and @($j.asked) -contains 'node@26.13.0')
    $n = Get-Asked; Set-CacheAge 21; $j = Update-SecurityInfo '2026.12.16'; Check 'and again the next day' ((Get-Asked) -gt $n)

    # When they don't answer
    $list = "$s\gh\repos\openclaw\openclaw\security-advisories"; Rename-Item $list 'gone'; Set-CacheAge 21; $j = Update-SecurityInfo '2026.12.16' '2026.12.19'
    Check "only npm answers: what GitHub's list said before still holds" ((@($j.from) -join ',') -eq 'npm' -and (& $ids (Get-Holes $j '2026.12.16')) -eq 'aaaa,bbbb,cccc') "$(@($j.from) -join ',') $(& $ids $j.list)"
    $n = Get-Asked; Set-CacheAge 1; $j = Update-SecurityInfo '2026.12.16'; $m = Get-Asked; Set-CacheAge 3; $j = Update-SecurityInfo '2026.12.16'; Check 'then it asks again after two hours' ($m -eq $n -and (Get-Asked) -gt $m)
    $bulk = "$s\npm\-\npm\v1\security\advisories\bulk"; Rename-Item $bulk 'gone'; Set-CacheAge 21; $was = Get-Content -LiteralPath $cache -Raw; $j = Update-SecurityInfo '2026.12.16'
    Check 'nobody does: the old answer, unchanged' ($j -and (Get-Content -LiteralPath $cache -Raw) -eq $was -and -not @(Get-ChildItem $oc | Where-Object { $_.Name -like 'upgrade-tool-security.json?*' }))
    Remove-Item $cache; Check 'nor did they ever: nothing is claimed' ($null -eq (Update-SecurityInfo '2026.12.16') -and -not (Test-Path $cache) -and -not (Get-OpenHoles $null '2026.12.16'))
    Set-Content $cache '{ broken'; Rename-Item "$(Split-Path $list)\gone" 'security-advisories'; $j = Update-SecurityInfo '2026.12.16'; Check 'a damaged file is replaced' ((& $ids (Get-Holes $j '2026.12.16')) -eq 'aaaa,bbbb,cccc'); Rename-Item "$(Split-Path $bulk)\gone" 'bulk'

    Check 'which one is newer' ((Test-NewerVersion '2026.12.19' '2026.12.16') -and (Test-NewerVersion '2026.12.16-2' '2026.12.16') -and -not (Test-NewerVersion '2026.11.35' '2026.12.16') -and -not (Test-NewerVersion '2026.12.16' '2026.12.16') -and -not (Test-NewerVersion '' '2026.12.16'))

    # The line of releases
    $prefs = "$oc\upgrade-tool-watchdog.json"; $conf = "$oc\openclaw.json"; $lines = { @(foreach ($c in $args) { Set-Content $conf $c; Get-ReleaseLine }) -join ',' }
    Check "OpenClaw's own setting is followed, however it's written" ((& $lines '{"update":{"channel":"extended-stable"}}' "{ // mine`n  update: { auto: { enabled: true }, channel: 'extended-stable', }, }" '{"update":{"channel":"stable"},"x":{"channel":"extended-stable"}}' '{"update":{"channel":"beta"}}' '{}') -eq 'extended-stable,extended-stable,latest,latest,latest')
    Set-Content $conf '{"update":{"channel":"extended-stable"}}'; Save-Json @{ releases = 'latest' } $prefs; $a = Get-ReleaseLine; $b = Get-ReleaseLine -OpenClaws; Remove-Item $conf; Save-Json @{ releases = 'extended-stable' } $prefs; $c = Get-ReleaseLine; Save-Json @{ releases = 'nonsense' } $prefs; $d = Get-ReleaseLine
    Check "the tool's Settings come first" ("$a,$b,$c,$d" -eq 'latest,extended-stable,extended-stable,latest') "$a,$b,$c,$d"
    $check = { Invoke-Job (Get-ScriptText 'openClawProcSrc', 'openClawFindSrc', 'securitySrc', 'versionScriptText') @() }; Save-Json @{ releases = 'extended-stable' } $prefs; $a = & $check; Remove-Item $prefs; $b = & $check
    Check 'the version check asks for the newest of that line' ($a -match '__LINE__:extended-stable' -and $a -match '__LATEST__:2026\.11\.35' -and $b -match '__LINE__:latest' -and $b -match '__LATEST__:2026\.12\.19') "$a / $b"

    $tok = $null; $err = $null; $wd = [System.Management.Automation.Language.Parser]::ParseFile("$Repo\gateway-watchdog.ps1", [ref]$tok, [ref]$err); $ui = [System.Management.Automation.Language.Parser]::ParseInput((Get-ScriptText 'securitySrc'), [ref]$tok, [ref]$err)
    $isFn = { param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] }; $theirs = @{}; foreach ($f in $wd.FindAll($isFn, $true)) { $theirs[$f.Name] = "$f" }; $mine = @($ui.FindAll($isFn, $true))
    Check 'the watchdog has the same functions' ($mine.Count -ge 9 -and -not @($mine | Where-Object { ($theirs[$_.Name] -replace "`r") -cne ("$_" -replace "`r") })) (@($mine | Where-Object { ($theirs[$_.Name] -replace "`r") -cne ("$_" -replace "`r") } | ForEach-Object { $_.Name }) -join ', ')

    # The pre-flight check
    $pre = { param($Target) $t = Use-HoleSite (Get-ScriptText 'openClawProcSrc', 'packageSwapSrc', 'upgradeHistorySrc', 'channelSrc', 'pluginFitSrc', 'securitySrc', 'releaseNotesSrc', 'preflightScriptText') $site; Invoke-Job $t.Replace('18789', "$port") @($Target, "$h\OpenClawBackups", "OCUT no such task") }
    $o = & $pre 'latest'; Check 'before an upgrade: what it closes, and what stays' ($o -match '(?m)^  ok  closes 2 known security holes \(1 high, 1 medium\):\s+Example one of a hole \(high, fixed in 2026\.11\.35, 2026\.12\.17\)' -and $o -match '(?m)^  --  1 known security hole \(low\) is still open in 2026\.12\.19 too' -and $o -match '__TARGET__:2026\.12\.19\|2026\.12\.16') $o
    $o = & $pre '2026.12.18'; Check 'one that opens a bad one: a warning' ($o -match '(?m)^  ! 2026\.12\.18 has 1 known security hole \(critical\) that 2026\.12\.16 doesn''t have:\s+Example only npm has \(critical') $o
    $o = & $pre 'extended-stable'; Check 'the newest extended-stable release, and that it is a step back' ($o -match '__TARGET__:2026\.11\.35\|2026\.12\.16' -and $o -match 'is a DOWNGRADE' -and $o -match 'closes 1 known security hole \(high\)') $o

    # Who can get into a folder
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; $d = "$h\data"; New-Item -ItemType Directory "$d\sub" -Force | Out-Null; Set-Content "$d\sub\file.txt" 'x'
    $who = { param($Path) @(Get-OtherReaders $Path | ForEach-Object { "$($_.Sid)$(if ($_.Read) { ' r' })$(if ($_.Write) { ' w' })$(if ($_.Inherited) { ' i' })$(if ($_.Wide) { ' wide' })" }) -join ',' }
    Check 'nobody but the user and Windows' (-not (Get-OtherReaders $d)) (& $who $d)
    & icacls.exe $d /grant '*S-1-5-32-545:(OI)(CI)RX' '*S-1-5-32-546:(OI)(CI)M' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    $acl = Get-Acl $d; $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-21-1-2-3-4444'), 'ReadAndExecute', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))); Set-Acl $d $acl
    Check 'users may read, guests also write; administrators and accounts that are gone are left out' ((& $who $d) -in 'S-1-5-32-545 r wide,S-1-5-32-546 r w wide', 'S-1-5-32-546 r w wide,S-1-5-32-545 r wide') (& $who $d)
    Check 'a folder in it: handed down' ((& $who "$d\sub") -match 'S-1-5-32-545 r i wide' -and (& $who "$d\sub") -match 'S-1-5-32-546 r w i wide') (& $who "$d\sub")
    & icacls.exe $d /deny '*S-1-5-32-546:(OI)(CI)R' | Out-Null; Check 'denied is not allowed' ((& $who $d) -eq 'S-1-5-32-545 r wide') (& $who $d); & icacls.exe $d /remove:d '*S-1-5-32-546' | Out-Null; & icacls.exe $d /grant '*S-1-5-32-546:(OI)(CI)M' | Out-Null   # denying took it out of the other rule

    # Taking it away
    $fixText = Get-ScriptText 'openClawProcSrc', 'invokeOpenClawCommandSrc', 'folderAccessSrc', 'diagFixSrc'
    $fix = { param($Path, $Sids) Invoke-Job $fixText @('folder-access', (ConvertTo-Json -Compress -Depth 4 -InputObject @(@{ p = $Path; s = @($Sids) })), 'none') }
    $o = & $fix "$d\sub" 'S-1-5-32-545', 'S-1-5-32-546'; $f = (Get-Acl "$d\sub").GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -in $me, 'S-1-5-18', 'S-1-5-32-544' }
    Check 'taken away from the folder, not from the one above; the user, Windows and administrators keep theirs' (-not (Get-OtherReaders "$d\sub") -and (& $who $d) -match '545' -and @($f.IdentityReference.Value | Select-Object -Unique).Count -eq 3 -and $o -notmatch 'FAILED' -and (Get-Content "$d\sub\file.txt") -eq 'x') "$o / $(& $who "$d\sub")"
    Check 'and from the files in it' (-not (Get-OtherReaders "$d\sub\file.txt")) (& $who "$d\sub\file.txt")
    $back = @($o -split "`n" | Where-Object { $_ -match 'To give it back:  (icacls .*)$' } | ForEach-Object { $_ -replace '^.*To give it back:  ' }); foreach ($b in $back) { & cmd.exe /d /c "$b >nul" }; Check 'the line that gives it back does' ($back.Count -eq 2 -and (& $who "$d\sub") -match '545 r wide' -and (& $who "$d\sub") -match '546 r w wide') "$back / $(& $who "$d\sub")"
    $o = & $fix $d 'S-1-5-32-545'; Check 'only the ones that were asked for' ((& $who $d) -eq 'S-1-5-32-546 r w wide' -and $o -notmatch 'FAILED') "$o / $(& $who $d)"
    & icacls.exe $d /inheritance:r /grant '*S-1-5-32-545:(OI)(CI)M' | Out-Null; & icacls.exe $d /remove:g "*$me" | Out-Null; $o = & $fix $d 'S-1-5-32-545', 'S-1-5-32-546'
    Set-Content "$d\new.txt" 'y'; Check "a user who only got in as part of that group isn't locked out" (-not (Get-OtherReaders $d) -and (Get-Content "$d\new.txt") -eq 'y' -and (Get-Content "$d\sub\file.txt") -eq 'x') "$o / $(& $who $d)"
    $o = & $fix "$env:SystemDrive\" 'S-1-5-21-1-2-3-4444'; Check 'the top of a drive is never touched' (-not "$o".Trim()) $o
    $o = & $fix $d 'S-1-5-32-545'; Check 'nothing to do: says so' ($o -match 'nobody else has access any more') $o

    # OpenClaw's own check, in plain words
    . ([scriptblock]::Create((Get-ScriptText 'doctorNotesSrc') + "`r`n" + (Get-ScriptText 'diagResultSrc') + (Get-ScriptText 'auditWordsSrc')))
    $audit = { param($Findings) "a line before`n" + (ConvertTo-Json -Depth 5 @{ findings = @($Findings | ForEach-Object { @{ checkId = $_[0]; severity = $_[1]; title = "Title of $($_[0])"; detail = $_[2]; remediation = 'Do it.' } }) }) }
    $t = & $audit @(@('summary.attack_surface', 'info', 'x'), @('gateway.bind_no_auth', 'critical', 'a'), @('something.new', 'warn', 'b 12'), @('plugins.installs_unpinned_npm_specs', 'warn', 'c'), @('channels.discord.dm.open', 'critical', 'd'), @('fs.state_dir.perms_readable', 'warn', 'e'), @('something.new', 'warn', 'b 13'))
    $r = @((ConvertFrom-SecurityAudit $t @() $false $false).Rows); $new = @($r | Where-Object { $_.Finding -eq 'Title of something.new' })[0]; $say = @($r | ForEach-Object { "$($_.Status):$($_.Finding)" }) -join ' | '
    Check 'the same kind once, known ones in plain words, others in its own' ($r.Count -eq 5 -and $say -match 'FAIL:The gateway lets in whoever' -and $say -match 'WARN:Title of something\.new' -and $say -match 'INFO:Plugins get newer versions' -and $say -match 'FAIL:Discord: Anybody can write' -and $new.Detail -match 'b 12\r\nb 13' -and $new.Detail -match 'What it suggests: Do it\.') $say
    Check "what this tool looks at itself isn't said twice" (@((ConvertFrom-SecurityAudit $t @() $true $false).Rows).Count -eq 4)
    $key = $new.Key; Set-HiddenNote "$h\runs.log" $key $true 'security-hidden.json'; $hid = @(Get-HiddenNotes "$h\runs.log" 'security-hidden.json'); $t2 = $t.Replace('b 12', 'b 77')
    Check "a hidden one stays hidden when only a number in it changes, and isn't one of doctor's notes" (@((ConvertFrom-SecurityAudit $t2 $hid $false $false).Rows | Where-Object { $_.Status -eq 'HID' }).Count -eq 1 -and @((ConvertFrom-SecurityAudit $t2.Replace('b 77', 'something else') $hid $false $false).Rows | Where-Object { $_.Status -eq 'HID' }).Count -eq 0 -and -not (Get-HiddenNotes "$h\runs.log"))
    Set-HiddenNote "$h\runs.log" $key $false 'security-hidden.json'; Check 'no answer is none, not a clean one' (-not (Get-HiddenNotes "$h\runs.log" 'security-hidden.json') -and $null -eq (ConvertFrom-SecurityAudit 'Error: no' @() $false $false) -and $null -eq (ConvertFrom-SecurityAudit '{"ok":false}' @() $false $false))

    # All of it, as the window runs it
    & icacls.exe $oc /grant '*S-1-5-32-545:(OI)(CI)RX' | Out-Null; $env:FAKE_AUDIT = 'something.new=warn;fs.config.perms_world_readable=critical'; Save-Json @{ copyTo = "$h\copy" } "$oc\upgrade-tool-backup.json"; New-Item -ItemType Directory "$h\copy" | Out-Null
    $checkSrc = { Get-ScriptText 'doctorNotesSrc', 'openClawProcSrc', 'channelSrc', 'securitySrc', 'diagResultSrc', 'folderAccessSrc', 'auditWordsSrc', 'securityCheckSrc' }
    $all = { $t = Use-HoleSite (& $checkSrc) $site
        $ps = [powershell]::Create(); [void]$ps.AddScript($t.Replace('18789', "$port")).AddArgument('none').AddArgument("$h\runs.log").AddArgument("$h\OpenClawBackups").AddArgument($script:newest); $o = @($ps.Invoke() | Where-Object { $_.Kind -eq 'diag' }); $script:errs = @($ps.Streams.Error) -join ' / '; $ps.Dispose(); $o }
    $script:newest = '2026.12.19'; $rows = @(& $all); $show = @($rows | ForEach-Object { "[$($_.Status)] $($_.Title): $($_.Finding) <$($_.Fix)>" }) -join ' || '
    Check 'holes: how many, and what closes them' ($show -match "\[FAIL\] OpenClaw: OpenClaw 2026\.12\.16 has 3 known security holes \(1 high, 1 medium, 1 low\)\. OpenClaw 2026\.12\.19 closes 2 of them\. <ui-upgrade>" -and $show -match '\[WARN\] Plugins: @openclaw/discord 2026\.12\.16 has 1 known security hole \(medium\) <ui-plugins>') $show
    Check 'each one with a link made from its number' ("$(@($rows | Where-Object { $_.Id -eq 'holes' }).Detail)" -match 'https://github\.com/openclaw/openclaw/security/advisories/GHSA-aaaa-1111-aaaa')
    Check "every account can read OpenClaw's data; the backups are fine" ($show -match "\[FAIL\] OpenClaw's data: Every account on this PC can read it\. <folder-access>" -and $show -match '\[OK\] Backups: ' -and $show -match '\[OK\] Second copy: ') $show
    Check "OpenClaw's own check: what's left of it" ($show -match "\[WARN\] OpenClaw's check: Title of something\.new" -and $show -notmatch 'perms_world' -and -not $script:errs) "$show $($script:errs)"
    $x = @($rows | Where-Object { $_.Fix -eq 'folder-access' })[0]; $o = Invoke-Job $fixText @('folder-access', $x.FixArg, 'none'); $env:FAKE_AUDIT = 'down'; $script:newest = '2026.11.35'; Save-Json @{ releases = 'extended-stable' } $prefs; $rows = @(& $all); $show = @($rows | ForEach-Object { "[$($_.Status)] $($_.Title): $($_.Finding)" }) -join ' || '
    Check 'its button puts that right' ($show -match "\[OK\] OpenClaw's data: Only you" -and $o -notmatch 'FAILED') "$o / $show"
    Check 'on the extended-stable line, with a newer OpenClaw: no upgrade offered' ($show -match "\[FAIL\] OpenClaw: .*\. The releases you go with \(Settings\) don't have the fix yet; newer ones do\." -and -not @($rows | Where-Object { $_.Id -eq 'holes' })[0].Fix) $show
    Check "no answer from OpenClaw's check is said, not taken for a clean one" ($show -match "\[INFO\] OpenClaw's check: OpenClaw's own security check gave no answer") $show

    # The window is closed in the middle: it can't be waited for, and nothing is left running.
    $env:FAKE_AUDIT = 'slow'; $mine = { @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object { "$($_.CommandLine)".Contains($Fakes) -and "$($_.CommandLine)" -match 'security audit' }) }
    $ps = [powershell]::Create(); [void]$ps.AddScript((Use-HoleSite (& $checkSrc) $site).Replace('18789', "$port")).AddArgument('none').AddArgument("$h\runs.log").AddArgument("$h\OpenClawBackups").AddArgument(''); $run = $ps.BeginInvoke()
    for ($i = 0; $i -lt 100 -and -not (& $mine); $i++) { Start-Sleep -Milliseconds 200 }; Start-Sleep -Seconds 2; $was = @(& $mine).Count; [void]$ps.BeginStop($null, $null)
    for ($i = 0; $i -lt 50 -and ((& $mine) -or -not $run.IsCompleted); $i++) { Start-Sleep -Milliseconds 200 }; Check 'closed in the middle: it ends at once, and so does what it started' ($was -eq 1 -and $run.IsCompleted -and -not (& $mine)) "$was before, $(@(& $mine).Count) after, done: $($run.IsCompleted)"
}
