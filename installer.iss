; Inno Setup script for the Unofficial Upgrade Tool for OpenClaw. It was called OpenClaw Upgrade Tool until
; v1.18.0. The AppId, the install folder and the exe and setup file names stay: that's how an older
; version is found and updated, and older versions only accept an update with that file name.
; Installs per-user (no admin needed to install) -- the tool itself still
; self-elevates via UAC when actually run, since stopping/starting the
; OpenClaw Gateway Scheduled Task requires admin rights.

#define MyAppName "Unofficial Upgrade Tool for OpenClaw"
#define MyAppVersion "1.24.0"
#define MyAppPublisher "Cobra11Murderer"
#define MyAppURL "https://github.com/Cobra11Murderer/unofficial-upgrade-tool-for-openclaw"

[Setup]
AppId={{B4F3C6B0-6E8E-4C8C-9B6B-3B2D2E0B6B8A}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}/releases
DefaultDirName={localappdata}\OpenClawUpgradeTool
DefaultGroupName={#MyAppName}
UsePreviousGroup=no
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=dist
OutputBaseFilename=OpenClawUpgradeTool-Setup-{#MyAppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
LicenseFile=LICENSE
SetupIconFile=app.ico
UninstallDisplayIcon={app}\OpenClawUpgradeTool.exe

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional shortcuts:"
Name: "installwatchdog"; Description: "Install the OpenClaw Gateway Watchdog (checks every 5 min; restarts the gateway automatically if it's down for 8+ min)"; GroupDescription: "Reliability:"; Flags: checkedonce

[Files]
Source: "OpenClawUpgradeTool.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "upgrade-gui.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "upgrade-gui.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "elevate-hidden.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "OpenClawUpgradeHelper.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "app.ico"; DestDir: "{app}"; Flags: ignoreversion
Source: "upgrade.ps1";     DestDir: "{app}"; Flags: ignoreversion
Source: "upgrade.cmd";     DestDir: "{app}"; Flags: ignoreversion
Source: "README.md";       DestDir: "{app}"; Flags: ignoreversion
Source: "LICENSE";         DestDir: "{app}"; Flags: ignoreversion
; Uninstall helper is always installed (even if the watchdog task itself isn't) so the
; uninstaller always has something safe to call -- it's a no-op if there's nothing to remove.
Source: "uninstall-watchdog-task.ps1"; DestDir: "{app}"; Flags: ignoreversion
; The watchdog script pair lives under the user's own OpenClaw data dir, not {app}, so it
; keeps running independently of this tool's own install/uninstall lifecycle -- removed
; explicitly by [UninstallRun] below instead.
Source: "gateway-watchdog.ps1"; DestDir: "{%USERPROFILE}\.openclaw"; Flags: ignoreversion uninsneveruninstall; Tasks: installwatchdog
; Backups are started by the watchdog, from next to it.
Source: "openclaw-backup.ps1"; DestDir: "{%USERPROFILE}\.openclaw"; Flags: ignoreversion uninsneveruninstall; Tasks: installwatchdog
; A copy of the watchdog and its task script always goes in {app} too: the [Run] entry below
; registers the task from there, and the tool's Quick setup can install the watchdog later if it
; was skipped here. (Until v1.15.0 the task script was marked dontcopy with no [Code] to extract
; it, so the [Run] entry pointed at a file that didn't exist and the task was never registered.)
Source: "gateway-watchdog.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "openclaw-backup.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "install-watchdog-task.ps1"; DestDir: "{app}"; Flags: ignoreversion

[InstallDelete]
; The VBScript launcher, gone since v1.17.1. The one in .openclaw stays: a watchdog task that isn't
; re-registered by this install may still start through it, until the tool switches it over.
Type: files; Name: "{app}\gateway-watchdog.vbs"
; Shortcuts under the old name. The desktop one only if a new one takes its place.
Type: filesandordirs; Name: "{userprograms}\OpenClaw Upgrade Tool"
Type: files; Name: "{autodesktop}\OpenClaw Upgrade.lnk"; Tasks: desktopicon

[Icons]
; Shortcuts launch the exe, not upgrade-gui.vbs, so the UAC prompt shows this tool's name and
; icon instead of Windows PowerShell's. AppUserModelID matches the one upgrade-gui.ps1 sets, so
; the running window groups with the shortcut on the taskbar.
Name: "{group}\{#MyAppName}"; Filename: "{app}\OpenClawUpgradeTool.exe"; WorkingDir: "{app}"; AppUserModelID: "Cobra11Murderer.OpenClawUpgradeTool"
Name: "{group}\{cm:UninstallProgram,{#MyAppName}}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\OpenClawUpgradeTool.exe"; WorkingDir: "{app}"; AppUserModelID: "Cobra11Murderer.OpenClawUpgradeTool"; Tasks: desktopicon

; No postinstall launch of upgrade-gui.vbs: the tool self-elevates via UAC and starts managing
; a live gateway, so it should only ever open when the user deliberately double-clicks it --
; not as an unannounced side effect of running the installer, silently or otherwise. (A
; `skipifsilent` postinstall Run entry here was found, live, to still fire and trigger a real
; UAC prompt even under /SILENT -- removed rather than relied on.)
[Run]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\install-watchdog-task.ps1"" -WatchdogPath ""{%USERPROFILE}\.openclaw\gateway-watchdog.ps1"""; Flags: runhidden; Tasks: installwatchdog

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\uninstall-watchdog-task.ps1"""; Flags: runhidden; RunOnceId: "RemoveWatchdogTask"
