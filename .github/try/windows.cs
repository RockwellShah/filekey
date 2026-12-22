// What installer.ps1 needs of Windows itself.
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;

public static class Screen {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowExW(IntPtr of, IntPtr after, string kind, string title);
    [DllImport("user32.dll")] public static extern IntPtr GetShellWindow();
    [DllImport("user32.dll")] public static extern int GetWindowThreadProcessId(IntPtr window, out int process);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(int what, int x, int y, int more, IntPtr extra);

    public static void Click(int x, int y) {
        SetCursorPos(x, y);
        Thread.Sleep(300);
        mouse_event(2, 0, 0, 0, IntPtr.Zero);
        Thread.Sleep(50);
        mouse_event(4, 0, 0, 0, IntPtr.Zero);
    }
}

// The menu of the old kind that's open: Explorer's whole right-click menu, once "Show more options" is pressed.
public static class Menu {
    [StructLayout(LayoutKind.Sequential)] struct Area { public int left, top, right, bottom; }
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern IntPtr SendMessageW(IntPtr window, int message, IntPtr a, IntPtr b);
    [DllImport("user32.dll")] static extern int GetMenuItemCount(IntPtr menu);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetMenuStringW(IntPtr menu, int item, StringBuilder text, int size, int how);
    [DllImport("user32.dll", SetLastError = true)] static extern bool GetMenuItemRect(IntPtr window, IntPtr menu, int item, out Area at);

    static IntPtr Open() {
        for (var window = IntPtr.Zero; (window = Screen.FindWindowExW(IntPtr.Zero, window, "#32768", null)) != IntPtr.Zero;)
            if (IsWindowVisible(window)) return SendMessageW(window, 0x1E1, IntPtr.Zero, IntPtr.Zero); // MN_GETHMENU
        return IntPtr.Zero;
    }

    public static string[] Items() {
        var menu = Open();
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
        if (!GetMenuItemRect(IntPtr.Zero, Open(), Array.IndexOf(Items(), name), out at)) throw new Win32Exception();
        Screen.Click((at.left + at.right) / 2, (at.top + at.bottom) / 2);
    }
}

// Starts programs as Windows does for a person who isn't an administrator at that moment. On GitHub's computers everything runs as one,
// and Explorer then looks past the classes that are registered for one person only.
public static class Person {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Startup {
        public int size; public string reserved, desktop, title; public int x, y, width, height, columns, rows, fill, flags;
        public short show, more; public IntPtr moreOf, input, output, error;
    }
    [StructLayout(LayoutKind.Sequential)] struct Started { public IntPtr process, thread; public int processId, threadId; }
    [StructLayout(LayoutKind.Sequential)] struct Label { public IntPtr sid; public int attributes; }
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SaferCreateLevel(int scope, int level, int flags, out IntPtr handle, IntPtr reserved);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SaferComputeTokenFromLevel(IntPtr level, IntPtr given, out IntPtr token, int flags, IntPtr reserved);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool ConvertStringSidToSidW(string text, out IntPtr sid);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string text, int revision, out IntPtr descriptor, out int size);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetSecurityDescriptorDacl(IntPtr descriptor, out bool present, out IntPtr list, out bool defaulted);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetTokenInformation(IntPtr token, int kind, ref Label label, int size);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetTokenInformation(IntPtr token, int kind, ref IntPtr list, int size);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessAsUserW(IntPtr token, string program, StringBuilder command, IntPtr process, IntPtr thread, bool inherit, int flags,
        IntPtr environment, string folder, ref Startup startup, out Started started);
    [DllImport("kernel32.dll")] static extern int WaitForSingleObject(IntPtr handle, int time);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr process, out int code);

    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(int access, bool inherit, int process);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, int access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool GetTokenInformation(IntPtr token, int kind, byte[] information, int size, out int needed);

    static void Must(bool done) { if (!done) throw new Win32Exception(); }

    // A program's integrity level: 8192 is a person's, and 12288 an administrator's.
    public static int Level(int process) {
        IntPtr token;
        int needed;
        var label = new byte[100];
        Must(OpenProcessToken(OpenProcess(0x1000, false, process), 8, out token)); // PROCESS_QUERY_LIMITED_INFORMATION, TOKEN_QUERY
        Must(GetTokenInformation(token, 25, label, label.Length, out needed));
        return BitConverter.ToInt32(label, needed - 4); // It ends with the level.
    }

    // This program's own, without an administrator's rights, and with a medium integrity level.
    static IntPtr Token() {
        IntPtr level, token, medium, descriptor, list;
        int size;
        bool present, defaulted;
        Must(SaferCreateLevel(2, 0x20000, 1, out level, IntPtr.Zero)); // SAFER_LEVELID_NORMALUSER
        Must(SaferComputeTokenFromLevel(level, IntPtr.Zero, out token, 0, IntPtr.Zero));
        Must(ConvertStringSidToSidW("S-1-16-8192", out medium));
        var label = new Label { sid = medium, attributes = 0x20 }; // SE_GROUP_INTEGRITY
        Must(SetTokenInformation(token, 25, ref label, Marshal.SizeOf(label) + 12)); // TokenIntegrityLevel
        // Whatever it makes is the person's, and not an administrator's.
        var access = "D:(A;;GA;;;SY)(A;;GA;;;" + WindowsIdentity.GetCurrent().User.Value + ")";
        Must(ConvertStringSecurityDescriptorToSecurityDescriptorW(access, 1, out descriptor, out size));
        Must(GetSecurityDescriptorDacl(descriptor, out present, out list, out defaulted));
        Must(SetTokenInformation(token, 6, ref list, IntPtr.Size)); // TokenDefaultDacl
        return token;
    }

    static IntPtr Go(string command) {
        Started started;
        var startup = new Startup { desktop = @"winsta0\default" };
        startup.size = Marshal.SizeOf(startup);
        Must(CreateProcessAsUserW(Token(), null, new StringBuilder(command), IntPtr.Zero, IntPtr.Zero, false, 0, IntPtr.Zero, null, ref startup, out started));
        return started.process;
    }

    public static void Start(string command) { Go(command); }

    // Waits for it to end, though not for what it starts, and gives its exit code.
    public static int Run(string command, int seconds) {
        var process = Go(command);
        int code;
        if (WaitForSingleObject(process, seconds * 1000) != 0) throw new TimeoutException(command + " never ended");
        Must(GetExitCodeProcess(process, out code));
        return code;
    }
}
