; Inno Setup script for OpenClaw Upgrade Tool.
; Installs per-user (no admin needed to install) -- the tool itself still
; self-elevates via UAC when actually run, since stopping/starting the
; OpenClaw Gateway Scheduled Task requires admin rights.

#define MyAppName "OpenClaw Upgrade Tool"
#define MyAppVersion "1.0.1"
#define MyAppPublisher "Cobra11Murderer"
#define MyAppURL "https://github.com/Cobra11Murderer/openclaw-upgrade-tool"

[Setup]
AppId={{B4F3C6B0-6E8E-4C8C-9B6B-3B2D2E0B6B8A}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}/releases
DefaultDirName={localappdata}\OpenClawUpgradeTool
DefaultGroupName=OpenClaw Upgrade Tool
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=dist
OutputBaseFilename=OpenClawUpgradeTool-Setup-{#MyAppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
LicenseFile=LICENSE
UninstallDisplayIcon={app}\upgrade-gui.vbs

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional shortcuts:"

[Files]
Source: "upgrade-gui.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "upgrade-gui.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "elevate-hidden.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "OpenClawUpgradeHelper.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "upgrade.ps1";     DestDir: "{app}"; Flags: ignoreversion
Source: "upgrade.cmd";     DestDir: "{app}"; Flags: ignoreversion
Source: "README.md";       DestDir: "{app}"; Flags: ignoreversion
Source: "LICENSE";         DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\OpenClaw Upgrade"; Filename: "{app}\upgrade-gui.vbs"; WorkingDir: "{app}"
Name: "{group}\{cm:UninstallProgram,OpenClaw Upgrade Tool}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\OpenClaw Upgrade"; Filename: "{app}\upgrade-gui.vbs"; WorkingDir: "{app}"; Tasks: desktopicon

; No [Run] postinstall launch: the tool self-elevates via UAC and starts managing a live
; gateway, so it should only ever open when the user deliberately double-clicks it -- not as
; an unannounced side effect of running the installer, silently or otherwise. (A `skipifsilent`
; postinstall Run entry here was found, live, to still fire and trigger a real UAC prompt even
; under /SILENT -- removed rather than relied on.)
