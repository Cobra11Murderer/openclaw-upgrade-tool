// Tiny elevated launcher so the UAC prompt and the shortcut show this tool's own name and icon
// instead of Windows PowerShell's. The manifest asks for admin up front, so upgrade-gui.ps1
// starts already elevated and skips its own vbs-based UAC relaunch.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("OpenClaw Upgrade Tool")]
[assembly: AssemblyProduct("OpenClaw Upgrade Tool")]
[assembly: AssemblyCompany("Cobra11Murderer")]
[assembly: AssemblyVersion("1.5.2.0")]
[assembly: AssemblyFileVersion("1.5.2.0")]

static class Launcher
{
    [STAThread]
    static void Main()
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "upgrade-gui.ps1");
        if (!File.Exists(script))
        {
            MessageBox.Show("upgrade-gui.ps1 was not found next to this launcher:\n\n" + dir,
                "OpenClaw Upgrade Tool", MessageBoxButtons.OK, MessageBoxIcon.Error);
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
