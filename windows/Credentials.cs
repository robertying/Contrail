using System;
using System.Runtime.InteropServices;
using System.Text;
using FILETIME = System.Runtime.InteropServices.ComTypes.FILETIME;

namespace Contrail;

/// Server secrets (Shadowsocks passwords and VLESS UUIDs), kept in Windows Credential Manager (Control Panel → Credential Manager → Windows
/// Credentials) as generic credentials named io.ruiying.Contrail/<server id>.
static class Credentials {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct CREDENTIAL {
        public uint Flags;
        public uint Type;
        public IntPtr TargetName;
        public IntPtr Comment;
        public FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public IntPtr TargetAlias;
        public IntPtr UserName;
    }

    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredWrite(ref CREDENTIAL credential, uint flags);
    [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredRead(string target, uint type, uint flags, out IntPtr credential);
    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredDelete(string target, uint type, uint flags);
    [DllImport("advapi32.dll")]
    static extern void CredFree(IntPtr buffer);

    const uint CRED_TYPE_GENERIC = 1, CRED_PERSIST_LOCAL_MACHINE = 2;
    const int ERROR_NOT_FOUND = 1168;

    static string Target(Guid id) => $"io.ruiying.Contrail/{id}";

    public static string? Get(Guid id) {
        if (!CredRead(Target(id), CRED_TYPE_GENERIC, 0, out IntPtr ptr)) {
            int error = Marshal.GetLastWin32Error();
            if (error != ERROR_NOT_FOUND) Log.Write($"could not read a server password (error {error})");
            return null;
        }
        try {
            var cred = Marshal.PtrToStructure<CREDENTIAL>(ptr);
            if (cred.CredentialBlob == IntPtr.Zero || cred.CredentialBlobSize == 0) return "";
            var bytes = new byte[cred.CredentialBlobSize];
            Marshal.Copy(cred.CredentialBlob, bytes, 0, bytes.Length);
            return Encoding.Unicode.GetString(bytes);
        } finally {
            CredFree(ptr);
        }
    }

    /// Stores the secret, or removes it when empty. Returns false if Credential Manager refused.
    public static bool Set(Guid id, string? password) {
        if (string.IsNullOrEmpty(password)) { Delete(id); return true; }
        byte[] blob = Encoding.Unicode.GetBytes(password);
        IntPtr target = Marshal.StringToHGlobalUni(Target(id));
        IntPtr user = Marshal.StringToHGlobalUni("Contrail");
        IntPtr data = Marshal.AllocHGlobal(blob.Length);
        try {
            Marshal.Copy(blob, 0, data, blob.Length);
            var cred = new CREDENTIAL {
                Type = CRED_TYPE_GENERIC,
                TargetName = target,
                UserName = user,
                CredentialBlob = data,
                CredentialBlobSize = (uint)blob.Length,
                Persist = CRED_PERSIST_LOCAL_MACHINE,
            };
            if (CredWrite(ref cred, 0)) return true;
            Log.Write($"could not save a server password (error {Marshal.GetLastWin32Error()})");
            return false;
        } finally {
            // Don't leave the password in unmanaged memory.
            Marshal.Copy(new byte[blob.Length], 0, data, blob.Length);
            Marshal.FreeHGlobal(data);
            Marshal.FreeHGlobal(target);
            Marshal.FreeHGlobal(user);
        }
    }

    public static void Delete(Guid id) {
        if (!CredDelete(Target(id), CRED_TYPE_GENERIC, 0)) {
            int error = Marshal.GetLastWin32Error();
            if (error != ERROR_NOT_FOUND) Log.Write($"could not delete a server password (error {error})");
        }
    }
}
