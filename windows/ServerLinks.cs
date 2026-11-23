using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace Contrail;

/// Share links for servers:
///   ss://      SIP002 (plus the older all-base64 form), with v2ray-plugin or no plugin
///   vless://   VLESS with REALITY over TCP
static class ServerLinks {
    /// A server from a link, with its secret (the Shadowsocks password or the VLESS UUID).
    public sealed record Parsed(Server Server, string Secret);

    /// Why links were skipped: unsupported plugins (e.g. "obfs-local") and unsupported VLESS settings
    /// (e.g. "security=tls", "type=ws"). Links that can't be read at all are only counted.
    public sealed class Skipped {
        public readonly SortedSet<string> Plugins = new(StringComparer.Ordinal);
        public readonly SortedSet<string> VlessSettings = new(StringComparer.Ordinal);
        public readonly SortedSet<string> Methods = new(StringComparer.Ordinal);
        public int Invalid;
    }

    public enum Outcome { Ok, Invalid, Unsupported, UnsupportedMethod }

    /// Every ss:// and vless:// link in the text.
    public static List<Parsed> ParseAll(string text, out Skipped skipped) {
        var result = new List<Parsed>();
        skipped = new Skipped();
        // The lookbehind keeps the ss:// inside vless:// from matching on its own.
        foreach (Match m in Regex.Matches(text, @"(?<![a-z0-9])(?:ss|vless)://[^\s""'<>]+", RegexOptions.IgnoreCase)) {
            bool vless = m.Value.StartsWith("vless://", StringComparison.OrdinalIgnoreCase);
            var outcome = vless ? TryParseVless(m.Value, out var parsed, out string? reason)
                                : TryParseSs(m.Value, out parsed, out reason);
            switch (outcome) {
                case Outcome.Ok: result.Add(parsed!); break;
                case Outcome.Unsupported: (vless ? skipped.VlessSettings : skipped.Plugins).Add(reason!); break;
                case Outcome.UnsupportedMethod: skipped.Methods.Add(reason!); break;
                default: skipped.Invalid++; break;
            }
        }
        return result;
    }

    public static string Make(Server server, string secret) => server.IsVless ? MakeVless(server, secret) : MakeSs(server, secret);

    /// Whether two servers are the same, apart from their names.
    public static bool SameServer(Server a, string aSecret, Server b, string bSecret) {
        if (a.Protocol != b.Protocol || !string.Equals(a.Host, b.Host, StringComparison.OrdinalIgnoreCase) ||
            a.Port != b.Port || aSecret != bSecret)
            return false;
        if (a.IsVless)
            return a.Sni.Trim() == b.Sni.Trim() && a.PublicKey.Trim() == b.PublicKey.Trim() &&
                   a.ShortId.Trim() == b.ShortId.Trim() && a.Flow.Trim() == b.Flow.Trim();
        return a.Method == b.Method && a.PluginEnabled == b.PluginEnabled &&
               (!a.PluginEnabled || a.PluginOptions.Trim() == b.PluginOptions.Trim());
    }

    // MARK: ss://

