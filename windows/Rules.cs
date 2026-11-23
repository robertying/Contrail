using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Threading.Tasks;

namespace Contrail;

/// The data that decides which connections go through the proxy: sslocal's rule lists (ACL files) for
/// Shadowsocks servers, and Xray's geoip.dat and geosite.dat for VLESS servers. Downloaded copies in
/// %LOCALAPPDATA%\Contrail\acl and \geo take precedence over the ones built into the app.
static class Rules {
    public static readonly string UpdatedFolder = Path.Combine(Log.Folder, "acl");
    public static readonly string UpdatedGeoFolder = Path.Combine(Log.Folder, "geo");
    static readonly string[] Names = { "chinalist", "gfwlist", "lanlist" };
    /// jsDelivr and its Fastly and G-Core mirrors first (they are often reachable where GitHub isn't), then GitHub.
    static readonly string[] JsDelivrHosts = { "cdn.jsdelivr.net", "fastly.jsdelivr.net", "gcore.jsdelivr.net" };
    static readonly string[] Sources = JsDelivrHosts.Select(h => $"https://{h}/gh/robertying/shadowsocks-acl@main/")
        .Append("https://raw.githubusercontent.com/robertying/shadowsocks-acl/main/").ToArray();
    static readonly string[] GeoFiles = { "geoip.dat", "geosite.dat" };
    /// Each published with a <file>.sha256sum next to it.
    static readonly string[] GeoSources = JsDelivrHosts.Select(h => $"https://{h}/gh/Loyalsoldier/v2ray-rules-dat@release/")
        .Append("https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/").ToArray();
    /// Ignores the system proxy settings.
    static readonly HttpClient Direct = new(new HttpClientHandler { UseProxy = false }) { Timeout = TimeSpan.FromMinutes(3) };

    /// A way to reach the sources: through Contrail's own local port, or direct.
    sealed record Route(string Name, HttpClient Http);

    /// Set by the caller for the whole update, including any wait before the downloads start.
    public static bool Updating { get; set; }
    public static bool Failed { get; private set; }

    public static string AclPath(Routing routing) {
        string file = RoutingInfo.AclName(routing) + ".acl";
        string updated = Path.Combine(UpdatedFolder, file);
        return File.Exists(updated) ? updated : Path.Combine(Bundle.AclFolder, file);
    }

    /// Where Xray finds geoip.dat and geosite.dat: the downloaded copies when both are there.
    public static string GeoFolder() =>
        GeoFiles.All(f => File.Exists(Path.Combine(UpdatedGeoFolder, f))) ? UpdatedGeoFolder : Bundle.GeoFolder;

    /// The rule lists' state, with `updated` describing the local date of the last update. Callers use
    /// standard date formats ("d", "g"), so the whole date follows the region setting; a custom pattern
    /// would put localized month names in English order.
    public static string Status(Settings settings, Func<DateTime, string> updated) =>
        Updating ? "Updating…"
        : Failed ? "Update Failed"
        : settings.RulesUpdated is DateTime t ? updated(t.ToLocalTime())
        : "Built-In Lists";

    public static bool Due(Settings settings) =>
        settings.AutoUpdateRules && (settings.RulesUpdated is not DateTime t || DateTime.UtcNow - t > TimeSpan.FromDays(7));

    public sealed class UpdateResult {
        /// ACL names (e.g. "chinalist") whose content changed.
        public HashSet<string> ChangedLists = new();
        public bool GeoChanged;
        public bool Failed;
    }

    /// Updates the rule lists and the geo data independently, writing only files whose content changed; what
    /// downloads correctly is installed even if the other part fails. With `proxyPort` (Contrail is running),
    /// downloads go through Contrail's own local port first, then direct.
    public static async Task<UpdateResult> Update(Settings settings, int? proxyPort) {
        using var proxied = proxyPort is int port
            ? new HttpClient(new HttpClientHandler { Proxy = new WebProxy($"http://127.0.0.1:{port}"), UseProxy = true }) {
                Timeout = TimeSpan.FromMinutes(3)
            }
            : null;
        var routes = new List<Route>();
        if (proxied != null) routes.Add(new Route("through Contrail", proxied));
        routes.Add(new Route("direct", Direct));
        var result = new UpdateResult();
        var acl = UpdateAcl(routes);
        var geo = UpdateGeo(routes);
        var changedLists = await acl;
        bool? geoChanged = await geo;
        if (changedLists != null) result.ChangedLists = changedLists; else result.Failed = true;
        if (geoChanged != null) result.GeoChanged = geoChanged.Value; else result.Failed = true;
        Failed = result.Failed;
        if (!result.Failed) {
            settings.RulesUpdated = DateTime.UtcNow;
            settings.Save();
        }
        return result;
    }

