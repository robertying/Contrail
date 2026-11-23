using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32;

namespace Contrail;

/// How traffic is split between the proxy and a direct connection. For Shadowsocks servers each maps to
/// one sslocal rule list (ACL); for VLESS servers, to Xray routing rules (see XrayConfig).
enum Routing { BypassChina, GfwList, Global }

/// Which engine runs a server: sslocal (with v2ray-plugin) or Xray.
public enum Protocol { Shadowsocks, Vless }

static class RoutingInfo {
    public static readonly Routing[] All = { Routing.BypassChina, Routing.GfwList, Routing.Global };

    public static string Label(Routing r) => r switch {
        Routing.GfwList => "GFW List Only",
        Routing.Global => "Global",
        _ => "Bypass China",
    };

    public static string AclName(Routing r) => r switch {
        Routing.GfwList => "gfwlist",
        Routing.Global => "lanlist",
        _ => "chinalist",
    };
}

/// A server. Its secret (the Shadowsocks password or the VLESS UUID) isn't stored here but in Windows
/// Credential Manager (see Credentials). Public so the Settings window's list can bind to it.
public sealed class Server {
    public Guid Id { get; set; } = Guid.NewGuid();
    /// Absent in older settings files, which then read as Shadowsocks.
    public Protocol Protocol { get; set; } = Protocol.Shadowsocks;
    public string Name { get; set; } = "";
    public string Host { get; set; } = "";
    public int Port { get; set; } = 443;

    // Shadowsocks
    public string Method { get; set; } = DefaultMethod;
    public bool PluginEnabled { get; set; } = true;
    public string PluginOptions { get; set; } = "";

    // VLESS with REALITY
    public string Flow { get; set; } = DefaultFlow;
    public string Sni { get; set; } = "";
    public string Fingerprint { get; set; } = DefaultFingerprint;
    public string PublicKey { get; set; } = "";
    public string ShortId { get; set; } = "";
    public string SpiderX { get; set; } = "";

    public const string DefaultMethod = "aes-128-gcm";
    public static readonly string[] Methods = {
        "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305",
        "aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "none",
    };
    public const string DefaultFlow = "xtls-rprx-vision";
    /// "" is shown as None.
    public static readonly string[] Flows = { "xtls-rprx-vision", "" };
    public const string DefaultFingerprint = "chrome";
    public static readonly string[] Fingerprints = { "chrome", "firefox", "safari", "ios", "android", "edge", "randomized" };

    [JsonIgnore] public bool IsVless => Protocol == Protocol.Vless;
    [JsonIgnore] public string HostPort => $"{(Host.Contains(':') ? $"[{Host}]" : Host)}:{Port}";
    [JsonIgnore] public string DisplayName => string.IsNullOrWhiteSpace(Name) ? (Host.Length > 0 ? HostPort : "New Server") : Name.Trim();
    /// The second line in the server list.
    [JsonIgnore] public string Detail => (IsVless ? "VLESS · " : "") + (Host.Length > 0 ? HostPort : "No Address");
    /// A VLESS server always needs its UUID; a Shadowsocks one a password unless its method has none.
    [JsonIgnore] public bool NeedsPassword => IsVless || Method is not ("none" or "plain");

    public Server Clone() => (Server)MemberwiseClone();
}

/// Stored as JSON in %LOCALAPPDATA%\Contrail\settings.json. Launch at Login lives in the registry instead,
/// so Windows' own Startup apps page can see and turn it off. Defaults and ranges match the macOS app.
sealed class Settings {
    public const int DefaultPort = 1080;

    public bool Enabled { get; set; }
    public List<Server> Servers { get; set; } = new();
    public Guid? SelectedServer { get; set; }
    public Routing Routing { get; set; } = Routing.BypassChina;
    public bool SystemProxy { get; set; } = true;
    public int LocalPort { get; set; } = DefaultPort;
    public bool AllowLan { get; set; }
    public bool AutoUpdateRules { get; set; } = true;
    public DateTime? RulesUpdated { get; set; }   // UTC

