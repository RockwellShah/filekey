using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class Identity {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern int GetPackageFullName(IntPtr process, ref int length, StringBuilder name);
    // The package that a process belongs to.
    public static string Of(IntPtr process) {
        int length = 512;
        var name = new StringBuilder(length);
        int result = GetPackageFullName(process, ref length, name);
        return result == 0 ? name.ToString() : result == 15700 ? "none" : "error " + result;
    }
}

// How long a window's threads don't answer.
public class Blocked {
    delegate bool Each(IntPtr window, IntPtr extra);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr of, Each each, IntPtr extra);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll")]
    static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, IntPtr a, IntPtr b, uint how, uint time, out IntPtr result);
    readonly Dictionary<uint, long> longest = new Dictionary<uint, long>();
    volatile bool ended;
    readonly List<Thread> threads = new List<Thread>();

    public Blocked(IntPtr of) {
        var one = new Dictionary<uint, IntPtr>();
        uint process;
        one[GetWindowThreadProcessId(of, out process)] = of;
        EnumChildWindows(of, (window, _) => { uint p; var t = GetWindowThreadProcessId(window, out p); if (!one.ContainsKey(t)) one[t] = window; return true; }, IntPtr.Zero);
        foreach (var it in one) {
            longest[it.Key] = 0;
            var thread = new Thread(() => {
                while (!ended) {
                    var watch = Stopwatch.StartNew();
                    IntPtr result;
                    SendMessageTimeoutW(it.Value, 0, IntPtr.Zero, IntPtr.Zero, 0, 60000, out result);
                    lock (longest) longest[it.Key] = Math.Max(longest[it.Key], watch.ElapsedMilliseconds);
                    Thread.Sleep(20);
                }
            });
            thread.IsBackground = true;
            thread.Start();
            threads.Add(thread);
        }
    }

    // The longest of any thread, in ms.
    public object End() {
        ended = true;
        foreach (var thread in threads) thread.Join();
        long most = 0;
        foreach (var it in longest) most = Math.Max(most, it.Value);
        return most.ToString();
    }
}
