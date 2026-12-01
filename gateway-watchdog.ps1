<#
OpenClaw gateway health watchdog.
Run on a recurring schedule (every 5 min) via the "OpenClaw Gateway Watchdog" Scheduled Task,
registered by this tool's installer (optional task) or by hand -- see README.

Behavior:
- Probes http://127.0.0.1:<Port>/ each run.
- On the first failure after being up, logs it but does not alert yet (avoids false positives
  from normal slow cold starts, which can take several minutes on a loaded machine).
- If still down after $alertAfterMin, sends a toast notification once per outage.
- If still down after $restartAfterMin, attempts an automatic restart by triggering the
  gateway's own Scheduled Task directly (non-blocking, since starts can take several
  minutes), at most once per $restartCooldownMin to avoid restart-storming a gateway that
  is itself just slow to come up.
- Sends a "back up" toast when it recovers from a down state.

Toast notifications use the BurntToast module if it's installed; if not, this just logs
instead -- BurntToast is optional, not required, so a fresh install still works without it.

State persisted in watchdog-state.json next to this script, so this stays correct across
separate task runs.
#>

param(
    [string]$GatewayTaskName = "OpenClaw Gateway",
    [int]$Port = 18789
)

$ErrorActionPreference = 'Stop'

# Prevent two watchdog runs (e.g. the 5-min repeater and a near-simultaneous manual/logon
# trigger) from racing on watchdog-state.json -- each run finishes in seconds, so
# MultipleInstances=IgnoreNew alone doesn't stop two non-overlapping-but-close runs from both
# reading stale state and both firing a restart. Confirmed live: multiple restart attempts
# within under two minutes despite the cooldown below, because two instances each read
# lastRestartAttempt as null before either had written it back.
$mutex = New-Object System.Threading.Mutex($false, 'Global\OpenClawGatewayWatchdog')
if (-not $mutex.WaitOne(0)) {
    exit 0
}
try {

$gatewayUrl   = "http://127.0.0.1:$Port/"
$stateFile    = "$PSScriptRoot\watchdog-state.json"
$logDir       = "$env:USERPROFILE\.openclaw\logs"
$logFile      = "$logDir\watchdog-$(Get-Date -Format 'yyyy-MM').log"
$alertAfterMin   = 5
$restartAfterMin = 8
$restartCooldownMin = 15

function Write-Log($msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $logFile -Value $line
}

function Send-Toast($title, $text) {
    try {
        if (Get-Module -ListAvailable -Name BurntToast) {
            Import-Module BurntToast -ErrorAction Stop
            New-BurntToastNotification -Text $title, $text
        } else {
            Write-Log "toast skipped (BurntToast not installed): $title - $text"
        }
    } catch {
        Write-Log "toast failed: $_"
    }
}

New-Item -ItemType Directory -Force -Path $logDir | Out-Null

$state = $null
if (Test-Path $stateFile) {
    try { $state = Get-Content $stateFile -Raw | ConvertFrom-Json } catch { $state = $null }
}
if (-not $state) {
    $state = [pscustomobject]@{
        lastKnownUp      = $true
        downSince        = $null
        lastRestartAttempt = $null
        lastAlertSent    = $null
    }
}

$up = $false
try {
    $r = Invoke-WebRequest -Uri $gatewayUrl -UseBasicParsing -TimeoutSec 10
    if ($r.StatusCode -eq 200) { $up = $true }
} catch {
    $up = $false
}

$now = Get-Date

if ($up) {
    if ($state.lastKnownUp -eq $false) {
        Write-Log "RECOVERED: gateway responding again (was down since $($state.downSince))."
        Send-Toast 'OpenClaw gateway' 'Back up and responding normally.'
    }
    $state.lastKnownUp = $true
    $state.downSince = $null
    $state.lastRestartAttempt = $null
    $state.lastAlertSent = $null
} else {
    if ($state.lastKnownUp -ne $false -or -not $state.downSince) {
        $state.downSince = $now.ToString('o')
    }
    $downSince = [datetime]$state.downSince
    $downMin = ($now - $downSince).TotalMinutes

    Write-Log ("DOWN: gateway unreachable at {0}, down for {1:N1} min." -f $gatewayUrl, $downMin)

    if ($downMin -ge $alertAfterMin -and -not $state.lastAlertSent) {
        Write-Log "Sending down-alert toast."
        Send-Toast 'OpenClaw gateway DOWN' ("Unreachable for {0:N0}+ min. Watchdog will attempt an automatic restart shortly." -f $downMin)
        $state.lastAlertSent = $now.ToString('o')
    }

    $canRestart = $true
    if ($state.lastRestartAttempt) {
        $sinceLastRestart = ($now - [datetime]$state.lastRestartAttempt).TotalMinutes
        if ($sinceLastRestart -lt $restartCooldownMin) { $canRestart = $false }
    }

    if ($downMin -ge $restartAfterMin -and $canRestart) {
        Write-Log "Attempting automatic restart via '$GatewayTaskName' scheduled task (non-blocking)."
        Send-Toast 'OpenClaw gateway' 'Attempting automatic restart...'
        try {
            Start-ScheduledTask -TaskName $GatewayTaskName
        } catch {
            Write-Log "restart invocation failed: $_"
        }
        $state.lastRestartAttempt = $now.ToString('o')
    }

    $state.lastKnownUp = $false
}

$state | ConvertTo-Json | Set-Content -Path $stateFile

} finally {
    $mutex.ReleaseMutex()
}
