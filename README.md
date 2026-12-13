# OpenClaw Upgrade Tool

[![Latest release](https://img.shields.io/github/v/release/Cobra11Murderer/openclaw-upgrade-tool?label=release)](https://github.com/Cobra11Murderer/openclaw-upgrade-tool/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Cobra11Murderer/openclaw-upgrade-tool/total)](https://github.com/Cobra11Murderer/openclaw-upgrade-tool/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Build installer](https://github.com/Cobra11Murderer/openclaw-upgrade-tool/actions/workflows/build-installer.yml/badge.svg)](https://github.com/Cobra11Murderer/openclaw-upgrade-tool/actions/workflows/build-installer.yml)

A one-click upgrade tool for a local [OpenClaw](https://github.com/openclaw/openclaw) gateway install on Windows, built after `openclaw update` / `openclaw update repair` got permanently stuck behind a Windows-specific limitation in the updater's own stale-lease cleanup (it can't verify old process IDs are dead on Windows: `Exact process command census is unavailable on win32` — see [openclaw/openclaw#170956](https://github.com/openclaw/openclaw/issues/170956)).

**At a glance:**
- One window, one click, for the whole upgrade — no manual `npm install -g`, no remembering to stop/restart the gateway service, no guessing whether `doctor --fix` left the Scheduled Task disabled.
- Real backups before anything destructive happens, with one-click Rollback to any previous version if an upgrade goes wrong.
- A watchdog-aware design: every gateway-affecting action automatically pauses the external auto-restart watchdog first and resumes it afterward — including on failure — and the UI makes it impossible to forget the watchdog is off (orange warning + one-time popup).
- Every run is logged to disk (self-trimming), so a problem can be diagnosed after the window that showed it is long closed.
- Every fix in this tool was found and verified by reproducing the real bug on a real OpenClaw install, not guessed — see "Gotchas this tool works around" below for the full list, with root causes.

## Screenshots

![Main window — gateway status, watchdog toggle, and every action in one place](docs/screenshot-main.png)

The main window at a glance: live gateway status (up/down, port, last watchdog event) with a colored status dot, the current OpenClaw Gateway Watchdog state with a one-click toggle, current vs. latest-on-npm version, backup size, and every action (Upgrade Now, Update Plugins, Run Doctor, View Live Log, Recent Crashes, Restart Gateway, Rollback, Open Portal, Clear Cache) in one window. Every button has a tooltip explaining exactly what it does before you click it.

Instead of `openclaw update`, this does a plain `npm install -g` of the package, sequenced to avoid two real failures hit while building it:

1. **EBUSY/EPERM on a native `.node` file** if you upgrade while the gateway is still running (it holds a file lock). Fixed by stopping the gateway first and giving the file handle time to actually release.
2. **Skipped `postinstall-bundled-plugins.mjs`** if you don't pass `--allow-scripts=openclaw` to npm — leaves bundled plugins stale, and can leave agent-database schema migrations unapplied, which crashes the gateway on its next start with a schema-version mismatch.

## Files

| File | What it does |
|---|---|
| `upgrade.ps1` | Command-line upgrade: backs up config, stops the gateway, npm-installs the new version, restarts, polls port 18789 until it's actually listening. |
| `upgrade.cmd` | Double-click launcher for `upgrade.ps1` — self-elevates via UAC. |
| `upgrade-gui.ps1` | WinForms GUI version. Live gateway-status readout (port + last watchdog line, auto-refreshes); **Upgrade Now** (real `openclaw backup create --verify` to `%USERPROFILE%\OpenClawBackups`, plus a quick config-only copy, stop/npm-install/`doctor --fix`/restart, polling for real readiness); **Clear Backups**; **Update Plugins** (`openclaw plugins update --all`, stops/restarts the gateway around it since that command is offline-only); **Run Doctor** (`openclaw doctor --fix` on its own, with automatic recovery if it leaves the Scheduled Task disabled); **Restart Gateway** (a plain graceful restart, for when the process is alive but wedged — no backup/doctor/plugin side effects); **Rollback...** (prompts for a target version, e.g. a known-good previous release, then runs the exact same backup/stop/install/doctor-fix/restart sequence as Upgrade Now against that version instead of latest); **View Live Log** (tails this month's watchdog log in a separate window); **Recent Crashes** (browses `~\.openclaw\logs\stability\*.json` crash bundles, showing the error and slowest startup phases for whichever one you select); **Open Portal** (opens the gateway's Control UI in your browser with a short-lived auto-auth token, no manual login); **Clear Cache** (npm's own cache, plus known-safe OpenClaw leftover files — old `.bak`/migration-backup files, retained npm update-runtime and package-backup snapshot folders — never anything touching live config, sessions, or credentials); a **Watchdog: ON/OFF** toggle plus automatic pause/resume of the external "OpenClaw Gateway Watchdog" task around every gateway-affecting job, so it can't auto-restart the gateway mid-operation; an orange warning on the gateway-status line (plus a one-time popup on launch) whenever the watchdog is disabled, so it can't be silently forgotten. Every run's output is also persisted to `upgrade-gui-runs.log` next to the script (self-trims past 5MB), not just the on-screen log that vanishes when the window closes. |
| `upgrade-gui.vbs` | Hidden-console launcher for `upgrade-gui.ps1` — double-click this (or a shortcut to it) to open the GUI with no console window ever visible. |
| `app.ico` | The tool's icon — window, taskbar, and Start Menu/desktop shortcuts. |
| `elevate-hidden.vbs` | Used internally by `upgrade-gui.ps1` to request the UAC-elevated relaunch via `ShellExecute("runas", ...)` with a hidden window style, instead of a visible console that then hides itself — see the gotcha below. |
| `OpenClawUpgradeHelper.dll` | Precompiled helper (just the console-hide P/Invoke signatures) that `upgrade-gui.ps1` loads instead of compiling the same code inline on every launch — see the gotcha below. Rebuilt automatically if missing. |
| `installer.iss` | Inno Setup source for the installer. Build it yourself with `ISCC installer.iss` (produces `dist\OpenClawUpgradeTool-Setup-<version>.exe`), or just grab the prebuilt one from [Releases](https://github.com/Cobra11Murderer/openclaw-upgrade-tool/releases/latest) — a [GitHub Actions workflow](.github/workflows/build-installer.yml) builds it automatically and attaches it to the release whenever a `vX.Y.Z` tag is pushed. |
| `gateway-watchdog.ps1` / `gateway-watchdog.vbs` | The optional Gateway Watchdog itself — see below. Installed to `%USERPROFILE%\.openclaw` (not `{app}`), so it keeps running independently of this tool's own install/uninstall. |
| `install-watchdog-task.ps1` / `uninstall-watchdog-task.ps1` | Register/unregister the "OpenClaw Gateway Watchdog" Scheduled Task — run automatically by the installer/uninstaller, not meant to be run by hand. |

## Gateway Watchdog (optional)

The installer offers an "Install the OpenClaw Gateway Watchdog" checkbox (checked by default). If you take it, it registers a Scheduled Task that runs every 5 minutes (plus once at logon) and:

- Probes `http://127.0.0.1:18789/`.
- If it's still down after 5 minutes, sends a Windows notification (through [BurntToast](https://www.powershellgallery.com/packages/BurntToast) if it's installed, otherwise Windows' own notification API — nothing extra to install).
- If it's still down after 8 minutes, triggers the `OpenClaw Gateway` Scheduled Task directly to restart it — at most once per 15 minutes, so it doesn't restart-storm a gateway that's just slow to come up (cold starts have taken several minutes on a loaded machine).
- Sends a "back up" toast on recovery.
- On the first failed check of an outage, saves a **gateway-down snapshot** to `%USERPROFILE%\.openclaw\logs\gateway-down\<time>\`: the tail of OpenClaw's own log, who holds the gateway state lock, OpenClaw's processes, the gateway task's state, free memory, and recent Windows errors. The newest 30 are kept. Browse them in the GUI under **Recent Crashes**.
- Writes who holds the gateway state lock on every DOWN line. While the gateway is down, OpenClaw commands (`message send`, `dashboard`, `agent`…) run OpenClaw themselves and take that lock, and no gateway can start until they exit.
- Twice a day while the gateway is up, checks npm for a newer OpenClaw and notifies once per new version.

This is exactly the external watchdog the GUI's own **Watchdog: ON/OFF** toggle and the orange "WATCHDOG OFF" warning manage — the GUI assumes it already exists and lets you pause/resume or disable it; the installer is what actually creates it in the first place. Skip the checkbox (or uninstall later) and the GUI's watchdog controls simply have nothing to toggle.

Uninstalling the tool also removes the watchdog Scheduled Task, but leaves `gateway-watchdog.ps1`/`.vbs` and their log/state files in `%USERPROFILE%\.openclaw` alone (they're OpenClaw's own data directory, not this tool's).

## Usage

**Installer (recommended):** download `OpenClawUpgradeTool-Setup-<version>.exe` from the [latest release](https://github.com/Cobra11Murderer/openclaw-upgrade-tool/releases/latest) and run it. It installs per-user to `%LOCALAPPDATA%\OpenClawUpgradeTool` — no admin rights needed to install — and adds a Start Menu group (with an uninstaller) plus an optional desktop shortcut. The tool itself still self-elevates via UAC when you actually run an action, since stopping/starting the `OpenClaw Gateway` Scheduled Task requires admin rights.

**Manual (GUI):** double-click `upgrade-gui.vbs` (or a shortcut pointed at it) straight from a clone of this repo. Approve the one UAC prompt, then use the buttons.

**Command line:**
```powershell
powershell -ExecutionPolicy Bypass -File upgrade.ps1
# or pin a specific version:
powershell -ExecutionPolicy Bypass -File upgrade.ps1 -Version "2026.11.7"
```
Must be run elevated (or via `upgrade.cmd`, which elevates itself) — stopping/starting the `OpenClaw Gateway` Scheduled Task requires admin rights on this setup.

## Gotchas this tool works around (and why)

These were all found and fixed live while building this tool — recorded here since they'd otherwise bite again on any similar PowerShell-GUI-on-Windows project:

- **`Start-Process -WindowStyle Hidden -Verb RunAs` can suppress a WinForms window the elevated process goes on to create**, not just its console — not just a cosmetic issue, the window never rendered at all. The first fix (v1.0.0) let the elevated console start visible and self-hide via `GetConsoleWindow()`/`ShowWindow(hwnd, SW_HIDE)` once already running — safe, but visibly flashed a console window for the brief moment before the hide call ran. v1.0.1 replaced this: elevation now goes through `elevate-hidden.vbs`, which uses `Shell.Application.ShellExecute("powershell.exe", ..., "runas", 0)` instead of PowerShell's own `Start-Process -Verb RunAs`. That's a different code path, and — unlike `Start-Process -WindowStyle Hidden -Verb RunAs` — it hides the console at creation time without suppressing the WinForms window, confirmed by launching it live and checking. No more flash.
- **`npm`/`openclaw` can resolve to `.ps1` scripts, not `.cmd` shims**, depending on how Node was installed. `cmd.exe` can't execute `.ps1` at all and silently falls through to a different binary on PATH instead of failing loudly — route such calls through `powershell.exe -Command`, not `cmd.exe /c`.
- **`Start-Job`'s background process can hang the instant it spawns a child process** (reproduced reliably: even a harmless `--dry-run` call never returned). Background work here runs in an in-process runspace (`[powershell]::Create()` + `BeginInvoke` against a `PSDataCollection`, polled from a WinForms `Timer`) instead of `Start-Job`.
- The `openclaw` CLI prints its real output fine, then a node grandchild process keeps stdout open so the process never exits on its own — every subprocess call in this tool uses `CreateNoWindow` + a hard timeout + `taskkill /T /F` rather than a plain blocking call.
- **Building a background script's text as `(function-definition) + "param(...)..."` breaks `param()`.** PowerShell only treats `param(...)` as a script's parameter block when it's the literal first statement — put anything before it (even just a function definition meant to be a helper) and `param` gets parsed as a plain command instead, silently leaving every argument unbound. Always put `param(...)` first, then concatenate helper code after it.
- **A plain `{...}` scriptblock used as a WinForms event handler loses access to the local variables of the function that created it**, once that function has returned. Any handler (`Add_Shown`, `Add_Click`, a `Timer`'s `Add_Tick`, etc.) that needs to see locals from its enclosing function must be built with `.GetNewClosure()`.
- **`Stop-ScheduledTask` kills the gateway process but doesn't run OpenClaw's own graceful shutdown**, so its internal "state ownership" lease can stay marked held by the now-dead PID. `openclaw plugins update` (which is offline-only) then refuses with "requires exclusive offline state ownership" even though the task and port are both confirmed down. Use `openclaw gateway stop --force` instead wherever the next step needs the gateway's state fully released, not just its process gone.
- **`openclaw doctor --fix` disables the Gateway Scheduled Task to enter maintenance mode and can fail to re-enable it afterward** — a real, upstream-documented bug, made worse if anything (including this tool's own timeout) force-kills doctor mid-repair. Any caller of `doctor --fix` should check the task's state afterward and re-enable/restart it if needed, rather than trusting the handoff completed.
- **`openclaw backup create --output <dir>` refuses outright if `<dir>` is inside a path it's backing up** ("Backup output must not be written inside a source path"). `~\.openclaw\backups` seems like an obvious choice but is wrong — `~\.openclaw` is itself one of the things being backed up. Every backup silently failed (exit 1, zero files) until the destination moved to `%USERPROFILE%\OpenClawBackups`, outside the source tree entirely.
- **Compiling the console-hide P/Invoke signatures inline with `Add-Type -MemberDefinition` on every launch invokes `csc.exe`**, which is slow enough (several hundred ms) that the elevated console window was visibly flashing on screen the whole time, before the hide call could even run. Fixed by shipping a precompiled `OpenClawUpgradeHelper.dll` (built once via `Add-Type -OutputAssembly`) that loads in a few milliseconds via `Add-Type -Path` instead — falls back to compiling (and caching the result) if the DLL is ever missing, e.g. running straight from a source checkout.

## Changelog

- **v1.6.0** — **Shows what's keeping the gateway down.** While the gateway is down, a row under the watchdog line says what holds OpenClaw's gateway state lock (for example `openclaw message` started by a script) with a button to stop it and start the gateway. This was the cause of two outages that had to be tracked down by hand. **Gateway-down snapshots:** the watchdog (and the GUI, the moment it sees the gateway stop answering, or before it stops a lock holder) saves OpenClaw's log tail, the lock holder, processes, task state and recent Windows errors, so a gateway that dies on its own leaves evidence. They're listed in Recent Crashes and included in Export Diagnostics. **Pre-flight check:** Upgrade and Rollback first open a window listing every step the run will take, then check the target version on npm, whether each npm-installed plugin has a matching release, other OpenClaw programs, the gateway lock, disk space and the gateway task, and show the release notes. Nothing changes until you confirm, so it's also a dry run. "Latest" is resolved there and installed pinned, so you get the version you saw. **Self-update:** the tool checks its own GitHub releases at startup; "Update to vX" downloads the installer, verifies its SHA-256 against the one GitHub publishes, installs it silently and reopens the tool. **New-version notifications:** the watchdog notifies when a new OpenClaw is out. Fixed: the progress bar never moved during a job (WinForms visual styles were never enabled, and a marquee bar doesn't animate without them); the startup version check never cleaned up the processes it started (its helper functions were defined after it); Recent Crashes hid its Copy Details button and squeezed the details pane; the watchdog button's label was cut off.

- **v1.5.3** — Open Portal no longer runs when the gateway is down: it says so instead. With no gateway, `openclaw dashboard` runs OpenClaw locally and takes its database lock, which kept the gateway from restarting. Every OpenClaw command the tool runs (portal, version check, upgrade and doctor steps) now also stops any child processes it leaves behind when it finishes or times out. The gateway itself is never touched.
- **v1.5.2** — Upgrades no longer stall when other OpenClaw programs are running. Before Upgrade, Rollback or Run Doctor, the tool lists any other OpenClaw CLI/TUI processes (for example an agent seat's `openclaw tui`) and offers to close them, and keeps closing any that restart during the run. They hold OpenClaw's database with the old version, which stalled a real upgrade's migration for over an hour. `doctor --fix` is no longer killed at 20 minutes while it may be mid-migration: it keeps waiting, up to 60 minutes. The gateway wait keeps going while a gateway process is alive, up to 45 minutes, instead of reporting a failure after 5. Also: its own launcher exe, so UAC and the taskbar show the app's icon and name instead of PowerShell's. Version checks run in the background at startup, so the window no longer freezes. An update banner and "Upgrade to X" button appear when a newer OpenClaw is out, with a "What's new?" link to its release notes. Open Portal shows a progress bar and seconds counter. A Windows notification appears when a job finishes while the window isn't in front.
- **v1.5.1** — Fixed the guided tour ending after its first step: Next/Back were ignored and every step acted like "Skip tour". All 7 steps now work, including going back.
- **v1.5.0** — Visual refresh: flat buttons with hover states, a softer color palette, and an accent-colored Upgrade Now button. New optional guided tour ("Take a Tour" in the footer; runs once automatically on first launch) that highlights each main control and places its caption beside the window wherever there's the most room, across multiple monitors. Open Portal now runs in the background, so the window stays responsive while OpenClaw's `dashboard` command runs, which can take 20s+. Previously it froze the window, and its 15s timeout made it falsely report the gateway as down.
- **v1.4.0** — "Export Diagnostics..." button in the Recent Crashes viewer: bundles this month's watchdog log, this tool's own logs, and every crash bundle into a single timestamped zip on the Desktop, for sharing when asking for help. Read-only — nothing is moved or deleted, and it never touches `openclaw.json`, credentials, or sessions. (A "Clear All" button for crash bundles was built and then deliberately not shipped — unlike backups or cache, crash history has real ongoing diagnostic value and a one-click bulk-delete was the wrong default for this project.)
- **v1.3.1** — Rollback dialog's target field is now an editable dropdown pre-populated with the last 15 published versions (via `npm view openclaw versions --json`), instead of blank free-text entry. Also fixed a layout bug — found live while testing this release — where the dialog's warning text was clipped by too short a label.
- **v1.3.0** — Keyboard mnemonics on every button (Alt+key, e.g. Alt+U for Upgrade Now) for faster keyboard-only use; "Copy All" / "Copy Details" buttons in the Live Log and Recent Crashes viewers so you don't have to manually select scrolling text.
- **v1.2.0** — Visual and UX polish pass: a proper app icon (window, taskbar, Start Menu/desktop shortcuts), colored status dots for Gateway/Watchdog, tooltips on every button, a version/About footer with a one-click "Check for updates" link against GitHub releases, window position remembered between launches, and Escape/F5 keyboard shortcuts. Also fixed the Refresh button (and F5) doing nothing *visible* when status hadn't changed — found live while testing this release, now shows a "Refreshed at HH:MM:SS" confirmation.
- **v1.1.0** — Optional Gateway Watchdog install (installer checkbox, registers the real auto-restart Scheduled Task).
- **v1.0.1** — Eliminated the console flash on launch (precompiled helper DLL + `ShellExecute`-based elevation instead of `Start-Process -Verb RunAs`); removed a postinstall auto-launch step that could still fire under `/SILENT`.
- **v1.0.0** — First tagged release.

## Support

If this saved you some time, you can [buy me a coffee via PayPal](https://www.paypal.com/donate/?business=XVM2FPJGKNFW6&no_recurring=0&item_name=Thank+you+for+your+support.+This+will+inspire+me+to+continue+working+to+add+more+programs+and+features&currency_code=USD).

## Requirements

- Windows, PowerShell 5.1+
- Node/npm and `openclaw` on PATH
- The gateway running as a Windows Scheduled Task (default: `OpenClaw Gateway`)
