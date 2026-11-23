using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace Contrail;

/// The current user's system proxy (Settings → Network & internet → Proxy), set through WinINet's
/// per-connection options, the same way Windows' own settings page does. No admin rights needed.
/// Before the first change, the existing settings (proxy on/off, server, bypass list) are saved to
/// %LOCALAPPDATA%\Contrail\proxy-snapshot.json, so they can be put back exactly, even after a crash.
/// Contrail's local-network entries are added to the existing bypass list rather than replacing it.
/// Settings are only restored while they still point at Contrail, so another app's proxy isn't wiped.
static class SystemProxy {
    /// The settings before Contrail changed them.
    sealed record Snapshot(int Port, uint Flags, string Server, string Bypass);

    static readonly string SnapshotPath = Path.Combine(Log.Folder, "proxy-snapshot.json");

    [StructLayout(LayoutKind.Sequential)]
    struct INTERNET_PER_CONN_OPTION {
        public uint dwOption;
        // A union of DWORD, LPWSTR and FILETIME; pointer-sized and pointer-aligned on 64-bit Windows.
        public IntPtr Value;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct INTERNET_PER_CONN_OPTION_LIST {
        public uint dwSize;
        public IntPtr pszConnection;   // null: the LAN connection
        public uint dwOptionCount;
        public uint dwOptionError;
        public IntPtr pOptions;
    }

