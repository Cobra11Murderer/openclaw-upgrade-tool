// Tiny launcher so the UAC prompt and the shortcut show this tool's own name and icon instead of
// Windows PowerShell's. It starts non-elevated: if the tool is already running (often hidden in
// the tray), it signals that copy to show its window and exits -- no UAC prompt, no second copy.
// Otherwise it relaunches itself elevated ("runas", so UAC still shows this exe's name and icon),
// and the elevated copy starts upgrade-gui.ps1, which then skips its own vbs-based UAC relaunch.
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("Unofficial Upgrade Tool for OpenClaw")]
[assembly: AssemblyProduct("Unofficial Upgrade Tool for OpenClaw")]
[assembly: AssemblyCompany("Cobra11Murderer")]
[assembly: AssemblyVersion("1.24.0.0")]
[assembly: AssemblyFileVersion("1.24.0.0")]

static class Launcher
{
    // Must match $showEventName in upgrade-gui.ps1.
    const string ShowEventName = @"Local\OpenClawUpgradeTool.Show";

    [STAThread]
    static void Main(string[] args)
    {
        bool elevatedHop = args.Length > 0 && args[0] == "--elevated";
        if (!elevatedHop)
        {
            try
            {
                using (var ev = EventWaitHandle.OpenExisting(ShowEventName))
                {
                    ev.Set();
                    return;
                }
            }
            catch (WaitHandleCannotBeOpenedException) { }
            catch (UnauthorizedAccessException) { }

            var self = new ProcessStartInfo(Application.ExecutablePath, "--elevated");
            self.UseShellExecute = true;
            self.Verb = "runas";
            try { Process.Start(self); }
            catch (Win32Exception) { }   // UAC prompt declined
            return;
        }

        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "upgrade-gui.ps1");
        if (!File.Exists(script))
        {
            MessageBox.Show("upgrade-gui.ps1 was not found next to this launcher:\n\n" + dir,
                "Unofficial Upgrade Tool for OpenClaw", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return;
        }
        var psi = new ProcessStartInfo("powershell.exe",
            "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + script + "\"");
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.WorkingDirectory = dir;
        Process.Start(psi);
    }
}
