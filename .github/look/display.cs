using System;
using System.Runtime.InteropServices;
public static class Display {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct Mode {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string device;
        public short specVersion, driverVersion, size, driverExtra; public int fields, x, y, orientation, fixedOutput;
        public short color, duplex, yResolution, ttOption, collate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string form;
        public short logPixels; public int bits, width, height, flags, frequency, icm, icmIntent, media, dither, r1, r2, panX, panY;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettingsW(string device, int which, ref Mode mode);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsW(ref Mode mode, int flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool SystemParametersInfoW(int what, int a, string b, int how);
    [DllImport("user32.dll")] static extern bool SystemParametersInfoW(int what, int a, IntPtr b, int how);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr how);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int how);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, int how);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr of, IntPtr after, string kind, string title);
    [DllImport("user32.dll")] static extern IntPtr SendMessageW(IntPtr window, int message, IntPtr a, IntPtr b);
    public static int Set(int width, int height) {
        var mode = new Mode(); mode.size = (short)Marshal.SizeOf(mode);
        EnumDisplaySettingsW(null, -1, ref mode);
        mode.width = width; mode.height = height; mode.fields = 0x80000 | 0x100000;
        return ChangeDisplaySettingsW(ref mode, 0);
    }
    public static bool Scale(int steps) { return SystemParametersInfoW(0x9F, steps, IntPtr.Zero, 1); }
    public static bool Wallpaper(string path) { return SystemParametersInfoW(20, 0, path, 3); }
    public static void RealPixels() { SetThreadDpiAwarenessContext((IntPtr)(-4)); }
    public static bool ToggleIcons() {
        for (var top = IntPtr.Zero; (top = FindWindowExW(IntPtr.Zero, top, null, null)) != IntPtr.Zero;) {
            var view = FindWindowExW(top, IntPtr.Zero, "SHELLDLL_DefView", null);
            if (view != IntPtr.Zero && FindWindowExW(view, IntPtr.Zero, "SysListView32", "FolderView") != IntPtr.Zero) {
                SendMessageW(view, 0x111, (IntPtr)0x7402, IntPtr.Zero);
                return true;
            }
        }
        return false;
    }
}
