using System;
using System.Runtime.InteropServices;
public static class Hello {
    [DllImport("webauthn.dll")] public static extern int WebAuthNGetApiVersionNumber();
    [DllImport("webauthn.dll")] public static extern int WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable(out int available);
    public static string Available() { int is_it; var result = WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable(out is_it); return result.ToString("x") + " " + is_it; }
}
