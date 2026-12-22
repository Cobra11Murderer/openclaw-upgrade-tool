# The health check after an upgrade: when it calls the gateway healthy, and when it offers a roll-back.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Function 'upgrade-gui.ps1' 'New-HealthState', 'Reset-HealthState', 'Step-HealthState', 'Get-StartLimitMin'
    $healthyAfterMin = 10; $healthFailDownMin = 6; $healthFailDownStartMin = 15; $healthGiveUpMin = 25
    $t0 = [datetime]'2026-01-01 08:00:00'
    # Plays a timeline at one probe every 20 s: $Seg = @(@(minutes, answers?, gateway start, phases?, ready?), ...)
    function Play($h, $Seg, [datetime]$At = $t0) {
        $now = $At
        foreach ($s in $Seg) { $end = $now.AddMinutes($s[0]); while ($now -lt $end) { $r = Step-HealthState $h ([pscustomobject]@{ Ok = $s[1]; GatewaySince = $s[2]; Phases = $s[3]; Ready = $s[4] }) $now; if ($r) { return "$r @$([math]::Round(($now - $At).TotalMinutes))" }; $now = $now.AddSeconds(20) } }
        '-'
    }
    $new = { param($limit = 26) New-HealthState 'upgrade' '1' '2' $false $t0 $limit }
    $g1 = $t0.AddMinutes(-9).ToString('s'); $g2 = $t0.AddMinutes(5).ToString('s'); $g3 = $t0.AddMinutes(9).ToString('s'); $g4 = $t0.AddMinutes(13).ToString('s')
    # The upgrade of 2026-12-22: listening, then silent for 5.6 minutes of a 17-minute start-up. Even 12 silent minutes are fine then.
    $r = Play (& $new) @(@(3, $true, $g1, $true, $false), @(5.6, $false, $g1, $true, $false), @(12, $true, $g1, $true, $true)); Check 'a slow start-up with a silent stretch is healthy' ($r -like 'healthy*') $r
    $r = Play (& $new) @(@(2, $true, $g1, $true, $false), @(12, $false, $g1, $true, $false), @(12, $true, $g1, $true, $true)); Check 'also with 12 silent minutes' ($r -like 'healthy*') $r
    $r = Play (& $new) @(@(3, $true, $g1, $true, $false), @(9, $true, $g1, $true, $false)); Check 'answering while still starting is not healthy yet' ($r -eq '-') $r
    $r = Play (& $new) @(, @(20, $false, $g1, $true, $false)); Check 'silent for 15 minutes while starting fails' ($r -like "didn't answer for 15 minutes*") $r
    $r = Play (& $new) @(, @(40, $true, $g1, $true, $false)); Check 'never finishing the start-up fails at the limit' ($r -like "still hadn't finished starting after 26 minutes @17") $r
    $r = Play (& $new 45) @(, @(33, $true, $g1, $true, $false)); Check 'a PC with slower start-ups gets longer' ($r -eq '-') $r
    $r = Play (& $new) @(@(4, $true, $g1, $true, $true), @(8, $false, $g1, $true, $true)); Check 'going silent once started fails after 6 minutes' ($r -like 'stopped answering for 6 minutes*') $r
    $r = Play (& $new) @(@(4, $true, $g1, $true, $true), @(8, $false, '', $true, $true)); Check 'so does a gateway that is gone' ($r -like 'stopped answering for 6 minutes*') $r
    $flap = @(); 1..6 | ForEach-Object { $flap += , @(4, $true, $g1, $true, $true); $flap += , @(1, $false, $g1, $true, $true) }
    $r = Play (& $new) $flap; Check 'never 10 good minutes in a row fails' ($r -like "didn't stay up*") $r
    $r = Play (& $new) @(@(5, $true, $g1, $true, $true), @(4, $true, $g2, $true, $false), @(4, $true, $g3, $true, $false), @(4, $true, $g4, $true, $false)); Check 'restarting over and over fails' ($r -like 'restarted 3 times*') $r
    # A log without start-up phases (another OpenClaw version): the rules from before.
    $r = Play (& $new) @(, @(12, $true, $g1, $false, $false)); Check 'without phases in the log: 10 good minutes are enough' ($r -like 'healthy*') $r
    $r = Play (& $new) @(@(2, $true, $g1, $false, $false), @(8, $false, $g1, $false, $false)); Check 'without phases in the log: 6 silent minutes fail' ($r -like 'stopped answering*') $r
    # Update Plugins in the middle of it.
    $h = & $new; [void](Play $h @(@(5, $true, $g1, $true, $true), @(4, $false, $g1, $true, $true))); $later = $t0.AddMinutes(12); Reset-HealthState $h $later
    $r = Play $h @(@(5, $false, $later.ToString('s'), $true, $false), @(11, $true, $later.ToString('s'), $true, $true)) $later; Check 'after another job it starts over' ($r -like 'healthy*') $r
    $f = "$Root\startup.csv"; Set-Content $f 'ready,seconds,slowestPlugins,slowestPluginSec', '2026-01-01T07:00:00,1021,a,761', '2026-01-02T07:00:00,442,a,318'
    Check 'the limit is half as long again as the slowest start' ((Get-StartLimitMin $f) -eq 26); Check 'and at least 25 minutes' ((Get-StartLimitMin "$Root\none.csv") -eq 25)
}
