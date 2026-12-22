// What a program in the package gets: where Windows puts what it writes, and what the package's own ways say.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

class Probe {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern int GetCurrentPackageFullName(ref int length, StringBuilder name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern int GetFinalPathNameByHandleW(SafeFileHandle file, StringBuilder path, int size, int how);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHGetKnownFolderPath(ref Guid id, uint flags, IntPtr token, out IntPtr path);
    static StringWriter said = new StringWriter();

    static void Try(string folder) {
        try {
            var path = Path.Combine(folder, "made " + Guid.NewGuid().ToString("N").Substring(0, 6) + ".txt");
            using (var file = new FileStream(path, FileMode.CreateNew)) {
                file.WriteByte(65);
                var final = new StringBuilder(1000);
                GetFinalPathNameByHandleW(file.SafeFileHandle, final, final.Capacity, 0);
                said.WriteLine("{0}\r\n    -> {1}", path, final);
            }
            var renamed = path.Replace("made ", "renamed ");
            File.Move(path, renamed);
            using (var file = File.OpenRead(renamed)) {
                var final = new StringBuilder(1000);
                GetFinalPathNameByHandleW(file.SafeFileHandle, final, final.Capacity, 0);
                said.WriteLine("    renamed -> {0}", final);
            }
            var there = Path.Combine(folder, "there.txt");
            if (File.Exists(there)) {
                File.Move(there, Path.Combine(folder, "there renamed.txt"));
                using (var file = File.OpenRead(Path.Combine(folder, "there renamed.txt"))) {
                    var final = new StringBuilder(1000);
                    GetFinalPathNameByHandleW(file.SafeFileHandle, final, final.Capacity, 0);
                    said.WriteLine("    one that was there, renamed -> {0}", final);
                }
            }
        } catch (Exception e) { said.WriteLine("{0}: {1}", folder, e.Message); }
    }

    static void Known(string name, string id, uint flags) {
        var guid = new Guid(id);
        IntPtr path;
        var how = SHGetKnownFolderPath(ref guid, flags, IntPtr.Zero, out path);
        said.WriteLine("{0} with 0x{1:x}: 0x{2:x} {3}", name, flags, how, Marshal.PtrToStringUni(path));
    }

    static int Main(string[] args) {
        var length = 500;
        var name = new StringBuilder(length);
        said.WriteLine("package: {0} {1}", GetCurrentPackageFullName(ref length, name), name);
        foreach (var flags in new uint[] { 0, 0x00080000, 0x00040000, 0x00010000, 0x00020000 })
            Known("LocalAppData", "F1B32785-6FBA-4FCF-9D55-7B8E7F157091", flags);
        foreach (var folder in args) Try(folder);
        File.WriteAllText(@"C:\look\probe.txt", said.ToString());
        return 0;
    }
}
