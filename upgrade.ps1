<#
.SYNOPSIS
  Safely upgrades the global OpenClaw npm install and restarts the Windows-scheduled gateway.

.WHY THIS EXISTS
  `openclaw update` / `openclaw update repair` get permanently stuck on this machine behind a
  "cancelled update custody" lease: the updater tries to verify a list of old process IDs are
  dead before releasing the lease, and Windows can't give it that info ("Exact process command
  census is unavailable on win32"), so the check never clears. See:
  https://github.com/openclaw/openclaw/issues/170956

  The reliable path is a plain `npm install -g` of the package, done in the right order:
    1. Stop the gateway first (it holds a lock on a native .node file; upgrading while it's
       running fails with EBUSY).
    2. Install with --allow-scripts=openclaw so the postinstall step that registers bundled
       plugins actually runs (skipping it leaves the plugin set stale even though the core
       binary updated).
    3. Restart the gateway and poll until it's actually listening -- cold starts on this
       machine can take several minutes (see sessions.projection slow-startup notes in
       project memory), so "the task started" != "the gateway is up".

.USAGE
  Run from an elevated PowerShell (Right-click -> Run as administrator):
    powershell -ExecutionPolicy Bypass -File C:\Users\cobra\.openclaw\scripts\upgrade.ps1
  Optional: -Version "2026.11.5" to pin a specific release instead of @latest.
#>

param(
    [string]$Version = "latest",
    [string]$TaskName = "OpenClaw Gateway",
    [int]$StartupTimeoutSeconds = 300
)

$ErrorActionPreference = "Stop"

function Write-Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "    $msg" -ForegroundColor Green }
function Write-Warn2($msg) { Write-Host "    $msg" -ForegroundColor Yellow }

# --- 0. Require elevation -----------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "This script needs to stop/start the '$TaskName' scheduled task, which Windows only allows from an elevated session." -ForegroundColor Red
    Write-Host "Re-run from PowerShell started as Administrator." -ForegroundColor Red
    exit 1
}

# --- 1. Snapshot current state --------------------------------------------------------------
Write-Step "Checking current version"
$before = (openclaw --version) 2>&1
Write-Ok "Currently: $before"

$configPath = "$env:USERPROFILE\.openclaw\openclaw.json"
if (Test-Path $configPath) {
    $backupPath = "$configPath.pre-upgrade-$(Get-Date -Format yyyy-MM-dd)"
    Copy-Item $configPath $backupPath -Force
    Write-Ok "Config backed up to $backupPath"
}

# --- 2. Stop the gateway and wait for the file lock to actually release --------------------
Write-Step "Stopping scheduled task '$TaskName'"
try {
    Stop-ScheduledTask -TaskName $TaskName
    Write-Ok "Stop requested"
} catch {
    Write-Warn2 "Stop-ScheduledTask reported: $($_.Exception.Message) (continuing -- it may already be stopped)"
}

Write-Step "Waiting for port 18789 to go quiet"
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    $conn = Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction SilentlyContinue
    if (-not $conn) { break }
    Start-Sleep -Seconds 2
}
# Extra margin: Stop-ScheduledTask returns before the process has necessarily released its
# file handles on the native addon, which is what caused the EBUSY failure last time.
Start-Sleep -Seconds 5
Write-Ok "Proceeding with install"

# --- 3. Install, with the postinstall script allowed so plugins actually register ----------
Write-Step "Installing openclaw@$Version (this can take a minute or two)"
npm install -g --allow-scripts=openclaw "openclaw@$Version"
if ($LASTEXITCODE -ne 0) {
    Write-Host "npm install failed (exit $LASTEXITCODE). Gateway was left stopped -- start it manually with:" -ForegroundColor Red
    Write-Host "  Start-ScheduledTask -TaskName `"$TaskName`"" -ForegroundColor Red
    exit 1
}

$after = (openclaw --version) 2>&1
Write-Ok "Now: $after"

# --- 4. Restart and poll for real readiness, not just "the task launched" ------------------
Write-Step "Starting scheduled task '$TaskName'"
Start-ScheduledTask -TaskName $TaskName
Write-Ok "Start requested -- polling port 18789 (timeout ${StartupTimeoutSeconds}s; cold starts on this machine have taken several minutes)"

$deadline = (Get-Date).AddSeconds($StartupTimeoutSeconds)
$up = $false
while ((Get-Date) -lt $deadline) {
    $conn = Get-NetTCPConnection -LocalPort 18789 -State Listen -ErrorAction SilentlyContinue
    if ($conn) { $up = $true; break }
    Start-Sleep -Seconds 5
}

if ($up) {
    Write-Ok "Gateway is listening on 18789"
    Write-Host "`nUpgrade complete: $before -> $after" -ForegroundColor Green
} else {
    Write-Warn2 "Gateway did not come up within ${StartupTimeoutSeconds}s."
    Write-Warn2 "Check: Get-Content `"$env:USERPROFILE\.openclaw\logs\watchdog-$(Get-Date -Format yyyy-MM).log`" -Tail 20"
    Write-Warn2 "   and: Get-ChildItem `"$env:USERPROFILE\.openclaw\logs\stability`" | Sort LastWriteTime -Descending | Select -First 1"
    Write-Host "`nUpgrade installed ($before -> $after) but gateway health is unconfirmed." -ForegroundColor Yellow
}
