# Plugins of a newer OpenClaw: an older one passes over them without a word, so going back has to bring the
# matching ones along.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $Name = 'plugins-fit'; $port = 18932; . "$PSScriptRoot\upgrade-setup.ps1"; $env:FAKE_PLUGINS = ''
    . ([scriptblock]::Create((Get-ScriptText 'pluginFitSrc')))
    $dir = "$oc\npm\projects"
    function New-Plugin([string]$Folder, [string]$Version, [string]$Needs, [datetime]$At = (Get-Date), [switch]$Replaced) {
        $m = "$dir\$Folder\node_modules\@openclaw\discord"; New-Item -ItemType Directory -Force $m | Out-Null
        Set-Content "$dir\$Folder\package.json" '{"dependencies":{"@openclaw/discord":"x","left-pad":"1.0.0"}}'; Set-Content "$dir\$Folder\package-lock.json" '{}'
        Save-Json @{ name = '@openclaw/discord'; version = $Version; openclaw = @{ compat = @{ pluginApi = $Needs }; install = @{ minHostVersion = '>=2026.5.26' } } } "$m\package.json"
        # The real file has a property without a name, which Windows PowerShell can't read.
        Set-Content "$m\openclaw.plugin.json" '{"id":"discord","name":"Discord","groups":{"":{"a":1}}}'
        if ($Replaced) { New-Item -ItemType Directory "$dir\$Folder\.openclaw-retained-npm-installs" | Out-Null }
        (Get-Item "$dir\$Folder\package-lock.json").LastWriteTime = $At
    }
    function Asked { @(Get-Content "$h\plugins-args.txt" -ErrorAction SilentlyContinue) }

    Check 'no plugins of its own: none' (@(Get-OwnPlugins).Count -eq 0)
    New-Plugin 'discord-1__g-a' '2026.12.18' '>=2026.12.18' (Get-Date) -Replaced; New-Plugin 'discord-1__g-b' '2026.12.15' '>=2026.12.15' (Get-Date).AddDays(-3); New-Plugin 'discord-1__g-c' '2026.12.16' '>=2026.12.16' (Get-Date).AddDays(-1)
    $p = @(Get-OwnPlugins); Check 'the copy in use: not a replaced one, and the newest of the others' ($p.Count -eq 1 -and $p[0].Version -eq '2026.12.16' -and $p[0].Id -eq 'discord' -and $p[0].Name -eq 'Discord') ($p | ConvertTo-Json -Compress)
    Check 'which versions it runs with' ((Get-Misfit $p[0] '2026.12.16') -eq '' -and (Get-Misfit $p[0] '2026.12.17-2') -eq '' -and (Get-Misfit $p[0] '2026.12.15') -eq 'needs OpenClaw 2026.12.16 or newer' -and (Get-Misfit $p[0] '') -eq '') (Get-Misfit $p[0] '2026.12.15')
    Check 'npm''s ranges' ((Test-VersionRange '^2026.12.0 || 2025.1.1' '2026.12.9') -and -not (Test-VersionRange '>=2026.12.0 <2026.12.5' '2026.12.5') -and (Test-VersionRange '*' '1.0.0') -and -not (Test-VersionRange '~2026.11.3' '2026.12.3'))

    $list = @{ plugins = @(@{ id = 'discord'; name = 'Discord'; status = 'loaded'; enabled = $true }, @{ id = 'slack'; name = 'Slack'; status = 'error'; enabled = $true; error = 'broken' }, @{ id = 'old'; name = 'Old'; status = 'error'; enabled = $false; error = 'x' })
               diagnostics = @(@{ level = 'warn'; pluginId = 'discord'; message = 'odd' }, @{ level = 'error'; pluginId = 'gone'; message = 'install incomplete' }) }
    $t = @(Get-PluginTrouble "a line before`n$(ConvertTo-Json $list -Depth 5)"); Check "what OpenClaw can't load, from its own list" ("$($t.Name)|$($t.Why)" -eq 'gone Slack|install incomplete broken' -and @(Get-PluginTrouble 'no json').Count -eq 0 -and @(Get-PluginTrouble '{"plugins":[],"diagnostics":[]}').Count -eq 0) ($t | ConvertTo-Json -Compress)

    Remove-Item $dir -Recurse -Force; New-Plugin 'discord-1__g-x' '2026.12.16' '>=2026.12.16'
    $o = Upgrade '2026.12.17'; Check 'an upgrade leaves a plugin alone that fits' ($o -match '__RESULT__:OK' -and @(Asked).Count -eq 0 -and $o -notmatch 'leave it out|matching plugins' -and $o -notmatch 'ERROR') $o
    Remove-Item $dir -Recurse -Force; New-Plugin 'discord-1__g-y' '2026.12.17' '>=2026.12.17'
    $o = Upgrade '2026.12.16'; $p = @(Get-OwnPlugins)
    Check 'going back gets the matching one' ($o -match '__RESULT__:OK' -and $o -match 'The Discord plugin \(2026\.12\.17\) needs OpenClaw 2026\.12\.17 or newer, so OpenClaw 2026\.12\.16 would leave it out' -and $o -match 'Discord 2026\.12\.16 is in place' -and $p[0].Version -eq '2026.12.16' -and $o -notmatch 'ERROR') $o
    Check 'just that one, while the gateway is off, and the gateway runs again' ((Asked) -join '|' -eq 'plugins update discord --accept-capabilities --acknowledge-install-policy-warning' -and $o -match '(?s)Doctor: nothing to do.*Updated discord.*Starting scheduled task' -and (Up)) ((Asked) -join '|')
    Check 'without the lines nobody can act on, and with its time' ($o -notmatch 'Plugin runtime compatibility' -and $o -match 'Where the time went') $o

    $o = Upgrade '2026.12.17'; Remove-Item $dir -Recurse -Force; New-Plugin 'discord-1__g-z' '2026.12.17' '>=2026.12.17'; Remove-Item "$h\plugins-args.txt"
    $env:FAKE_DOCTOR = 'starts'; $env:FAKE_PLUGINS = 'fail'; $o = Upgrade '2026.12.16'; $env:FAKE_DOCTOR = ''; $env:FAKE_PLUGINS = ''
    Check 'a gateway that doctor started is stopped for it' (@(Asked).Count -eq 1 -and $o -notmatch 'exclusive offline' -and $o -match 'E404') $o
    Check "it can't be had: said, and OpenClaw runs without it" ($o -match '__RESULT__:OK' -and $o -match "The Discord plugin still needs OpenClaw 2026\.12\.17 or newer\. It won't work until you upgrade OpenClaw again" -and (Version) -eq '2026.12.16' -and (Up)) $o
}
