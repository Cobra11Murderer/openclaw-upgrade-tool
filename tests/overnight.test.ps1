# When an overnight upgrade goes ahead, waits or stays away, and when a PC counts as overloaded.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Function 'upgrade-gui.ps1' 'Read-PreflightRun'
    $base = '__TARGET__:2026.12.21|2026.12.20', '__PUBLISHED__:2026-12-24T08:00:00', '  ok  enough disk space', '__WARN__:0'
    $r = Read-PreflightRun $base; Check 'nothing found: goes ahead' ($r.Resolved -eq '2026.12.21' -and $r.Installed -eq '2026.12.20' -and $r.Warn -eq 0 -and $r.Published -and -not $r.WarnLines -and -not $r.Wait)
    $r = Read-PreflightRun ($base + '__STRAYS__:2', '  ! 2 other OpenClaw programs are open'); Check 'other programs are counted, and are no reason to stay away' ($r.Strays -eq 2 -and -not $r.WarnLines -and -not $r.Wait)
    $r = Read-PreflightRun ($base + '  ! only 1 GB free', ''); Check 'a real problem is' (($r.WarnLines -join '|') -eq 'only 1 GB free' -and -not $r.Wait) ($r.WarnLines -join '|')
    $r = Read-PreflightRun ($base + '  ! an agent is answering in Discord right now -- this run can cut it off', '__BUSY__:an agent is answering in Discord', "  ! scheduled job running right now: 'News' -- this run can cut it off", "__BUSY__:scheduled job running right now: 'News'", '__JAM__:1')
    Check 'OpenClaw at work: waits, and says for what' (-not $r.WarnLines -and $r.Wait -eq "OpenClaw is at work (an agent is answering in Discord; scheduled job running right now: 'News')") $r.Wait
    $r = Read-PreflightRun ($base + '  ! this PC is overloaded right now: 140 threads are waiting for a processor (busiest: rustc) -- everything takes longer', '__JAM__:1'); Check 'an overloaded PC: waits' (-not $r.WarnLines -and $r.Wait -like 'this PC is overloaded*') $r.Wait
    $r = Read-PreflightRun @('__TARGET__:|2026.12.20'); Check 'a check that broke off is seen as one' ($r.Warn -eq -1 -and -not $r.Resolved)

    # The texts the pre-flight check really writes must be the ones that are left out above.
    $t = [IO.File]::ReadAllText("$Repo\upgrade-gui.ps1"); foreach ($x in 'Warn "an agent is answering in ', '"scheduled job$(if ($busy.Count -gt 1) { ''s'' }) running right now: ', 'Warn "this PC is overloaded right now: ') { Check "the pre-flight check says: $x" $t.Contains($x) }

    . ([scriptblock]::Create((Get-ScriptText 'openClawProcSrc'))); $cores = [Environment]::ProcessorCount; $script:q = @()
    function global:Get-CimInstance { $v = $script:q[0]; $script:q = @($script:q | Select-Object -Skip 1); if ($null -eq $v) { throw 'no such class' }; [pscustomobject]@{ ProcessorQueueLength = $v } }
    try {
        $script:q = (5 * $cores), 3, (5 * $cores); Check 'a short burst is no overload' ($null -eq (Get-PcJam))
        $script:q = (5 * $cores), (4 * $cores), (3 * $cores); $j = Get-PcJam; Check 'a queue that stays is' ($j.Waiting -eq 3 * $cores -and @($j.Top).Count -le 3) "$($j | ConvertTo-Json -Compress)"
        $script:q = @(); Check "a PC that can't tell: no answer, no error" ($null -eq (Get-PcJam))
        Import-Function 'gateway-watchdog.ps1' 'Get-JamText'
        $script:q = , (3 * $cores); $a = Get-JamText; $script:q = , 1; $b = Get-JamText; $script:q = @(); $c = Get-JamText; Check 'the watchdog names it as a cause, or says nothing' ($a -eq " This PC is overloaded: $(3 * $cores) threads are waiting for a processor." -and $b -eq '' -and $c -eq '') "$a / $b / $c"
    } finally { Remove-Item function:global:Get-CimInstance }
}
