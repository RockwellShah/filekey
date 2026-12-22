// In FileKey.exe's place: it writes down what it's started with, and stays for as long as C:\look\stay is there.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

class StandIn {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern int GetCurrentPackageFullName(ref int length, StringBuilder name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetCommandLineW();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern int RegisterApplicationRestart(string line, int flags);

    static void Main(string[] args) {
        var length = 500;
        var name = new StringBuilder(length);
        var packaged = GetCurrentPackageFullName(ref length, name);
        var given = "";
        if (args.Length > 0 && args[0] == "--stdin") {
            var told = new MemoryStream();
            Console.OpenStandardInput().CopyTo(told);
            given = Encoding.Unicode.GetString(told.ToArray()).Replace("\0", " | ");
        }
        var line = Marshal.PtrToStringUni(GetCommandLineW());
        var note = string.Format("{0:HH:mm:ss} {1} [{2}] in {3} package {4} {5} given: {6}", DateTime.Now, line, args.Length,
            Environment.CurrentDirectory, packaged, name, given);
        for (var n = 0; n < 50; n++) {
            try { File.AppendAllText(@"C:\look\told.txt", note + "\r\n"); break; } catch (IOException) { Thread.Sleep(20); }
        }
        if (File.Exists(@"C:\look\stay")) {
            RegisterApplicationRestart("--came-back", 1 | 2 | 8);
            var window = new Form { ShowInTaskbar = false, WindowState = FormWindowState.Minimized };
            window.FormClosing += (s, e) => File.AppendAllText(@"C:\look\told.txt", "closing: " + e.CloseReason + "\r\n");
            var timer = new System.Windows.Forms.Timer { Interval = 200 };
            timer.Tick += (s, e) => { if (!File.Exists(@"C:\look\stay")) Application.Exit(); };
            timer.Start();
            Application.Run(window);
        }
    }
}
