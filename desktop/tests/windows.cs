// What installer.ps1 needs of Windows itself.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class Screen {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr FindWindowExW(IntPtr of, IntPtr after, string kind, string title);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(int what, int x, int y, int more, IntPtr extra);

    // The windows of a kind, from the front to the back.
    public static List<IntPtr> Find(string kind) {
        var found = new List<IntPtr>();
        for (var window = IntPtr.Zero; (window = FindWindowExW(IntPtr.Zero, window, kind, null)) != IntPtr.Zero;) found.Add(window);
        return found;
    }

    public static void Click(double x, double y) {
        SetCursorPos((int)x, (int)y);
        Thread.Sleep(300);
        mouse_event(2, 0, 0, 0, IntPtr.Zero); // MOUSEEVENTF_LEFTDOWN
        Thread.Sleep(50);
        mouse_event(4, 0, 0, 0, IntPtr.Zero); // MOUSEEVENTF_LEFTUP
    }
}

// The older kind of menu, if one is open.
public static class OlderMenu {
    [StructLayout(LayoutKind.Sequential)] struct Area { public int left, top, right, bottom; }
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern IntPtr SendMessageW(IntPtr window, int message, IntPtr a, IntPtr b);
    [DllImport("user32.dll")] static extern int GetMenuItemCount(IntPtr menu);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetMenuStringW(IntPtr menu, int item, StringBuilder text, int size, int how);
    [DllImport("user32.dll", SetLastError = true)] static extern bool GetMenuItemRect(IntPtr window, IntPtr menu, int item, out Area at);

    static IntPtr Find() {
        foreach (var window in Screen.Find("#32768"))
            if (IsWindowVisible(window)) return SendMessageW(window, 0x1E1, IntPtr.Zero, IntPtr.Zero); // MN_GETHMENU
        return IntPtr.Zero;
    }

    public static string[] Items() {
        var menu = Find();
        var names = new string[Math.Max(GetMenuItemCount(menu), 0)];
        for (int item = 0; item < names.Length; item++) {
            var name = new StringBuilder(200);
            GetMenuStringW(menu, item, name, name.Capacity, 0x400); // MF_BYPOSITION
            names[item] = name.ToString();
        }
        return names;
    }

    public static void Press(string name) {
        Area at;
        if (!GetMenuItemRect(IntPtr.Zero, Find(), Array.IndexOf(Items(), name), out at)) throw new Win32Exception();
        Screen.Click((at.left + at.right) / 2, (at.top + at.bottom) / 2);
    }
}

public static class Library {
    // Have this program use it, as Explorer does.
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr LoadLibraryW(string path);
    [DllImport("kernel32.dll")] public static extern bool FreeLibrary(IntPtr library);
}
