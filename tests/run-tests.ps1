# Runs every *.test.ps1 in this folder under Windows PowerShell and, if it's there, PowerShell 7: the
# scripts have to work under both. Needs Node.js 22.5 or later. Doesn't touch the real OpenClaw.
#   powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1 [-Only backup]
param([string]$Only = '')
$hosts = @("$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe")
$p7 = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($p7) { $hosts += $p7.Source }
$bad = @(); $n = 0
foreach ($h in $hosts) {
    foreach ($t in Get-ChildItem -LiteralPath $PSScriptRoot -Filter "*$Only*.test.ps1") {
        Write-Host "$($t.BaseName -replace '\.test$', '')  ($([IO.Path]::GetFileNameWithoutExtension($h)))"
        # Windows PowerShell can't load its own modules with PowerShell 7's module path.
        $old = $env:PSModulePath
        if ($h -like '*\WindowsPowerShell\*') { $env:PSModulePath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules;$env:ProgramFiles\WindowsPowerShell\Modules" }
        try { & $h -NoProfile -ExecutionPolicy Bypass -File $t.FullName; $code = $LASTEXITCODE } finally { $env:PSModulePath = $old }
        $n++; if ($code) { $bad += "$($t.BaseName) under $([IO.Path]::GetFileNameWithoutExtension($h))" }
    }
}
Write-Host $(if ($bad.Count) { "FAILED: $($bad -join ', ')" } else { "All $n test runs passed" })
exit $(if ($bad.Count -or -not $n) { 1 } else { 0 })
