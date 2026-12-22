<#
Writes the winget package files for a published release, from the release itself:

    pwsh packaging\winget.ps1 -Version 1.17.0

The installer's address and SHA-256 come from GitHub (the hash GitHub publishes for the file, checked
against a download with -Verify). The files go to dist\winget\<version>\, laid out as winget-pkgs wants
them. Check them with `winget validate <folder>`. Submitting is a pull request to microsoft/winget-pkgs;
this script never sends anything.
#>
param(
    [Parameter(Mandatory)] [string]$Version,
    [string]$OutDir = '',
    [switch]$Verify
)
$ErrorActionPreference = 'Stop'
# Not as the parameter's default: Windows PowerShell has no $PSScriptRoot there with a mandatory parameter.
if (-not $OutDir) { $OutDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'dist\winget' }
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$repo = 'Cobra11Murderer/unofficial-upgrade-tool-for-openclaw'; $id = 'Cobra11Murderer.UnofficialUpgradeToolForOpenClaw'; $schema = '1.28.0'
$hdr = @{ 'User-Agent' = 'OpenClawUpgradeTool' }
$rel = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/tags/v$Version" -Headers $hdr
$asset = @($rel.assets | Where-Object { $_.name -eq "OpenClawUpgradeTool-Setup-$Version.exe" })[0]
if (-not $asset) { throw "v$Version has no installer attached" }
if ("$($asset.digest)" -notmatch '^sha256:([0-9a-f]{64})$') { throw "GitHub doesn't give a SHA-256 for $($asset.name)" }
$sha = $Matches[1].ToUpper()
if ($Verify) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) $asset.name
    try { Invoke-WebRequest $asset.browser_download_url -OutFile $tmp -UseBasicParsing -Headers $hdr; if ((Get-FileHash $tmp -Algorithm SHA256).Hash -ne $sha) { throw 'the download does not match the published SHA-256' } }
    finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}
$date = ([datetime]$rel.published_at).ToUniversalTime().ToString('yyyy-MM-dd')
$dir = Join-Path $OutDir "manifests\c\Cobra11Murderer\UnofficialUpgradeToolForOpenClaw\$Version"
New-Item -ItemType Directory -Force $dir | Out-Null
function Save([string]$Name, [string]$Kind, [string]$Body) {
    $t = "# yaml-language-server: `$schema=https://aka.ms/winget-manifest.$Kind.$schema.schema.json`n`nPackageIdentifier: $id`nPackageVersion: $Version`n$($Body.Trim() -replace "`r", '')`nManifestType: $Kind`nManifestVersion: $schema`n"
    [IO.File]::WriteAllText((Join-Path $dir $Name), $t, (New-Object Text.UTF8Encoding $false))
}
Save "$id.yaml" 'version' 'DefaultLocale: en-US'
Save "$id.installer.yaml" 'installer' @"
InstallerType: inno
Scope: user
InstallModes:
- interactive
- silent
- silentWithProgress
UpgradeBehavior: install
ProductCode: '{B4F3C6B0-6E8E-4C8C-9B6B-3B2D2E0B6B8A}_is1'
ReleaseDate: $date
Installers:
- Architecture: x64
  InstallerUrl: $($asset.browser_download_url)
  InstallerSha256: $sha
"@
Save "$id.locale.en-US.yaml" 'defaultLocale' @"
PackageLocale: en-US
Publisher: Cobra11Murderer
PublisherUrl: https://github.com/Cobra11Murderer
PublisherSupportUrl: https://github.com/$repo/issues
PackageName: Unofficial Upgrade Tool for OpenClaw
PackageUrl: https://github.com/$repo
License: MIT
LicenseUrl: https://github.com/$repo/blob/master/LICENSE
ShortDescription: One-click upgrades, backups and a watchdog for a local OpenClaw gateway on Windows.
Description: |-
  Keeps a local OpenClaw gateway on Windows running and up to date. An independent project, not made, endorsed or supported by the OpenClaw Foundation.
  Upgrades OpenClaw in one click, with a pre-flight check, a backup first, and a roll-back if the gateway isn't healthy afterwards. A watchdog task (installed by default) checks the gateway every 5 minutes, restarts it when it's down and says why. Also backs OpenClaw up on a schedule with a restore test, updates Node.js, finds known Windows problems and offers fixes, and shows uptime, start-up times and freezes.
  Needs OpenClaw installed through npm. The tool asks for administrator rights when it starts, because it stops and starts the gateway's scheduled task.
Moniker: unofficial-upgrade-tool-for-openclaw
Tags:
- backup
- gateway
- openclaw
- updater
- watchdog
ReleaseNotesUrl: $($rel.html_url)
InstallationNotes: |-
  Needs OpenClaw installed through npm.
  This adds a scheduled task, "OpenClaw Gateway Watchdog", that runs every 5 minutes under your account and restarts the OpenClaw gateway when it's down. You can turn it off in the tool; uninstalling removes it.
"@
Write-Output $dir