    [DllImport("wininet.dll", EntryPoint = "InternetSetOptionW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool InternetSetOption(IntPtr internet, int option, IntPtr buffer, int length);
    [DllImport("wininet.dll", EntryPoint = "InternetQueryOptionW", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool InternetQueryOption(IntPtr internet, int option, IntPtr buffer, ref int length);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalFree(IntPtr mem);

    const int INTERNET_OPTION_REFRESH = 37, INTERNET_OPTION_SETTINGS_CHANGED = 39,
              INTERNET_OPTION_PER_CONNECTION_OPTION = 75, INTERNET_OPTION_PROXY_SETTINGS_CHANGED = 95;
    const uint INTERNET_PER_CONN_FLAGS = 1, INTERNET_PER_CONN_PROXY_SERVER = 2, INTERNET_PER_CONN_PROXY_BYPASS = 3;
    // The flags as the Proxy settings page shows them. INTERNET_PER_CONN_FLAGS is the effective state, from
    // which Windows drops "Automatically detect settings" when detection found nothing; saving that would
    // turn the checkbox off for good on restore. Microsoft documents this option for Windows 7 and later.
    const uint INTERNET_PER_CONN_FLAGS_UI = 10;
    const uint PROXY_TYPE_DIRECT = 1, PROXY_TYPE_PROXY = 2;

    const string Bypass = "localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;" +
                          "172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*;192.168.*;<local>";

    static string Address(int port) => $"127.0.0.1:{port}";

    public static void Set(int port) {
        if (!Read(out uint flags, out string? server, out string? bypass)) return;
        var snapshot = LoadSnapshot();
        if (snapshot == null || snapshot.Port != port) {
            // Settings already pointing at Contrail (after a crash that lost the snapshot) are saved as no proxy.
            snapshot = IsOurs(flags, server, port)
                ? new Snapshot(port, PROXY_TYPE_DIRECT, "", "")
                : new Snapshot(port, flags, server ?? "", bypass ?? "");
            SaveSnapshot(snapshot);
        }
        // Auto-detect and setup scripts take precedence over a manual proxy, so they are off while
        // Contrail is on and come back with the rest of the snapshot.
        if (Write(PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY, Address(port), Merged(snapshot.Bypass)))
            Log.Write($"system proxy set to {Address(port)}");
    }

    /// The port a leftover snapshot was taken for (after a crash), if there is one.
    public static int? SnapshotPort => LoadSnapshot()?.Port;

    /// Puts back the settings from before Contrail changed them, if they still point at Contrail on this port.
    /// The bypass list is only put back if it's still Contrail's, so an edit made meanwhile stays.
    public static void ClearIfOurs(int port) {
        var snapshot = LoadSnapshot();
        // Keep the snapshot if the current settings can't be read, so a later attempt can still restore them.
        if (!Read(out uint flags, out string? server, out string? bypass)) return;
        try {
            if (!IsOurs(flags, server, port)) return;
            if (snapshot != null && snapshot.Port == port) {
                string keepBypass = (bypass ?? "") == Merged(snapshot.Bypass) ? snapshot.Bypass : bypass ?? "";
                if (Write(snapshot.Flags, snapshot.Server, keepBypass))
                    Log.Write("system proxy settings restored");
            } else if (Write((flags & ~PROXY_TYPE_PROXY) | PROXY_TYPE_DIRECT, null, null)) {
                Log.Write("system proxy turned off");
            }
        } finally {
            try { File.Delete(SnapshotPath); } catch { }
        }
    }

    static bool IsOurs(uint flags, string? server, int port) =>
        (flags & PROXY_TYPE_PROXY) != 0 && server == Address(port);

    /// The existing bypass entries first, then Contrail's local-network entries they lack; "<local>" stays last.
    static string Merged(string own) {
        static IEnumerable<string> Split(string list) =>
            list.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        var entries = Split(own).Where(e => e != "<local>").ToList();
        entries.AddRange(Split(Bypass).Where(e => e != "<local>" && !entries.Contains(e, StringComparer.OrdinalIgnoreCase)));
        entries.Add("<local>");
        return string.Join(';', entries);
    }

    static Snapshot? LoadSnapshot() {
        try { return File.Exists(SnapshotPath) ? JsonSerializer.Deserialize<Snapshot>(File.ReadAllText(SnapshotPath)) : null; } catch (Exception e) { Log.Write($"proxy settings snapshot unreadable: {e.Message}"); return null; }
    }

    static void SaveSnapshot(Snapshot snapshot) {
        try {
            Directory.CreateDirectory(Log.Folder);
            File.WriteAllText(SnapshotPath + ".tmp", JsonSerializer.Serialize(snapshot));
            File.Move(SnapshotPath + ".tmp", SnapshotPath, true);
        } catch (Exception e) { Log.Write($"could not save the proxy settings snapshot: {e.Message}"); }
    }

    /// Writes the flags both as the settings page shows them and as the effective flags, or only the
    /// effective flags where the first isn't supported.
    static bool Write(uint flags, string? server, string? bypass) =>
        Write(true, flags, server, bypass, quiet: true) || Write(false, flags, server, bypass, quiet: false);

    static bool Write(bool includeUI, uint flags, string? server, string? bypass, bool quiet) {
        var options = new List<INTERNET_PER_CONN_OPTION>();
        var allocated = new List<IntPtr>();
        int size = Marshal.SizeOf<INTERNET_PER_CONN_OPTION>();
        IntPtr optionsPtr = IntPtr.Zero, listPtr = IntPtr.Zero;
        try {
            if (includeUI) options.Add(new() { dwOption = INTERNET_PER_CONN_FLAGS_UI, Value = (IntPtr)flags });
            options.Add(new() { dwOption = INTERNET_PER_CONN_FLAGS, Value = (IntPtr)flags });
            if (server != null) {
                allocated.Add(Marshal.StringToHGlobalUni(server));
                options.Add(new() { dwOption = INTERNET_PER_CONN_PROXY_SERVER, Value = allocated[^1] });
                allocated.Add(Marshal.StringToHGlobalUni(bypass ?? ""));
                options.Add(new() { dwOption = INTERNET_PER_CONN_PROXY_BYPASS, Value = allocated[^1] });
            }
            optionsPtr = Marshal.AllocHGlobal(size * options.Count);
            for (int i = 0; i < options.Count; i++)
                Marshal.StructureToPtr(options[i], optionsPtr + i * size, false);

            var list = new INTERNET_PER_CONN_OPTION_LIST {
                dwSize = (uint)Marshal.SizeOf<INTERNET_PER_CONN_OPTION_LIST>(),
                pszConnection = IntPtr.Zero,
                dwOptionCount = (uint)options.Count,
                pOptions = optionsPtr,
            };
            listPtr = Marshal.AllocHGlobal((int)list.dwSize);
            Marshal.StructureToPtr(list, listPtr, false);
            if (!InternetSetOption(IntPtr.Zero, INTERNET_OPTION_PER_CONNECTION_OPTION, listPtr, (int)list.dwSize)) {
                if (!quiet) Log.Write($"could not change the system proxy (error {Marshal.GetLastWin32Error()})");
                return false;
            }
            // Tell running apps to pick up the change.
            InternetSetOption(IntPtr.Zero, INTERNET_OPTION_PROXY_SETTINGS_CHANGED, IntPtr.Zero, 0);
            InternetSetOption(IntPtr.Zero, INTERNET_OPTION_SETTINGS_CHANGED, IntPtr.Zero, 0);
            InternetSetOption(IntPtr.Zero, INTERNET_OPTION_REFRESH, IntPtr.Zero, 0);
            return true;
        } finally {
            foreach (var p in allocated) Marshal.FreeHGlobal(p);
            if (optionsPtr != IntPtr.Zero) Marshal.FreeHGlobal(optionsPtr);
            if (listPtr != IntPtr.Zero) Marshal.FreeHGlobal(listPtr);
        }
    }

    /// Reads the flags as the settings page shows them, or the plain flags where that isn't supported.
    static bool Read(out uint flags, out string? server, out string? bypass) =>
        Read(INTERNET_PER_CONN_FLAGS_UI, out flags, out server, out bypass, quiet: true)
        || Read(INTERNET_PER_CONN_FLAGS, out flags, out server, out bypass, quiet: false);

    static bool Read(uint flagsOption, out uint flags, out string? server, out string? bypass, bool quiet) {
        flags = 0;
        server = null;
        bypass = null;
        int size = Marshal.SizeOf<INTERNET_PER_CONN_OPTION>();
        IntPtr optionsPtr = Marshal.AllocHGlobal(size * 3);
        IntPtr listPtr = IntPtr.Zero;
        try {
            Marshal.StructureToPtr(new INTERNET_PER_CONN_OPTION { dwOption = flagsOption }, optionsPtr, false);
            Marshal.StructureToPtr(new INTERNET_PER_CONN_OPTION { dwOption = INTERNET_PER_CONN_PROXY_SERVER }, optionsPtr + size, false);
            Marshal.StructureToPtr(new INTERNET_PER_CONN_OPTION { dwOption = INTERNET_PER_CONN_PROXY_BYPASS }, optionsPtr + 2 * size, false);
            var list = new INTERNET_PER_CONN_OPTION_LIST {
                dwSize = (uint)Marshal.SizeOf<INTERNET_PER_CONN_OPTION_LIST>(),
                dwOptionCount = 3,
                pOptions = optionsPtr,
            };
            int length = (int)list.dwSize;
            listPtr = Marshal.AllocHGlobal(length);
            Marshal.StructureToPtr(list, listPtr, false);
            if (!InternetQueryOption(IntPtr.Zero, INTERNET_OPTION_PER_CONNECTION_OPTION, listPtr, ref length)) {
                if (!quiet) Log.Write($"could not read the system proxy (error {Marshal.GetLastWin32Error()})");
                return false;
            }
            var flagsResult = Marshal.PtrToStructure<INTERNET_PER_CONN_OPTION>(optionsPtr);
            var serverOption = Marshal.PtrToStructure<INTERNET_PER_CONN_OPTION>(optionsPtr + size);
            var bypassOption = Marshal.PtrToStructure<INTERNET_PER_CONN_OPTION>(optionsPtr + 2 * size);
            flags = (uint)(ulong)flagsResult.Value;
            // WinINet allocates returned strings with GlobalAlloc.
            if (serverOption.Value != IntPtr.Zero) {
                server = Marshal.PtrToStringUni(serverOption.Value);
                GlobalFree(serverOption.Value);
            }
            if (bypassOption.Value != IntPtr.Zero) {
                bypass = Marshal.PtrToStringUni(bypassOption.Value);
                GlobalFree(bypassOption.Value);
            }
            return true;
        } finally {
            Marshal.FreeHGlobal(optionsPtr);
            if (listPtr != IntPtr.Zero) Marshal.FreeHGlobal(listPtr);
        }
    }
}
