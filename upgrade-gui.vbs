' Launches upgrade-gui.ps1 with no visible console window.
' The script itself handles UAC elevation; you'll get one UAC prompt, then the window appears.
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & scriptDir & "\upgrade-gui.ps1"""
shell.Run cmd, 0, False
