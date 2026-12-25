# What a restore set aside comes back exactly as it was, or stays whole; and can be deleted.
. "$PSScriptRoot\lib.ps1"
Invoke-Tests {
    $Name = 'restore-back'; $port = 18948; . "$PSScriptRoot\restore-setup.ps1"
    $was = Tree $oc; $o = Restore (New-Backup '2026-01-01T04-00-00.000-06-00'); $left = @(Left); $old = if ($left.Count -eq 1) { Tree "$h\$($left[0])" } else { @{} }
    Check 'restored' ($o -match '__RESULT__:OK' -and $old.Count -gt 3) $o

    # First with a gateway that stays down, then for real.
    . ([scriptblock]::Create((Get-ScriptText 'upgradeHistorySrc'))); $a = @(Get-SetAside)[0]; $src = "$h\$($left[0])"; $new = Tree $oc
    Check 'listed, with what it is' (@(Get-SetAside).Count -eq 1 -and $a.Path -eq $src -and $a.Data -and $a.By -eq 'restore' -and $a.Bytes -gt 0 -and ((Get-Date) - $a.At).TotalMinutes -lt 10 -and $a.Workspace -contains 'workspace' -and $a.Added -contains 'credentials' -and $a.Added -notcontains 'state') ($a | ConvertTo-Json -Compress)
    Remove-Item "$h\gateway-works"; $o = Restore $src $true 4 8; Set-Content "$h\gateway-works" 1; $d1 = @(Changed $new (Tree $oc)); $d2 = @(Changed $old (Tree $src))
    Check 'the gateway stays down: today is back, and the folder is whole' ($o -match '__RESULT__:FAIL' -and $o -match 'Everything is as it was' -and $d1.Count -eq 0 -and $d2.Count -eq 0 -and @(Left).Count -eq 1) "$($d1 -join ', ') / $($d2 -join ', ') / $o"
    $o = Restore $src; $d1 = @(Changed $was (Tree $oc)); $l2 = @(Left); $d2 = if ($l2.Count -eq 1) { @(Changed $new (Tree "$h\$($l2[0])") | Where-Object { $_ -notmatch '^(_about\.json|gateway|scripts|openclaw-backup|onlyhere|watchdog)' }) } else { @('?') }
    Check "put back: exactly as before the restore (the watchdog came with the backup, and is this PC's own)" ($o -match '__RESULT__:OK' -and "$d1" -eq 'gateway-watchdog.ps1' -and (Wait-Up)) "$($d1 -join ', ') / $o"
    Check "and what it replaced is set aside in turn, the used folder gone" ($l2.Count -eq 1 -and $l2[0] -ne $left[0] -and $d2.Count -eq 0) "$($l2 -join ', ') / $($d2 -join ', ')"
    $rm = [scriptblock]::Create((Get-ScriptText 'removeAsideSrc')); New-Item -ItemType Directory -Force "$h\precious" | Out-Null; $o = & $rm @("$h\precious", $oc, "$h\$($l2[0])") 6>&1
    Check 'deleting: only such folders, and not what their links point to' ("$o" -match 'Deleted 1 of 3' -and (Test-Path "$h\precious") -and (Test-Path "$oc\openclaw.json") -and @(Left).Count -eq 0 -and (Test-Path "$h\.agents\skills\animate\SKILL.md")) "$o"
    $o = Restore "$h\precious"; Check 'any other folder: refused' ($o -match '__RESULT__:FAIL' -and $o -match "isn't a folder that this tool set aside" -and (Test-Path "$h\precious")) $o
}
