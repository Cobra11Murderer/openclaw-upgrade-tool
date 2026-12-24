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
        if ($h.Value -match '^using System;' -or $h.Value -notmatch '(?m)^\s*(param\(|function |\$\w+ = |try \{)' -or $h.Value -match "require\('fs'\)") { continue }
        $inner++; [void](& $parse $h.Value "$($f.Name), text at line $($h.Extent.StartLineNumber)")
    }
}
Write-Host "$inner embedded scripts checked, $bad error(s)"
exit $(if ($bad) { 1 } else { 0 })
