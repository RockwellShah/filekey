// Windows' passkey API, asked in several ways, to see which of them give a key.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class Hello {
    [DllImport("webauthn.dll")] public static extern int WebAuthNGetApiVersionNumber();
    [DllImport("webauthn.dll")] static extern int WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable(out int available);
    [DllImport("webauthn.dll")] static extern int WebAuthNAuthenticatorMakeCredential(IntPtr window, ref Rp rp, ref User user, ref Kinds kinds, ref Client client, ref MakeOptions options, out IntPtr made);
    [DllImport("webauthn.dll")] static extern int WebAuthNAuthenticatorGetAssertion(IntPtr window, [MarshalAs(UnmanagedType.LPWStr)] string rp, ref Client client, ref GetOptions options, out IntPtr answer);
    [DllImport("webauthn.dll")] static extern IntPtr WebAuthNGetErrorName(int code);

    [DllImport("webauthn.dll")] static extern int WebAuthNGetCancellationId(out Guid id);
    [DllImport("webauthn.dll")] static extern int WebAuthNCancelCurrentOperation(ref Guid id);
    public static uint Timeout = 120000;
    static Guid stoppable;
    static IntPtr stoppableAt = IntPtr.Zero;
    public static string MakeStoppable() { var result = WebAuthNGetCancellationId(out stoppable); stoppableAt = Put(stoppable); return Name(result) + " " + stoppable; }
    public static string Stop() { return Name(WebAuthNCancelCurrentOperation(ref stoppable)); }

    public static string Available() { int isIt; var result = WebAuthNIsUserVerifyingPlatformAuthenticatorAvailable(out isIt); return result.ToString("x") + " " + isIt; }

    [StructLayout(LayoutKind.Sequential)] struct Rp { public uint version; public IntPtr id, name, icon; }
    [StructLayout(LayoutKind.Sequential)] struct User { public uint version, idLen; public IntPtr id, name, icon, displayName; }
    [StructLayout(LayoutKind.Sequential)] struct Kind { public uint version; public IntPtr type; public int algorithm; }
    [StructLayout(LayoutKind.Sequential)] struct Kinds { public uint count; public IntPtr all; }
    [StructLayout(LayoutKind.Sequential)] struct Client { public uint version, len; public IntPtr json, hash; }
    [StructLayout(LayoutKind.Sequential)] struct Listed { public uint count; public IntPtr all; }
    [StructLayout(LayoutKind.Sequential)] struct Extension { public IntPtr id; public uint len; public IntPtr value; }
    [StructLayout(LayoutKind.Sequential)] struct Salt { public uint firstLen; public IntPtr first; public uint secondLen; public IntPtr second; }
    [StructLayout(LayoutKind.Sequential)] struct Salts { public IntPtr all; public uint count; public IntPtr each; }
    [StructLayout(LayoutKind.Sequential)] struct Passkey { public uint version, idLen; public IntPtr id, type; public uint transports; }
    [StructLayout(LayoutKind.Sequential)] struct MakeOptions {
        public uint version, timeout; public Listed credentials, extensions; public uint attachment; public int resident;
        public uint verification, attestation, flags; public IntPtr cancellation, exclude; public uint enterprise, blob;
        public int preferResident, inPrivate, enablePrf;
        public IntPtr linked; public uint jsonLen; public IntPtr json;                                                     // 7
        public IntPtr prfEval; public uint hintCount; public IntPtr hints; public int payment;                             // 8
        public IntPtr origin; public uint optionsLen; public IntPtr options; public uint authenticatorLen; public IntPtr authenticator; // 9
    }
    [StructLayout(LayoutKind.Sequential)] struct GetOptions {
        public uint version, timeout; public Listed credentials, extensions; public uint attachment, verification, flags;
        public IntPtr appId, appIdUsed, cancellation, allow; public uint blobOperation, blobLen; public IntPtr blob, salts; public int inPrivate;
        public IntPtr linked; public int autoFill; public uint jsonLen; public IntPtr json;                                // 7
        public uint hintCount; public IntPtr hints;                                                                        // 8
        public IntPtr origin; public uint optionsLen; public IntPtr options; public uint authenticatorLen; public IntPtr authenticator; // 9
    }
    [StructLayout(LayoutKind.Sequential)] struct Made {
        public uint version; public IntPtr format; public uint authLen; public IntPtr auth; public uint attLen; public IntPtr att; public uint decodeType; public IntPtr decode;
        public uint objectLen; public IntPtr attObject; public uint idLen; public IntPtr id;
        public Listed extensions; public uint transport; public int enterprise, blob, resident, prf;
        public uint unsignedLen; public IntPtr unsigned;                                                                   // 6
        public IntPtr secret; public int payment;                                                                          // 7
        public uint transports, clientLen; public IntPtr client; public uint responseLen; public IntPtr response;          // 8
    }
    [StructLayout(LayoutKind.Sequential)] struct Answered {
        public uint version, authLen; public IntPtr auth; public uint signatureLen; public IntPtr signature;
        public uint passkeyVersion, idLen; public IntPtr id, type; public uint userLen; public IntPtr user;
        public Listed extensions; public uint blobLen; public IntPtr blob; public uint blobStatus;                         // 2
        public IntPtr secret;                                                                                              // 3
        public uint transport;                                                                                             // 4
        public uint unsignedLen; public IntPtr unsigned;                                                                   // 5
    }

    static IntPtr Wide(string text) { return Marshal.StringToHGlobalUni(text); }
    static IntPtr Bytes(byte[] all) { var at = Marshal.AllocHGlobal(all.Length + 1); Marshal.Copy(all, 0, at, all.Length); return at; }
    static IntPtr Put<T>(T one) where T : struct { var at = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(T))); Marshal.StructureToPtr(one, at, false); return at; }
    static byte[] Take(IntPtr at, uint len) { var all = new byte[at == IntPtr.Zero ? 0 : len]; if (all.Length > 0) Marshal.Copy(at, all, 0, all.Length); return all; }
    static string Hex(byte[] all, int from, int len) { return from >= all.Length ? "nothing" : BitConverter.ToString(all, from, Math.Max(0, Math.Min(len, all.Length - from))).Replace("-", "").ToLower(); }
    static int Field(IntPtr at, Type of, string name) { return Marshal.ReadInt32(at, (int) Marshal.OffsetOf(of, name)); }
    static IntPtr Pointer(IntPtr at, Type of, string name) { return Marshal.ReadIntPtr(at, (int) Marshal.OffsetOf(of, name)); }
    static string Name(int code) { return "0x" + code.ToString("X8") + " " + Marshal.PtrToStringUni(WebAuthNGetErrorName(code)); }

    static Client For(string kind) {
        var json = Encoding.UTF8.GetBytes("{\"type\":\"" + kind + "\",\"challenge\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\",\"origin\":\"https://filekey.app\",\"crossOrigin\":false}");
        return new Client { version = 1, len = (uint) json.Length, json = Bytes(json), hash = Wide("SHA-256") };
    }
    // SHA-256("FILEKEY-v1/prf-input/identity"), as FileKey asks for.
    static byte[] Input() { using (var hash = System.Security.Cryptography.SHA256.Create()) return hash.ComputeHash(Encoding.ASCII.GetBytes("FILEKEY-v1/prf-input/identity")); }
    static IntPtr OneSalt() { return Put(new Salt { firstLen = 32, first = Bytes(Input()) }); }
    static string Secret(IntPtr at) {
        if (at == IntPtr.Zero) return "none";
        var salt = (Salt) Marshal.PtrToStructure(at, typeof(Salt));
        return salt.firstLen + " bytes, " + Hex(Take(salt.first, salt.firstLen), 0, 8) + "...";
    }
    static string Extensions(Listed listed) {
        var all = new List<string>();
        for (var i = 0; i < listed.count; i++) {
            var one = (Extension) Marshal.PtrToStructure(listed.all + i * Marshal.SizeOf(typeof(Extension)), typeof(Extension));
            all.Add(Marshal.PtrToStringUni(one.id) + "=" + Hex(Take(one.value, one.len), 0, 16));
        }
        return "[" + string.Join(", ", all) + "]";
    }

    // Both on a thread of their own, so that the window can go on answering.
    public static Thread StartCreate(IntPtr window, string name, int version, bool enable, bool extension, bool eval, int[] algorithms, StringBuilder told) {
        return Start(told, () => told.AppendLine("ID " + Create(window, name, version, enable, extension, eval, algorithms, told)));
    }
    public static Thread StartSignIn(IntPtr window, string id, int version, bool salted, StringBuilder told) { return Start(told, () => SignIn(window, id, version, salted, told)); }
    static Thread Start(StringBuilder told, Action go) {
        var thread = new Thread(() => { try { go(); } catch (Exception e) { told.AppendLine("  " + e); } });
        thread.Start();
        return thread;
    }

    // Saves a passkey, and gives its ID (or "").
    static string Create(IntPtr window, string name, int version, bool enable, bool extension, bool eval, int[] algorithms, StringBuilder told) {
        var rp = new Rp { version = 1, id = Wide("filekey.app"), name = Wide("FileKey") };
        var user = new User { version = 1, idLen = 16, id = Bytes(Guid.NewGuid().ToByteArray()), name = Wide(name), displayName = Wide(name) };
        var kinds = new Kinds { count = (uint) algorithms.Length, all = Marshal.AllocHGlobal(algorithms.Length * Marshal.SizeOf(typeof(Kind))) };
        for (var i = 0; i < algorithms.Length; i++)
            Marshal.StructureToPtr(new Kind { version = 1, type = Wide("public-key"), algorithm = algorithms[i] }, kinds.all + i * Marshal.SizeOf(typeof(Kind)), false);
        var client = For("webauthn.create");
        var options = new MakeOptions { version = (uint) version, timeout = Timeout, resident = 1, verification = 1, attestation = 1, enablePrf = enable ? 1 : 0, cancellation = stoppableAt };
        if (extension) options.extensions = new Listed { count = 1, all = Put(new Extension { id = Wide("hmac-secret"), len = 4, value = Put(1) }) };
        if (eval) options.prfEval = OneSalt();
        IntPtr at;
        var started = DateTime.Now;
        var result = WebAuthNAuthenticatorMakeCredential(window, ref rp, ref user, ref kinds, ref client, ref options, out at);
        told.AppendLine("  create: " + Name(result) + " after " + (int) (DateTime.Now - started).TotalSeconds + " s");
        if (result < 0 || at == IntPtr.Zero) return "";
        var its = Field(at, typeof(Made), "version");
        var auth = Take(Pointer(at, typeof(Made), "auth"), (uint) Field(at, typeof(Made), "authLen"));
        var id = Take(Pointer(at, typeof(Made), "id"), (uint) Field(at, typeof(Made), "idLen"));
        var extensions = new Listed { count = (uint) Field(at, typeof(Made), "extensions"), all = Marshal.ReadIntPtr(at, (int) Marshal.OffsetOf(typeof(Made), "extensions") + IntPtr.Size) };
        told.AppendLine("  answer v" + its + ", bPrfEnabled=" + Field(at, typeof(Made), "prf") + ", transport=0x" + Field(at, typeof(Made), "transport").ToString("x") + ", resident=" + Field(at, typeof(Made), "resident") + ", extensions " + Extensions(extensions));
        if (its >= 7) told.AppendLine("  key at creation: " + Secret(Pointer(at, typeof(Made), "secret")));
        told.AppendLine("  flags=0x" + auth[32].ToString("x2") + ", AAGUID " + Hex(auth, 37, 16) + ", " + auth.Length + " bytes, the public key starts " + Hex(auth, 55 + id.Length, 12) + ", the end is " + Hex(auth, Math.Max(0, auth.Length - 40), 40));
        return Convert.ToBase64String(id);
    }

    static void SignIn(IntPtr window, string id, int version, bool salted, StringBuilder told) {
        var client = For("webauthn.get");
        var options = new GetOptions { version = (uint) version, timeout = Timeout, verification = 1, cancellation = stoppableAt };
        if (id != "") {
            var bytes = Convert.FromBase64String(id);
            var passkey = Put(new Passkey { version = 1, idLen = (uint) bytes.Length, id = Bytes(bytes), type = Wide("public-key") });
            options.allow = Put(new Listed { count = 1, all = Put(passkey) });
        }
        if (salted) options.salts = Put(new Salts { all = OneSalt() });
        IntPtr at;
        var started = DateTime.Now;
        var result = WebAuthNAuthenticatorGetAssertion(window, "filekey.app", ref client, ref options, out at);
        told.AppendLine("  sign in v" + version + (salted ? " for the key: " : " without asking for a key: ") + Name(result) + " after " + (int) (DateTime.Now - started).TotalSeconds + " s");
        if (result < 0 || at == IntPtr.Zero) return;
        var its = Field(at, typeof(Answered), "version");
        var auth = Take(Pointer(at, typeof(Answered), "auth"), (uint) Field(at, typeof(Answered), "authLen"));
        told.AppendLine("  answer v" + its + ", key: " + (its >= 3 ? Secret(Pointer(at, typeof(Answered), "secret")) : "-") + ", transport=0x" + (its >= 4 ? Field(at, typeof(Answered), "transport").ToString("x") : "-") + ", flags=0x" + auth[32].ToString("x2") + ", after them " + Hex(auth, 37, 40));
    }
}
