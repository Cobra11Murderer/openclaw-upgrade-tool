# Builds OpenClawUpgradeTool.exe into the repo root with the .NET Framework csc.exe that ships
# with Windows -- no SDK needed, here or on the CI runner.
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
& $csc /nologo /target:winexe /optimize+ /reference:System.Windows.Forms.dll `
    "/out:$root\OpenClawUpgradeTool.exe" "/win32icon:$root\app.ico" `
    "/win32manifest:$PSScriptRoot\Launcher.manifest" "$PSScriptRoot\Launcher.cs"
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }
Write-Host "Built $root\OpenClawUpgradeTool.exe"