    [JsonIgnore] public Server? Selected => Servers.FirstOrDefault(s => s.Id == SelectedServer);

    static string FilePath => Path.Combine(Log.Folder, "settings.json");
    static readonly JsonSerializerOptions Json = new() {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },   // "bypassChina", as on the Mac
    };

    public static Settings Load() {
        Settings s;
        try { s = JsonSerializer.Deserialize<Settings>(File.ReadAllText(FilePath), Json) ?? new(); } catch (FileNotFoundException) { s = new(); } catch (DirectoryNotFoundException) { s = new(); } catch (Exception e) { Log.Write($"settings unreadable, using defaults: {e.Message}"); s = new(); }
        s.Clamp();
        return s;
    }

    public void Clamp() {
        LocalPort = Math.Clamp(LocalPort, 1024, 65535);
        Servers ??= new();
        foreach (var server in Servers) {
            server.Port = Math.Clamp(server.Port, 1, 65535);
            server.Name ??= "";
            server.Host ??= "";
            server.PluginOptions ??= "";
            // An unknown method is kept (the picker shows it), as on the Mac.
            if (string.IsNullOrWhiteSpace(server.Method)) server.Method = Server.DefaultMethod;
            if (!Enum.IsDefined(server.Protocol)) server.Protocol = Protocol.Shadowsocks;
            server.Flow ??= Server.DefaultFlow;
            server.Sni ??= "";
            server.PublicKey ??= "";
            server.ShortId ??= "";
            server.SpiderX ??= "";
            if (string.IsNullOrWhiteSpace(server.Fingerprint)) server.Fingerprint = Server.DefaultFingerprint;
        }
        if (SelectedServer is Guid id && Servers.All(s => s.Id != id)) SelectedServer = null;
    }

    /// Writes a temporary file and swaps it in, so a crash or power loss mid-save leaves the old settings.
    public void Save() {
        var tmp = FilePath + ".tmp";
        try {
            Directory.CreateDirectory(Log.Folder);
            using (var f = new FileStream(tmp, FileMode.Create, FileAccess.Write)) {
                f.Write(JsonSerializer.SerializeToUtf8Bytes(this, Json));
                f.Flush(true);
            }
            File.Move(tmp, FilePath, true);
        } catch (Exception e) { Log.Write($"could not save settings: {e.Message}"); }
    }

    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    /// Where Task Manager's Startup apps page records an entry it turned off; it leaves the Run value in place.
    const string ApprovedKey = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
    const string RunValue = "Contrail";
    static string RunCommand => $"\"{Environment.ProcessPath}\" --startup";

    public static bool LaunchAtLogin {
        get {
            using var key = Registry.CurrentUser.OpenSubKey(RunKey);
            if (key?.GetValue(RunValue) is not string) return false;
            // The first byte is 02 for enabled and 03 for disabled; odd means disabled.
            using var approved = Registry.CurrentUser.OpenSubKey(ApprovedKey);
            return approved?.GetValue(RunValue) is not byte[] b || b.Length == 0 || (b[0] & 1) == 0;
        }
        set {
            using (var key = Registry.CurrentUser.CreateSubKey(RunKey)) {
                if (value) key.SetValue(RunValue, RunCommand);
                else key.DeleteValue(RunValue, false);
            }
            // Drop any "disabled" mark, so turning it on here isn't overridden by an old Task Manager choice.
            using var approved = Registry.CurrentUser.OpenSubKey(ApprovedKey, true);
            approved?.DeleteValue(RunValue, false);
        }
    }

    /// Keeps the login entry pointing at this copy if Contrail.exe was moved. Leaves it alone while it is
    /// off, including when it was turned off in Task Manager.
    public static void RefreshStartupPath() {
        if (!LaunchAtLogin) return;
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (key.GetValue(RunValue) as string != RunCommand) key.SetValue(RunValue, RunCommand);
    }
}