    public static Outcome TryParseSs(string link, out Parsed? parsed, out string? unsupported) {
        parsed = null;
        unsupported = null;
        try {
            if (!link.StartsWith("ss://", StringComparison.OrdinalIgnoreCase)) return Outcome.Invalid;
            string rest = link[5..];
            string name = TakeFragment(ref rest);
            string query = TakeQuery(ref rest);

            string method, password, hostPort;
            int at = rest.LastIndexOf('@');
            if (at >= 0) {
                // SIP002: userinfo@host:port[/]
                string userinfo = Uri.UnescapeDataString(rest[..at]);
                hostPort = rest[(at + 1)..];
                if (!userinfo.Contains(':')) {
                    // base64url(method:password); SIP022 (2022-*) methods may use plain percent-encoding instead.
                    userinfo = DecodeBase64(userinfo) ?? "";
                }
                int colon = userinfo.IndexOf(':');
                if (colon <= 0) return Outcome.Invalid;
                method = userinfo[..colon];
                password = userinfo[(colon + 1)..];
            } else {
                // Legacy: base64(method:password@host:port)
                string? decoded = DecodeBase64(Uri.UnescapeDataString(rest.TrimEnd('/')));
                if (decoded == null) return Outcome.Invalid;
                int dat = decoded.LastIndexOf('@');
                int colon = decoded.IndexOf(':');
                if (dat < 0 || colon <= 0 || colon > dat) return Outcome.Invalid;
                method = decoded[..colon];
                password = decoded[(colon + 1)..dat];
                hostPort = decoded[(dat + 1)..];
            }

            if (!SplitHostPort(hostPort, out string host, out int port)) return Outcome.Invalid;

            method = method.Trim().ToLowerInvariant();
            if (method == "plain") method = "none";   // another name for no encryption
            if (!Server.Methods.Contains(method)) { unsupported = method; return Outcome.UnsupportedMethod; }

            bool pluginEnabled = false;
            string pluginOptions = "";
            // A "+" in ss:// query values means a space (form encoding), as on the Mac.
            var q = Query(query, plusAsSpace: true);
            if (q.TryGetValue("plugin", out string? plugin) && plugin.Trim().Length > 0) {
                plugin = plugin.Trim();
                int semi = plugin.IndexOf(';');
                string pluginName = (semi >= 0 ? plugin[..semi] : plugin).Trim();
                if (pluginName != "none") {
                    if (pluginName != "v2ray-plugin") { unsupported = pluginName; return Outcome.Unsupported; }
                    pluginEnabled = true;
                    pluginOptions = semi >= 0 ? plugin[(semi + 1)..].Trim() : "";
                }
            } else if (q.TryGetValue("v2ray-plugin", out string? json)) {
                // Shadowrocket's form: base64 JSON like {"mode":"websocket","host":"…","path":"/…","tls":true,"mux":true}.
                if (ShadowrocketPluginOptions(json) is not string options) return Outcome.Invalid;
                pluginEnabled = true;
                pluginOptions = options;
            } else if (q.TryGetValue("obfs", out string? obfs) && obfs is not ("" or "none")) {
                // Shadowrocket's form for simple-obfs, which isn't included.
                unsupported = "obfs-local";
                return Outcome.Unsupported;
            }

            parsed = new Parsed(new Server {
                Protocol = Protocol.Shadowsocks,
                Name = name,
                Host = host,
                Port = port,
                Method = method,
                PluginEnabled = pluginEnabled,
                PluginOptions = pluginOptions,
            }, password);
            return Outcome.Ok;
        } catch (Exception e) when (e is FormatException or UriFormatException or ArgumentException) {
            return Outcome.Invalid;
        }
    }

    static string MakeSs(Server server, string password) {
        string userinfo = server.Method.StartsWith("2022-")
            ? Uri.EscapeDataString(server.Method) + ":" + Uri.EscapeDataString(password)
            : Convert.ToBase64String(Encoding.UTF8.GetBytes($"{server.Method}:{password}"))
                .TrimEnd('=').Replace('+', '-').Replace('/', '_');
        var sb = new StringBuilder("ss://").Append(userinfo).Append('@').Append(server.HostPort);
        if (server.PluginEnabled) {
            string plugin = "v2ray-plugin" + (server.PluginOptions.Trim().Length > 0 ? ";" + server.PluginOptions.Trim() : "");
            sb.Append("/?plugin=").Append(Uri.EscapeDataString(plugin));
        }
        AppendName(sb, server);
        return sb.ToString();
    }

    // MARK: vless://

