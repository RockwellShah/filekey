// Removes passkeys that a script saved with Windows Hello.
using System;
using System.Runtime.InteropServices;

public static class Passkeys {
    [StructLayout(LayoutKind.Sequential)] struct Which { public uint version; public IntPtr rp; public int privately; }
    [DllImport("webauthn.dll")] static extern int WebAuthNDeletePlatformCredential(int length, byte[] id);
    [DllImport("webauthn.dll")] static extern int WebAuthNGetPlatformCredentialList(ref Which which, out IntPtr list);
    static string Delete(byte[] id) { return "0x" + WebAuthNDeletePlatformCredential(id.Length, id).ToString("X8"); }
    public static string Delete(string id) { return Delete(Convert.FromBase64String(id)); }
    public static string DeleteAll(string rp) {
        var which = new Which { version = 1, rp = Marshal.StringToHGlobalUni(rp) };
        IntPtr list;
        var result = WebAuthNGetPlatformCredentialList(ref which, out list);
        if (result != 0) return "no list, 0x" + result.ToString("X8");
        var all = Marshal.ReadIntPtr(list, 8);
        var said = Marshal.ReadInt32(list) + " passkeys";
        for (var i = 0; i < Marshal.ReadInt32(list); i++) {
            var one = Marshal.ReadIntPtr(all, i * 8);
            var id = new byte[Marshal.ReadInt32(one, 4)];
            Marshal.Copy(Marshal.ReadIntPtr(one, 8), id, 0, id.Length);
            said += ", " + Delete(id);
        }
        return said;
    }
}