    /// Replaces the lists only if every download looks like a rule list, and only those that changed.
    /// Returns the names that changed, or null if the update failed.
    static async Task<HashSet<string>?> UpdateAcl(List<Route> routes) {
        try {
            var texts = await Task.WhenAll(Names.Select(n => DownloadAcl(n, routes)));
            Directory.CreateDirectory(UpdatedFolder);
            var changed = new HashSet<string>();
            for (int i = 0; i < Names.Length; i++) {
                string path = Path.Combine(UpdatedFolder, Names[i] + ".acl");
                string inUse = File.Exists(path) ? path : Path.Combine(Bundle.AclFolder, Names[i] + ".acl");
                if (File.Exists(inUse) && await File.ReadAllTextAsync(inUse) == texts[i]) continue;
                await File.WriteAllTextAsync(path + ".tmp", texts[i]);
                File.Move(path + ".tmp", path, true);
                changed.Add(Names[i]);
            }
            Log.Write(changed.Count == 0 ? "rule lists unchanged" : $"rule lists updated: {string.Join(", ", changed.Order())}");
            return changed;
        } catch (Exception e) {
            Log.Write($"rule list update failed: {e.Message}");
            return null;
        }
    }

    static async Task<string> DownloadAcl(string name, List<Route> routes) {
        Exception? last = null;
        foreach (var route in routes)
            foreach (var source in Sources) {
                try {
                    string text = await route.Http.GetStringAsync(source + name + ".acl");
                    if (text.Split('\n').Any(l => l.StartsWith('['))) return text;
                    last = new InvalidDataException($"{name}.acl from {new Uri(source).Host} is not a rule list");
                } catch (Exception e) when (e is HttpRequestException or TaskCanceledException) {
                    last = e;
                }
                Log.Write($"{name}.acl from {new Uri(source).Host} ({route.Name}) failed: {last.Message}");
            }
        throw last ?? new InvalidOperationException("no source");
    }

    /// Replaces the files only when each SHA-256 matches the published sum, and only if they changed.
    /// Returns whether they changed, or null if the update failed.
    static async Task<bool?> UpdateGeo(List<Route> routes) {
        try {
            var files = await Task.WhenAll(GeoFiles.Select(f => DownloadGeo(f, routes)));
            string inUse = GeoFolder();
            bool same = true;
            for (int i = 0; i < GeoFiles.Length && same; i++) {
                string current = Path.Combine(inUse, GeoFiles[i]);
                same = File.Exists(current) && (await File.ReadAllBytesAsync(current)).AsSpan().SequenceEqual(files[i]);
            }
            if (same) { Log.Write("geo data unchanged"); return false; }
            Directory.CreateDirectory(UpdatedGeoFolder);
            for (int i = 0; i < GeoFiles.Length; i++) {
                string path = Path.Combine(UpdatedGeoFolder, GeoFiles[i]);
                await File.WriteAllBytesAsync(path + ".tmp", files[i]);
                File.Move(path + ".tmp", path, true);
            }
            Log.Write("geo data updated");
            return true;
        } catch (Exception e) {
            Log.Write($"geo data update failed: {e.Message}");
            return null;
        }
    }

    static async Task<byte[]> DownloadGeo(string file, List<Route> routes) {
        Exception? last = null;
        foreach (var route in routes)
            foreach (var source in GeoSources) {
                try {
                    string sumText = await route.Http.GetStringAsync(source + file + ".sha256sum");
                    string want = sumText.Trim().Split(' ', '\t')[0].ToLowerInvariant();
                    byte[] data = await route.Http.GetByteArrayAsync(source + file);
                    string got = Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();
                    if (want.Length == 64 && got == want) return data;
                    last = new InvalidDataException($"{file} from {new Uri(source).Host} doesn't match its SHA-256");
                } catch (Exception e) when (e is HttpRequestException or TaskCanceledException) {
                    last = e;
                }
                Log.Write($"{file} from {new Uri(source).Host} ({route.Name}) failed: {last.Message}");
            }
        throw last ?? new InvalidOperationException("no source");
    }
}