    /// vless://UUID@HOST:PORT?encryption=none&security=reality&type=tcp&flow=…&sni=…&fp=…&pbk=…&sid=…&spx=…#NAME
    public static Outcome TryParseVless(string link, out Parsed? parsed, out string? unsupported) {
        parsed = null;
        unsupported = null;
        try {
            if (!link.StartsWith("vless://", StringComparison.OrdinalIgnoreCase)) return Outcome.Invalid;
            string rest = link[8..];
            string name = TakeFragment(ref rest);
            var q = Query(TakeQuery(ref rest));

            // Shadowrocket's form: vless://base64(method:uuid@host:port)?remarks=…&tls=1&peer=…&xtls=2&pbk=…&sid=…&fingerprint=…
            // Translate it to the standard keys, then parse both the same way.
            if (!rest.Contains('@')) {
                string? decoded = DecodeBase64(Uri.UnescapeDataString(rest));
                int colon = decoded?.IndexOf(':') ?? -1;
                if (decoded == null || colon < 0) return Outcome.Invalid;
                rest = decoded[(colon + 1)..];
                if (name.Length == 0 && q.TryGetValue("remarks", out string? remarks)) name = remarks.Trim();
                if (!q.ContainsKey("security"))
                    q["security"] = q.TryGetValue("pbk", out string? key) && key.Length > 0 ? "reality"
                                  : q.TryGetValue("tls", out string? tls) && tls == "1" ? "tls" : "none";
                if (!q.ContainsKey("type")) {
                    string obfs = q.TryGetValue("obfs", out string? o) ? o : "none";
                    q["type"] = obfs is "" or "none" ? "tcp" : obfs == "websocket" ? "ws" : obfs;
                }
                if (!q.ContainsKey("flow")) {
                    string xtls = q.TryGetValue("xtls", out string? x) ? x : "";
                    if (xtls is not ("" or "0" or "2")) { unsupported = $"xtls={xtls}"; return Outcome.Unsupported; }
                    q["flow"] = xtls == "2" ? "xtls-rprx-vision" : "";
                }
            }
            // Other apps' names for the server name and fingerprint.
            if (!q.ContainsKey("sni") && q.TryGetValue("peer", out string? peer)) q["sni"] = peer;
            if (!q.ContainsKey("fp") && q.TryGetValue("fingerprint", out string? fingerprint)) q["fp"] = fingerprint;

            int at = rest.LastIndexOf('@');
            if (at <= 0) return Outcome.Invalid;
            string uuid = Uri.UnescapeDataString(rest[..at]).Trim();
            if (uuid.Length == 0 || !SplitHostPort(rest[(at + 1)..], out string host, out int port)) return Outcome.Invalid;

            string Get(string key) => q.TryGetValue(key, out string? v) ? v.Trim() : "";
            string security = Get("security").ToLowerInvariant(), type = Get("type").ToLowerInvariant();
            string encryption = Get("encryption").ToLowerInvariant(), headerType = Get("headerType").ToLowerInvariant();
            // Only VLESS with REALITY over plain TCP ("raw") is supported.
            if (security != "reality") { unsupported = $"security={(security.Length > 0 ? security : "none")}"; return Outcome.Unsupported; }
            if (type is not ("" or "tcp" or "raw")) { unsupported = $"type={type}"; return Outcome.Unsupported; }
            if (encryption is not ("" or "none")) { unsupported = $"encryption={encryption}"; return Outcome.Unsupported; }
            if (headerType is not ("" or "none")) { unsupported = $"headerType={headerType}"; return Outcome.Unsupported; }

            string sni = Get("sni"), pbk = Get("pbk");
            if (sni.Length == 0 || pbk.Length == 0) return Outcome.Invalid;
            string fp = Get("fp").ToLowerInvariant();

            parsed = new Parsed(new Server {
                Protocol = Protocol.Vless,
                Name = name,
                Host = host,
                Port = port,
                Flow = Get("flow"),
                Sni = sni,
                Fingerprint = fp.Length > 0 ? fp : Server.DefaultFingerprint,
                PublicKey = pbk,
                ShortId = Get("sid"),
                SpiderX = Get("spx"),
            }, uuid);
            return Outcome.Ok;
        } catch (Exception e) when (e is FormatException or UriFormatException or ArgumentException) {
            return Outcome.Invalid;
        }
    }

    static string MakeVless(Server server, string uuid) {
        var sb = new StringBuilder("vless://").Append(Uri.EscapeDataString(uuid.Trim())).Append('@').Append(server.HostPort);
        var query = new List<(string, string)> { ("encryption", "none"), ("security", "reality"), ("type", "tcp") };
        if (server.Flow.Trim().Length > 0) query.Add(("flow", server.Flow.Trim()));
        query.Add(("sni", server.Sni.Trim()));
        query.Add(("fp", string.IsNullOrWhiteSpace(server.Fingerprint) ? Server.DefaultFingerprint : server.Fingerprint.Trim()));
        query.Add(("pbk", server.PublicKey.Trim()));
        if (server.ShortId.Trim().Length > 0) query.Add(("sid", server.ShortId.Trim()));
        if (server.SpiderX.Trim().Length > 0) query.Add(("spx", server.SpiderX.Trim()));
        sb.Append('?').Append(string.Join("&", query.Select(kv => kv.Item1 + "=" + Uri.EscapeDataString(kv.Item2))));
        AppendName(sb, server);
        return sb.ToString();
    }

    // MARK: Shared

    static void AppendName(StringBuilder sb, Server server) {
        if (!string.IsNullOrWhiteSpace(server.Name)) sb.Append('#').Append(Uri.EscapeDataString(server.Name.Trim()));
    }

