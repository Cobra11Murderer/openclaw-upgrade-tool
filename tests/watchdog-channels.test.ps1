# The watchdog tells when a channel that was connected is gone while the gateway still answers.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'watchdog-channels'; Initialize-Watchdog; $port = 18936; [void](Start-Server $port "$h\gateway.txt"); [void](Start-Server 18937 $script:posts); Set-Webhook 18937; Set-WatchdogState
    function Ask([string]$Channels, [string]$More = '-ChannelEveryMin 30') { $env:FAKE_CHANNELS = $Channels; Invoke-Watchdog $port 'OCUT no such task' "$More -SlowProbeSec 40" }   # it always answers, on a jammed PC just later
    # As if the last question had been this many minutes ago.
    function Set-Earlier([int]$Min) { $s = Read-Json $script:wdState; $s.channels.at = ([datetime]$s.channels.at).AddMinutes(-$Min).ToString('s'); foreach ($c in $s.channels.list) { if ($c.since) { $c.since = ([datetime]$c.since).AddMinutes(-$Min).ToString('s') } }; Save-Json $s $script:wdState }
    function Known { @((Read-Json $script:wdState).channels.list | ForEach-Object { "$($_.id)$(if ($_.since) { ' gone' })$(if ($_.told) { ' told' })" }) -join ',' }

    $r = Ask 'discord=ok;telegram=ok;slack=never worked'; Check 'connected ones are remembered, one that never was is no news' ((Known) -eq 'discord/default,telegram/default' -and $r.Log -notmatch 'CHANNEL' -and -not $r.Posts) "$(Known) / $($r.Log)"
    $r = Ask 'discord=The token was refused;telegram=ok'; Check 'not asked again within half an hour' ((Known) -eq 'discord/default,telegram/default' -and $r.Log -notmatch 'CHANNEL') "$($r.Log)"
    Set-Earlier 30; $r = Ask 'discord=The token was refused;telegram=ok'; Check 'gone: logged, no alarm yet' ((Known) -eq 'discord/default gone,telegram/default' -and $r.Log -match "CHANNEL: Discord isn't connected: The token was refused\." -and -not $r.Posts) "$(Known) / $($r.Log)"
    Set-Earlier 10; $r = Ask 'discord=The token was refused;telegram=ok'; Check 'still gone 10 minutes later: tells' ($r.Posts -match "Discord isn't connected|Discord isn\\u0027t connected" -and $r.Posts -match 'The token was refused' -and (Known) -like 'discord/default gone told,*') "$(Known) / $($r.Posts)"
    Set-Earlier 10; $r = Ask 'discord=The token was refused;telegram=ok'; Check 'once' (-not $r.Posts -and $r.Log -notmatch 'CHANNEL') "$($r.Log)"
    Set-Earlier 10; $r = Ask 'down'; Check "the gateway can't say: nothing changes" (-not $r.Posts -and (Known) -like 'discord/default gone told,*') "$(Known)"
    Set-Earlier 10; $r = Ask 'discord=ok;telegram=ok'; Check 'back: tells, with how long' ($r.Posts -match 'Discord is connected again' -and $r.Posts -match 'about 40 minutes' -and (Known) -eq 'discord/default,telegram/default') "$(Known) / $($r.Posts)"
    Set-Earlier 30; $r = Ask 'telegram=short'; Set-Earlier 10; $r2 = Ask 'telegram=ok'; Check 'removed by the user, or only briefly gone: no alarm' (-not $r.Posts -and -not $r2.Posts -and (Known) -eq 'telegram/default' -and $r2.Log -match 'Telegram is connected again') "$(Known) / $($r.Log) / $($r2.Log)"
    Save-Json @{ checkChannels = $false; fullSpeed = $false } "$h\.openclaw\upgrade-tool-watchdog.json"; Set-Earlier 60; $r = Ask 'telegram=gone' '-ChannelEveryMin -1'; $k = Known
    Remove-Item "$h\.openclaw\upgrade-tool-watchdog.json"; $r2 = Ask 'telegram=gone' '-ChannelEveryMin -1'; Check 'Settings turn it off, and it is on without them' ($k -eq 'telegram/default' -and $r.Log -notmatch 'CHANNEL' -and (Known) -eq 'telegram/default gone' -and $r2.Log -match 'CHANNEL') "$k / $(Known)"
}
