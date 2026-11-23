# OpenClaw Upgrade Tool

A one-click upgrade tool for a local [OpenClaw](https://github.com/openclaw/openclaw) gateway install on Windows, built after `openclaw update` / `openclaw update repair` got permanently stuck behind a Windows-specific limitation in the updater's own stale-lease cleanup (it can't verify old process IDs are dead on Windows: `Exact process command census is unavailable on win32` — see [openclaw/openclaw#170956](https://github.com/openclaw/openclaw/issues/170956)).

Instead of `openclaw update`, this does a plain `npm install -g` of the package, sequenced to avoid two real failures hit while building it:

1. **EBUSY/EPERM on a native `.node` file** if you upgrade while the gateway is still running (it holds a file lock). Fixed by stopping the gateway first and giving the file handle time to actually release.
2. **Skipped `postinstall-bundled-plugins.mjs`** if you don't pass `--allow-scripts=openclaw` to npm — leaves bundled plugins stale, and can leave agent-database schema migrations unapplied, which crashes the gateway on its next start with a schema-version mismatch.

## Files

| File | What it does |
|---|---|
| `upgrade.ps1` | Command-line upgrade: backs up config, stops the gateway, npm-installs the new version, restarts, polls port 18789 until it's actually listening. |
| `upgrade.cmd` | Double-click launcher for `upgrade.ps1` — self-elevates via UAC. |
| `upgrade-gui.ps1` | WinForms GUI version. Live gateway-status readout, a real `openclaw backup create --verify` before every upgrade (plus a quick config-only backup), a Clear Backups button, an independent Update Plugins button (`openclaw plugins update --all`), and an automatic `openclaw doctor --fix` after every install to catch schema/plugin-migration mismatches before they can crash the gateway. |
| `upgrade-gui.vbs` | Hidden-console launcher for `upgrade-gui.ps1` — double-click this (or a shortcut to it) to open the GUI with no console window ever visible. |

## Usage

**GUI (recommended):** double-click `upgrade-gui.vbs` (or a shortcut pointed at it). Approve the one UAC prompt, then use the buttons.

**Command line:**
```powershell
powershell -ExecutionPolicy Bypass -File upgrade.ps1
# or pin a specific version:
powershell -ExecutionPolicy Bypass -File upgrade.ps1 -Version "2026.11.7"
```
Must be run elevated (or via `upgrade.cmd`, which elevates itself) — stopping/starting the `OpenClaw Gateway` Scheduled Task requires admin rights on this setup.

## Gotchas this tool works around (and why)

These were all found and fixed live while building this tool — recorded here since they'd otherwise bite again on any similar PowerShell-GUI-on-Windows project:

- **`Start-Process -WindowStyle Hidden -Verb RunAs` can suppress a WinForms window the elevated process goes on to create**, not just its console — not just a cosmetic issue, the window never rendered at all. Fix: let the elevated console start visible, then self-hide it from inside the script via `GetConsoleWindow()`/`ShowWindow(hwnd, SW_HIDE)` once it's already running. Hiding an *already-running* window is safe; hiding at *process-creation* time broke WinForms rendering on this machine.
- **`npm`/`openclaw` can resolve to `.ps1` scripts, not `.cmd` shims**, depending on how Node was installed. `cmd.exe` can't execute `.ps1` at all and silently falls through to a different binary on PATH instead of failing loudly — route such calls through `powershell.exe -Command`, not `cmd.exe /c`.
- **`Start-Job`'s background process can hang the instant it spawns a child process** (reproduced reliably: even a harmless `--dry-run` call never returned). Background work here runs in an in-process runspace (`[powershell]::Create()` + `BeginInvoke` against a `PSDataCollection`, polled from a WinForms `Timer`) instead of `Start-Job`.
- The `openclaw` CLI prints its real output fine, then a node grandchild process keeps stdout open so the process never exits on its own — every subprocess call in this tool uses `CreateNoWindow` + a hard timeout + `taskkill /T /F` rather than a plain blocking call.

## Requirements

- Windows, PowerShell 5.1+
- Node/npm and `openclaw` on PATH
- The gateway running as a Windows Scheduled Task (default: `OpenClaw Gateway`)
