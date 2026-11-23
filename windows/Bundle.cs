using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Security.Cryptography;

namespace Contrail;

/// sslocal, v2ray-plugin, Xray, and the built-in rule lists travel inside Contrail.exe and are written to
/// %LOCALAPPDATA%\Contrail\bin at startup, so the app stays a single file.
static class Bundle {
    public static readonly string BinFolder = Path.Combine(Log.Folder, "bin");
    public static string SslocalPath => Path.Combine(BinFolder, "sslocal.exe");
    public static string PluginPath => Path.Combine(BinFolder, "v2ray-plugin.exe");
    public static string XrayPath => Path.Combine(BinFolder, "xray.exe");
    public static string AclFolder => Path.Combine(BinFolder, "acl");
    /// Xray's geoip.dat and geosite.dat.
    public static string GeoFolder => Path.Combine(BinFolder, "geo");

    public static string AppVersion => Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "?";
    /// The last part of the file version (<Version>.N), set by build.sh from the number of commits.
    public static string BuildNumber =>
        Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyFileVersionAttribute>()?.Version.Split('.').ElementAtOrDefault(3) ?? "?";
    public static readonly string ShadowsocksRustVersion = ReadText("version/shadowsocks-rust");
    public static readonly string V2rayPluginVersion = ReadText("version/v2ray-plugin");
    public static readonly string XrayVersion = ReadText("version/xray");

    static string ReadText(string name) {
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name);
        if (s == null) return "?";
        using var r = new StreamReader(s);
        return r.ReadToEnd().Trim();
    }

    /// Where a bundled resource is extracted to, or null for resources that stay inside the exe.
    static string? TargetFor(string name) =>
        name.StartsWith("bin/") ? Path.Combine(BinFolder, name[4..])
        : name.StartsWith("acl/") ? Path.Combine(AclFolder, name[4..])
        : name.StartsWith("geo/") ? Path.Combine(GeoFolder, name[4..])
        : null;

    /// Writes each bundled file whose copy on disk is missing or differs (after an app update). A stamp
    /// records which build last extracted them, so a normal launch only compares file sizes instead of
    /// reading and hashing all of them.
    public static void Extract() {
        var asm = Assembly.GetExecutingAssembly();
        string stampPath = Path.Combine(BinFolder, ".extracted");
        string stamp = asm.ManifestModule.ModuleVersionId.ToString();
        var targets = asm.GetManifestResourceNames()
            .Select(name => (name, target: TargetFor(name)))
            .Where(t => t.target != null).ToArray();
        try {
            if (File.Exists(stampPath) && File.ReadAllText(stampPath).Trim() == stamp &&
                targets.All(t => {
                    using var s = asm.GetManifestResourceStream(t.name)!;
                    return File.Exists(t.target) && new FileInfo(t.target!).Length == s.Length;
                }))
                return;
        } catch (Exception e) {
            Log.Write($"could not check the extracted files: {e.Message}");
        }

        bool allOk = true;
        foreach (var name in asm.GetManifestResourceNames()) {
            string? target = TargetFor(name);
            if (target == null) continue;
            try {
                using var stream = asm.GetManifestResourceStream(name)!;
                using var buffer = new MemoryStream();
                stream.CopyTo(buffer);
                byte[] bytes = buffer.ToArray();
                if (File.Exists(target) && new FileInfo(target).Length == bytes.Length &&
                    SHA256.HashData(File.ReadAllBytes(target)).AsSpan().SequenceEqual(SHA256.HashData(bytes)))
                    continue;
                Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                string tmp = target + ".tmp";
                File.WriteAllBytes(tmp, bytes);
                File.Move(tmp, target, true);
                Log.Write($"extracted {name}");
            } catch (Exception e) {
                // Most likely the file is in use by a copy that couldn't be stopped; the old one is used.
                Log.Write($"could not extract {name}: {e.Message}");
                allOk = false;
            }
        }
        if (allOk) {
            try { Directory.CreateDirectory(BinFolder); File.WriteAllText(stampPath, stamp); } catch { }
        }
    }

    /// Ends v2ray-plugin processes started from our bin folder that outlived their sslocal.
    public static void KillStrayPlugins() => KillStray("v2ray-plugin", PluginPath);

    /// Ends sslocal, v2ray-plugin, and Xray processes started from our bin folder (used at launch, after a
    /// crash of an earlier copy).
    public static void KillStrayEngines() {
        KillStray("sslocal", SslocalPath);
        KillStray("xray", XrayPath);
        KillStrayPlugins();
    }

    static void KillStray(string processName, string path) {
        foreach (var p in Process.GetProcessesByName(processName)) {
            using (p) {
                try {
                    if (string.Equals(p.MainModule?.FileName, path, StringComparison.OrdinalIgnoreCase)) {
                        p.Kill();
                        Log.Write($"ended a leftover {processName} (pid {p.Id})");
                    }
                } catch { }
            }
        }
    }
}
