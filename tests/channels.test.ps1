# Channels: what the gateway says about them, and the check after an upgrade that they came back.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $h = New-TestHome 'channels'; $port = 18938; $src = (Get-ScriptText 'channelSrc').Replace('[int]$Port = 18789', "[int]`$Port = $port"); . ([scriptblock]::Create($src))
    function Ask { Complete-ChannelStatus (Start-ChannelStatus) 60 }
    $env:FAKE_CHANNELS = 'discord=ok'; Check 'no gateway: not even asked' ($null -eq (Start-ChannelStatus) -and $null -eq (Ask))
    $gw = Start-Process $NodeExe -ArgumentList "`"$Fakes\server.js`"", $port, "`"$h\got.txt`"", 'plain', "`"$h\server.pid`"" -PassThru -WindowStyle Hidden
    try {
        for ($i = 0; $i -lt 100 -and -not (Test-Path "$h\server.pid"); $i++) { Start-Sleep -Milliseconds 100 }
        $env:FAKE_CHANNELS = 'discord=ok;telegram=busy;slack=The token was refused;irc=off'; $a = Ask
        Check 'connected, answering, refused; one that is switched off is left out' ($a.Accounts.Count -eq 3 -and ($a.Accounts.Name -join ',') -eq 'Discord,Telegram,Slack' -and ($a.Accounts.Ok -join ',') -eq 'True,True,False' -and $a.Accounts[1].Busy -and $a.Accounts[2].Why -eq 'The token was refused') ($a | ConvertTo-Json -Compress -Depth 4)
        $env:FAKE_CHANNELS = 'starting'; $s = Ask; $env:FAKE_CHANNELS = 'down'; $d = Ask; Check "starting, or no answer: it doesn't guess" ($null -eq $s -and $null -eq $d)
        $env:FAKE_CHANNELS = ''; $e = Ask; Check 'no channels at all is an answer too' ($e -and $e.Accounts.Count -eq 0)
        Check 'other text, or nothing' ($null -eq (ConvertFrom-ChannelStatus 'OpenClaw 1.2') -and $null -eq (ConvertFrom-ChannelStatus '') -and $null -eq (ConvertFrom-ChannelStatus '{ broken'))
        $two = ConvertFrom-ChannelStatus '{"channelLabels":{"discord":"Discord"},"channelAccounts":{"discord":[{"accountId":"home","enabled":true,"running":true},{"accountId":"work","enabled":true,"running":false,"lastError":null}]}}'
        Check 'two accounts of one service, and one without details' (($two.Accounts.Name -join ',') -eq 'Discord (home),Discord (work)' -and $two.Accounts[0].Ok -and $two.Accounts[1].Why -eq "it isn't running") ($two | ConvertTo-Json -Compress -Depth 4)
        $sec = ConvertFrom-ChannelStatus '{"channelAccounts":{"telegram":[{"accountId":"a","enabled":true,"running":true,"connected":false,"lastError":"Call to https://api.telegram.org/bot123456:AAFakeFakeFakeFakeFake/getMe failed: 401"},{"accountId":"b","enabled":true,"running":false,"lastError":"bad token MTIzNDU2Nzg5MDEyMzQ1Njc4.Gfake.fakefakefake"}]}}'
        Check 'an address or a token in the reason is not passed on' ($sec.Accounts[0].Why -eq 'Call to (address) failed: 401' -and $sec.Accounts[1].Why -eq 'bad token (...)' -and $sec.Accounts[0].Name -eq 'telegram (a)') (@($sec.Accounts.Why) -join ' / ')
        $tok = $null; $err = $null; $wd = [System.Management.Automation.Language.Parser]::ParseFile("$Repo\gateway-watchdog.ps1", [ref]$tok, [ref]$err); $ui = [System.Management.Automation.Language.Parser]::ParseInput((Get-ScriptText 'channelSrc'), [ref]$tok, [ref]$err)
        $text = { param($ast, $n) "$($ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true))" }
        Check 'the watchdog has the same functions' (-not @('Start-ChannelStatus', 'ConvertFrom-ChannelStatus', 'Read-StatusText', 'Complete-ChannelStatus', 'ConvertTo-ShortReason', 'ConvertFrom-JobList', 'Join-Names' | Where-Object { -not (& $text $ui $_) -or (& $text $ui $_) -ne (& $text $wd $_) }).Count)
        Check 'names in a sentence' ((Join-Names 'A') -eq 'A' -and (Join-Names 'A', 'B') -eq 'A and B' -and (Join-Names 'A', 'B', 'C') -eq 'A, B and C')
        $w = @(Write-ChannelsBefore $a); $json = "$($w[-1])".Substring(13)
        Check 'the job says it, and hands over what was connected' ($w[0] -match '^Connected now: Discord and Telegram\.' -and $w[1] -match '^Not connected, already before this run: Slack \(The token was refused\)' -and $w[2] -like '__CHANNELS__:*' -and $json -notmatch 'slack' -and @(Write-ChannelsBefore $null).Count -eq 0) ($w -join ' / ')

        # Scheduled jobs, asked for in the same way.
        function Jobs([string]$Jobs) { $env:FAKE_JOBS = $Jobs; ConvertFrom-JobList (Read-StatusText (Start-ChannelStatus -Ask 'cron list --all') 60) }
        $a = Jobs 'Morning brief=ok;Backup=fail 3 Call to https://x.example/bot123:AAFakeFake failed.;Once=fail 1 hiccup;Old=blocked;Clock=stopped;Paused=off;Long=running'
        Check 'jobs: which are in trouble, and why; one failure is none, one that is switched off is left out' (($a.Jobs.Name -join ',') -eq 'Morning brief,Backup,Once,Old,Clock,Long' -and (@($a.Jobs | Where-Object { $_.Trouble } | ForEach-Object { "$($_.Name) $($_.Trouble)" }) -join ' | ') -eq "Backup has failed 3 times in a row: Call to (address) failed | Old has to be allowed again before it can run | Clock was switched off by OpenClaw, because it can't work out when to run it" -and (@($a.Jobs | Where-Object { $_.Running }).Name -join ',') -eq 'Long') ($a.Jobs | ConvertTo-Json -Compress)
        $n = Jobs ''; $d = Jobs 'down'; Check 'no jobs is an answer, no gateway is not' ($n -and $n.Jobs.Count -eq 0 -and $null -eq $d -and $null -eq (ConvertFrom-JobList 'nonsense'))

        # The check afterwards, as the window runs it (with 1 second between tries).
        $text = "param(`$Before, `$GapSec)`r`n" + $src + ((Get-ScriptText 'channelCheckSrc') -replace '(?s)^.*?(?=\$list = )', ''); $after = [scriptblock]::Create($text)
        $env:FAKE_CHANNELS = 'discord=ok;telegram=ok'; $o = "$(& $after $json 1)"; Check 'all back' ($o -eq '[]') $o
        $env:FAKE_CHANNELS = 'discord=ok;telegram=blocked by the service'; $o = "$(& $after $json 1)"; $l = @($o | ConvertFrom-Json | ForEach-Object { $_ }); Check 'one is not: named, with the reason' ($l.Count -eq 1 -and $l[0].Name -eq 'Telegram' -and $l[0].Why -eq 'blocked by the service') $o
        $env:FAKE_CHANNELS = 'discord=ok'; $o = "$(& $after $json 1)"; Check 'one is gone from the list' ($o -match 'Telegram' -and $o -match "doesn't list it|doesn\\u0027t list it") $o
        $env:FAKE_CHANNELS = 'down'; $o = "$(& $after $json 1)"; Check "the gateway can't say: no verdict" ($o -eq '?') $o
    } finally { Stop-Process -Id $gw.Id -Force -ErrorAction SilentlyContinue }
}
