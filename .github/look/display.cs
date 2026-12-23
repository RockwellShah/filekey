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
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, IntPtr w, string l, uint how, uint wait, out IntPtr result);
    /// Tells every program that light or dark was changed.
    public static void TellColors() { SendMessageTimeoutW((IntPtr) 0xFFFF, 0x1A, IntPtr.Zero, "ImmersiveColorSet", 2, 3000, out _); }
    [DllImport("user32.dll")] static extern bool SystemParametersInfoW(int what, int a, IntPtr b, int how);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr how);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int how);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(int what, int x, int y, int more, IntPtr extra);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr window, int what, out int value, int size);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern int GetWindowThreadProcessId(IntPtr window, out int process);
    public static int Front() { int process; GetWindowThreadProcessId(GetForegroundWindow(), out process); return process; }
    public static bool Shows(IntPtr window) {
        int hidden = 0;
        DwmGetWindowAttribute(window, 14, out hidden, 4); // DWMWA_CLOAKED
        return IsWindowVisible(window) && hidden == 0;
    }
    public static void Press(double x, double y, bool right) {
        SetCursorPos((int)x - 6, (int)y - 2); System.Threading.Thread.Sleep(150);
        SetCursorPos((int)x, (int)y); System.Threading.Thread.Sleep(300);
        mouse_event(right ? 8 : 2, 0, 0, 0, IntPtr.Zero); System.Threading.Thread.Sleep(60);
        mouse_event(right ? 16 : 4, 0, 0, 0, IntPtr.Zero);
    }
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, int how);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr of, IntPtr after, string kind, string title);
    [DllImport("user32.dll")] static extern IntPtr SendMessageW(IntPtr window, int message, IntPtr a, IntPtr b);
    public static int Set(int width, int height) {
        var mode = new Mode(); mode.size = (short)Marshal.SizeOf(mode);
        EnumDisplaySettingsW(null, -1, ref mode);
        mode.width = width; mode.height = height; mode.fields = 0x80000 | 0x100000;
        return ChangeDisplaySettingsW(ref mode, 0);
    }
    [StructLayout(LayoutKind.Sequential)] struct Message { public IntPtr window; public int what; public IntPtr a, b; public int time, x, y, more; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr CreateWindowExW(int more, string kind, string title, uint style, int x, int y, int width, int height, IntPtr of, IntPtr menu, IntPtr program, IntPtr extra);
    [DllImport("user32.dll")] static extern int GetMessageW(out Message message, IntPtr window, int from, int to);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref Message message);
    // A window behind all others, with a picture: Windows writes its version over the wallpaper.
    public static void Backdrop(IntPtr bitmap, int width, int height) {
        var thread = new System.Threading.Thread(() => {
            RealPixels();
            var window = CreateWindowExW(0x08000080, "STATIC", null, 0x9000004E, 0, 0, width, height, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
            SendMessageW(window, 0x172, IntPtr.Zero, bitmap); // STM_SETIMAGE
            SetWindowPos(window, IntPtr.Zero, 0, 0, width, height, 0x10); // over the desktop: what opens later is over this
            Message message;
            while (GetMessageW(out message, IntPtr.Zero, 0, 0) > 0) DispatchMessageW(ref message);
        });
        thread.IsBackground = true;
        thread.Start();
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
