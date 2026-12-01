' Hidden-console launcher for gateway-watchdog.ps1, run by the "OpenClaw Gateway Watchdog"
' Scheduled Task. Prefers PowerShell 7 (pwsh.exe) if installed, falls back to the
' always-present Windows PowerShell (powershell.exe) otherwise.
Set objShell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)

psExe = "powershell.exe"
If objShell.Run("where pwsh.exe", 0, True) = 0 Then
    psExe = "pwsh.exe"
End If

cmd = "conhost.exe --headless " & psExe & " -NoProfile -ExecutionPolicy Bypass -File """ & scriptDir & "\gateway-watchdog.ps1"""
objShell.Run cmd, 0, False
