# Parses every script, and every script kept as text inside one (background jobs are here-strings,
# so a normal syntax check sees only a string: v1.17.0's Backups window had a quoting error in one
# that nothing but running it would have found).
param([string]$Root = (Split-Path $PSScriptRoot -Parent))
$bad = 0; $inner = 0
$parse = {
    param([string]$Text, [string]$What)
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tok, [ref]$err)
    foreach ($e in @($err)) { $script:bad++; Write-Host "FAIL  ${What}, line $($e.Extent.StartLineNumber): $($e.Message)"; if ($env:GITHUB_ACTIONS) { Write-Host "::error::${What}: $($e.Message)" } }
    $ast
}
foreach ($f in @(Get-ChildItem -LiteralPath $Root -Filter *.ps1) + @(Get-ChildItem -LiteralPath (Join-Path $Root 'tests'), (Join-Path $Root 'launcher') -Filter *.ps1)) {
    $ast = & $parse ([IO.File]::ReadAllText($f.FullName)) $f.Name
    $here = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.StringConstantType -eq 'SingleQuotedHereString' }, $true)
    foreach ($h in $here) {
        # PowerShell only: not the JavaScript or C#, and not a piece that stops in the middle of a script.
        # JavaScript inside such a PowerShell script (a here-string in the here-string) doesn't count.
        if ($h.Value -match '^using System;' -or $h.Value -notmatch '(?m)^\s*(param\(|function |\$\w+ = |try \{)' -or ($h.Value -replace '(?s)@"\r?\n.*?\n"@', '') -match "require\('fs'\)") { continue }
        $inner++; [void](& $parse $h.Value "$($f.Name), text at line $($h.Extent.StartLineNumber)")
    }
}

# In PowerShell a function sees the variables of whoever called it. So when a window's function has a $timer of its own,
# everything started from that window gets this one instead of the main window's: up to v1.20.0 "Run doctor --fix"
# in Diagnose & Fix ran on that way without ever finishing. Such a name needs $script: where it's read, or another name.
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'upgrade-gui.ps1'), [ref]$null, [ref]$null)
$L = 'System.Management.Automation.Language'
$isVar = { param($n) $n -is ("$L.VariableExpressionAst" -as [type]) }; $isFn = { param($n) $n -is ("$L.FunctionDefinitionAst" -as [type]) }
$fnOf = { param($n) for ($p = $n.Parent; $p; $p = $p.Parent) { if (& $isFn $p) { return $p.Name } }; '' }
$inBlock = { param($n) for ($p = $n.Parent; $p; $p = $p.Parent) { if ($p -is ("$L.ScriptBlockExpressionAst" -as [type])) { return $true } }; $false }
$main = @{}; $own = @{}   # names set by the script itself; by each function
foreach ($s in $ast.FindAll({ param($n) $n -is ("$L.AssignmentStatementAst" -as [type]) -and (& $isVar $n.Left) }, $true)) {
    $v = $s.Left.VariablePath.UserPath.ToLower(); if ($v -match ':') { continue }; $f = & $fnOf $s
    if ($f) { $own["$f|$v"] = $s.Extent.StartLineNumber } elseif (-not (& $inBlock $s)) { $main[$v] = $s.Extent.StartLineNumber }
}
$defs = @($ast.FindAll($isFn, $true)); foreach ($f in $defs) { foreach ($p in @($f.Parameters) + @($f.Body.ParamBlock.Parameters)) { if ($p) { $own["$($f.Name)|$($p.Name.VariablePath.UserPath.ToLower())"] = 0 } } }
$readIn = @{}
foreach ($r in $ast.FindAll($isVar, $true)) { $v = $r.VariablePath.UserPath.ToLower(); if (-not $main.ContainsKey($v)) { continue }; $f = & $fnOf $r; if ($f -and -not $own.ContainsKey("$f|$v")) { $readIn[$v] = "$f, line $($r.Extent.StartLineNumber)" } }
foreach ($f in @($defs | Where-Object { $_.Body.Extent.Text -match '\.ShowDialog\(' })) {
    foreach ($k in @($own.Keys | Where-Object { $_ -like "$($f.Name)|*" })) { $v = $k.Split('|')[1]; if ($readIn[$v]) { $bad++; $m = "$($f.Name) has a `$$v of its own (line $($own[$k])), but $($readIn[$v]) wants the main window's"; Write-Host "FAIL  $m"; if ($env:GITHUB_ACTIONS) { Write-Host "::error::$m" } } }
}
Write-Host "$inner embedded scripts checked, $bad error(s)"
exit $(if ($bad) { 1 } else { 0 })
