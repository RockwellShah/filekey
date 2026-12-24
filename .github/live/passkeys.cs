// Removes passkeys that a script saved with Windows Hello.
using System;
using System.Runtime.InteropServices;

public static class Passkeys {
    [DllImport("webauthn.dll")] static extern int WebAuthNDeletePlatformCredential(int length, byte[] id);
    public static string Delete(string id) { var bytes = Convert.FromBase64String(id); return "0x" + WebAuthNDeletePlatformCredential(bytes.Length, bytes).ToString("X8"); }
}