    /// Removes and returns the percent-decoded #fragment (the server's name).
    static string TakeFragment(ref string rest) {
        int hash = rest.IndexOf('#');
        if (hash < 0) return "";
        string name = Uri.UnescapeDataString(rest[(hash + 1)..]).Trim();
        rest = rest[..hash];
        return name;
    }

    /// Removes and returns the raw ?query, and any trailing slash before it.
    static string TakeQuery(ref string rest) {
        string query = "";
        int q = rest.IndexOf('?');
        if (q >= 0) {
            query = rest[(q + 1)..];
            rest = rest[..q];
        }
        rest = rest.TrimEnd('/');
        return query;
    }

    /// Query parameters, percent-decoded; the first of a repeated key wins.
    static Dictionary<string, string> Query(string query, bool plusAsSpace = false) {
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var pair in query.Split('&', StringSplitOptions.RemoveEmptyEntries)) {
            int eq = pair.IndexOf('=');
            string key = Uri.UnescapeDataString(eq < 0 ? pair : pair[..eq]);
            string raw = eq < 0 ? "" : pair[(eq + 1)..];
            string value = Uri.UnescapeDataString(plusAsSpace ? raw.Replace("+", "%20") : raw);
            result.TryAdd(key, value);
        }
        return result;
    }

    static bool SplitHostPort(string s, out string host, out int port) {
        host = "";
        port = 0;
        int slash = s.IndexOf('/');
        if (slash >= 0) s = s[..slash];
        string portText;
        if (s.StartsWith('[')) {
            int close = s.IndexOf(']');
            if (close < 0 || close + 1 >= s.Length || s[close + 1] != ':') return false;
            host = s[1..close];
            portText = s[(close + 2)..];
        } else {
            int colon = s.LastIndexOf(':');
            if (colon <= 0) return false;
            host = s[..colon];
            portText = s[(colon + 1)..];
        }
        host = Uri.UnescapeDataString(host).Trim();
        return host.Length > 0 && int.TryParse(portText, out port) && port is > 0 and <= 65535;
    }

    /// Turns Shadowrocket's base64 JSON v2ray-plugin settings into SIP003 options ("tls;host=…;path=…").
    static string? ShadowrocketPluginOptions(string value) {
        if (DecodeBase64(value) is not string json) return null;
        try {
            using var doc = System.Text.Json.JsonDocument.Parse(json);
            var o = doc.RootElement;
            if (o.ValueKind != System.Text.Json.JsonValueKind.Object) return null;
            string Text(string key) => o.TryGetProperty(key, out var v) && v.ValueKind == System.Text.Json.JsonValueKind.String ? v.GetString()!.Trim() : "";
            bool? Flag(string key) {
                if (!o.TryGetProperty(key, out var v)) return null;
                return v.ValueKind switch {
                    System.Text.Json.JsonValueKind.True => true,
                    System.Text.Json.JsonValueKind.False => false,
                    System.Text.Json.JsonValueKind.Number => v.GetDouble() != 0,
                    System.Text.Json.JsonValueKind.String => v.GetString() is "1" or "true" or "True",
                    _ => null,
                };
            }
            var options = new List<string>();
            string mode = Text("mode").ToLowerInvariant();
            if (mode.Length > 0 && mode != "websocket") options.Add($"mode={mode}");
            if (Flag("tls") == true) options.Add("tls");
            if (Text("host") is { Length: > 0 } host) options.Add($"host={host}");
            if (Text("path") is { Length: > 0 } path && path != "/") options.Add($"path={path}");
            // v2ray-plugin multiplexes by default; Shadowrocket's "mux": false turns it off.
            if (Flag("mux") == false) options.Add("mux=0");
            return string.Join(';', options);
        } catch (System.Text.Json.JsonException) {
            return null;
        }
    }

    /// Standard or URL-safe base64, with or without padding. Null if it isn't valid base64 text.
    static string? DecodeBase64(string s) {
        s = s.Trim().Replace('-', '+').Replace('_', '/');
        s = s.TrimEnd('=');
        s += new string('=', (4 - s.Length % 4) % 4);
        try {
            return new UTF8Encoding(false, true).GetString(Convert.FromBase64String(s));
        } catch (Exception e) when (e is FormatException or DecoderFallbackException or ArgumentException) {
            return null;
        }
    }
}
