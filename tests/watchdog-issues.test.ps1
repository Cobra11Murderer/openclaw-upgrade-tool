# Watched issues, from open to fixed in a release. GitHub's answers here are made up.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    Import-Function 'gateway-watchdog.ps1' 'Find-IssueRef'
    $notes = "## Fixes`n- Shorter example. (#2011)`n- Longer example, see [#201](https://github.com/openclaw/openclaw/pull/201). (#201)`n- By commit abc1234."
    $f = Find-IssueRef $notes @('#201'); Check 'finds the number, not one that starts with it' ($f.Quote -eq 'Longer example, see') $f.Quote
    Check 'finds a commit' ((Find-IssueRef $notes @('abc1234')).Ref -eq 'abc1234'); Check 'finds nothing that is not there' ($null -eq (Find-IssueRef $notes @('#20', '#11')))

    $h = New-TestHome 'issues' '1.2.0'; $gh = "$h\github"; New-Item -ItemType Directory $gh | Out-Null
    Initialize-Watchdog @{ "Invoke-RestMethod -Uri `$url -Headers @{ 'User-Agent' = 'OpenClawUpgradeTool'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 15" = "Get-Content -LiteralPath (`"$gh\`" + ((`$url -replace '^.*/openclaw/openclaw/' -replace '\?.*$') -replace '/', '-') + '.json') -Raw -ErrorAction Stop | ConvertFrom-Json" }
    Save-Json @{ issues = @(@{ number = 101; note = 'example' }, @{ number = 102; note = 'example' }, @{ number = 103; note = 'example' }) } "$h\.openclaw\upgrade-tool-issues.json"
    function Issue($n, $state = 'open', $reason = $null, $closed = $null) { Save-Json @{ number = $n; title = "Example issue $n"; html_url = "https://github.com/openclaw/openclaw/issues/$n"; state = $state; state_reason = $reason; comments = 1; created_at = '2026-01-01T00:00:00Z'; updated_at = '2026-01-02T00:00:00Z'; closed_at = $closed } "$gh\issues-$n.json" }
    function Pull($n, $title, $merged) { @{ event = 'cross-referenced'; source = @{ issue = @{ number = $n; title = $title; repository = @{ full_name = 'openclaw/openclaw' }; pull_request = @{ merged_at = $merged } } } } }
    $rels = New-Object System.Collections.ArrayList
    function Release($v, $at, $body, $beta = $false) { [void]$rels.Insert(0, @{ tag_name = "v$v"; published_at = $at; body = $body; draft = $false; prerelease = $beta }); Save-Json @($rels) "$gh\releases.json" }
    function Look { $r = "$(& $ThisHost -NoProfile -ExecutionPolicy Bypass -File $script:wd -IssuesOnly)" | ConvertFrom-Json; if (-not $r.ok) { throw 'the check failed' }; @($r.events | Where-Object { $_ }) }
    function Saved($n) { @((Read-Json "$h\.openclaw\upgrade-tool-issues.json").issues | Where-Object { $_.number -eq $n })[0] }

    Issue 101; Issue 102; $tl = @((Pull 201 'fix: first half of the example' '2026-01-10T10:00:00Z'), (Pull 209 'docs: about the example' '2026-01-10T11:00:00Z')); Save-Json $tl "$gh\issues-101-timeline.json"; Save-Json @() "$gh\issues-102-timeline.json"
    Release '1.1.0' '2026-01-05T00:00:00Z' '- Something else. (#150)'; $e = @(Look)
    Check 'first look: remembers where it stands, says nothing' ($e.Count -eq 0 -and (Saved 101).state -eq 'open' -and @((Saved 101).related).Count -eq 1)
    Check 'one that GitHub does not give: noted, the rest goes on' ((Saved 103).error -and -not (Saved 103).checked)
    Release '1.2.0' '2026-01-12T00:00:00Z' '- The first half of the example works. (#201)'; $e = @(Look)
    Check 'a partial fix is released' ($e.Count -eq 1 -and $e[0].Text -match 'A related fix \(#201\) is in OpenClaw 1\.2\.0 \("The first half of the example works\."\)\. You have it \(1\.2\.0\)\. The issue itself is still open') $e.Text
    Issue 101 'closed' 'completed' '2026-01-15T12:00:30Z'; $tl += Pull 202 'fix: second half of the example' '2026-01-15T12:00:00Z'; Save-Json $tl "$gh\issues-101-timeline.json"; Issue 102 'closed' 'not_planned' '2026-01-15T00:00:00Z'; $e = @(Look)
    Check 'closed as fixed, but not released' ($e[0].Text -match "closed as fixed\. It isn't in a release yet") $e[0].Text; Check 'closed as not planned' ($e.Count -eq 2 -and $e[1].Text -match 'closed as not planned') "$($e.Count)"
    Check 'the pull request that closed it counts, not the earlier one' ("$((Saved 101).fixRefs)" -eq '#202') "$((Saved 101).fixRefs)"
    Release '1.3.0-beta.1' '2026-01-16T00:00:00Z' '- The rest of the example works. (#202)' $true; $e = @(Look); Check 'in a beta' ($e.Count -eq 1 -and $e[0].Text -match 'in the beta 1\.3\.0-beta\.1, not in a stable release') $e.Text
    Release '1.3.0' '2026-01-20T00:00:00Z' '- The rest of the example works. (#202)'; $e = @(Look); Check 'in a release' ($e.Count -eq 1 -and $e[0].Text -match 'The fix is in OpenClaw 1\.3\.0.*You have 1\.2\.0, so upgrade to get it') $e.Text
    $e = @(Look); Check 'each only once' ($e.Count -eq 0)
    Issue 101; $e = @(Look); Check 'reopened' ($e.Count -eq 1 -and $e[0].Text -match 'It was reopened' -and -not (Saved 101).fixedIn) $e.Text
}
