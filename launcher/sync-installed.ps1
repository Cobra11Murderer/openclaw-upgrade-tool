# Copies the current build into the installed copy (outside the Claude app's sandbox)
# and points the "OpenClaw Upgrade" shortcuts at the launcher exe.
param([string]$dst = (Join-Path $env:LOCALAPPDATA 'OpenClawUpgradeTool'))
$src = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path $dst)) { "Install folder not found: $dst"; return }
foreach ($f in 'upgrade-gui.ps1','OpenClawUpgradeTool.exe','OpenClawUpgradeHelper.dll','app.ico') {
    try { Copy-Item (Join-Path $src $f) (Join-Path $dst $f) -Force -ErrorAction Stop; "$f copied" }
    catch { "$f FAILED: $($_.Exception.Message)" }
    $same = (Get-FileHash (Join-Path $src $f)).Hash -eq (Get-FileHash (Join-Path $dst $f)).Hash
    "  $f matches build: $same"
}
$ws = New-Object -ComObject WScript.Shell
$lnks = @("$env:USERPROFILE\OneDrive\Desktop\Unofficial Upgrade Tool for OpenClaw.lnk", "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Unofficial Upgrade Tool for OpenClaw\Unofficial Upgrade Tool for OpenClaw.lnk", "$env:USERPROFILE\OneDrive\Desktop\OpenClaw Upgrade.lnk", "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\OpenClaw Upgrade Tool\OpenClaw Upgrade.lnk") | Where-Object { Test-Path $_ } | ForEach-Object { Get-Item $_ }
foreach ($l in $lnks) {
    $s = $ws.CreateShortcut($l.FullName)
    "$($l.FullName)`n  was: $($s.TargetPath)"
    $s.TargetPath = Join-Path $dst 'OpenClawUpgradeTool.exe'
    $s.Arguments = ''
    $s.WorkingDirectory = $dst
    $s.IconLocation = (Join-Path $dst 'OpenClawUpgradeTool.exe') + ',0'
    $s.Save()
    "  now: $($s.TargetPath)"
}
$v = (Select-String -Path (Join-Path $dst 'upgrade-gui.ps1') -Pattern '^\$toolVersion = ').Line
"Installed copy version line: $v"
