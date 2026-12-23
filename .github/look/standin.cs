// In FileKey.exe's place: it writes down what it's started with, and what Windows says it's started for.
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Windows.ApplicationModel;

class StandIn {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetCommandLineW();

    static void Main(string[] args) {
        var timer = Stopwatch.StartNew();
        string kind;
        try {
            var given = AppInstance.GetActivatedEventArgs();
            kind = given == null ? "nothing" : given.Kind.ToString();
        } catch (Exception e) { kind = e.Message; }
        var note = string.Format("{0:HH:mm:ss} {1} [{2}] for {3} (in {4} ms), {5} in session {6}", DateTime.Now, Marshal.PtrToStringUni(GetCommandLineW()),
            args.Length, kind, timer.ElapsedMilliseconds, Environment.UserName, Process.GetCurrentProcess().SessionId);
        for (var n = 0; n < 50; n++) {
            try { File.AppendAllText(@"C:\look\told.txt", note + "\r\n"); break; } catch (IOException) { Thread.Sleep(20); }
        }
    }
}
