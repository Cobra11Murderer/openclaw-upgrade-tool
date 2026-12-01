' Elevates powershell.exe via ShellExecute's "runas" verb with a hidden window style,
' instead of PowerShell's own Start-Process -Verb RunAs -WindowStyle Hidden combination,
' which was found to suppress the WinForms window along with the console (not just
' cosmetic -- the GUI never rendered at all). ShellExecute is a different code path and
' mirrors exactly how the first, non-elevated hop already hides its console successfully
' (see upgrade-gui.vbs), so the same trick is applied here for the elevated hop too.
Dim args, i
args = ""
For i = 0 To WScript.Arguments.Count - 1
    args = args & " " & Chr(34) & WScript.Arguments(i) & Chr(34)
Next
Set shellApp = CreateObject("Shell.Application")
shellApp.ShellExecute "powershell.exe", "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass" & args, "", "runas", 0
