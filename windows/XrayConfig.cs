using System.Text.Json;
using System.Text.Json.Nodes;

namespace Contrail;

/// The Xray configuration for a VLESS server: a local mixed (SOCKS5 + HTTP) inbound, the VLESS-REALITY
/// outbound, and routing for the chosen mode using Xray's geoip.dat and geosite.dat. It is handed to
/// Xray on standard input, so the UUID is never written to disk.
static class XrayConfig {
    public static string Build(Server s, string uuid, string bind, int localPort, Routing routing) {
        var reality = new JsonObject {
            ["serverName"] = s.Sni.Trim(),
            ["fingerprint"] = string.IsNullOrWhiteSpace(s.Fingerprint) ? Server.DefaultFingerprint : s.Fingerprint.Trim(),
            ["publicKey"] = s.PublicKey.Trim(),
            ["shortId"] = s.ShortId.Trim(),
        };
        if (s.SpiderX.Trim().Length > 0) reality["spiderX"] = s.SpiderX.Trim();

        var config = new JsonObject {
            ["log"] = new JsonObject { ["loglevel"] = "warning", ["access"] = "none" },
            ["inbounds"] = new JsonArray(new JsonObject {
                ["tag"] = "local",
                ["listen"] = bind,
                ["port"] = localPort,
                ["protocol"] = "mixed",
                ["settings"] = new JsonObject { ["udp"] = true },
                ["sniffing"] = new JsonObject {
                    ["enabled"] = true,
                    ["destOverride"] = new JsonArray("http", "tls", "quic"),
                    ["routeOnly"] = true,
                },
            }),
            ["outbounds"] = new JsonArray(
                new JsonObject {
                    ["tag"] = "proxy",
                    ["protocol"] = "vless",
                    ["settings"] = new JsonObject {
                        ["vnext"] = new JsonArray(new JsonObject {
                            ["address"] = s.Host.Trim(),   // IPv6 without brackets
                            ["port"] = s.Port,
                            ["users"] = new JsonArray(new JsonObject {
                                ["id"] = uuid,
                                ["encryption"] = "none",
                                ["flow"] = s.Flow.Trim(),
                            }),
                        }),
                    },
                    ["streamSettings"] = new JsonObject {
                        ["network"] = "raw",
                        ["security"] = "reality",
                        ["realitySettings"] = reality,
                    },
                },
                new JsonObject { ["tag"] = "direct", ["protocol"] = "freedom" },
                new JsonObject { ["tag"] = "block", ["protocol"] = "blackhole" }),
            ["routing"] = Routing(routing),
        };
        return config.ToJsonString(new JsonSerializerOptions { WriteIndented = false });
    }

    static JsonObject Rule(string key, string value, string outbound) =>
        new() { ["type"] = "field", [key] = new JsonArray(value), ["outboundTag"] = outbound };

    static JsonObject Routing(Routing routing) {
        // Local network addresses never go through the server.
        var rules = new JsonArray(
            Rule("ip", "geoip:private", "direct"),
            Rule("domain", "geosite:private", "direct"));
        string strategy = "IPIfNonMatch";
        switch (routing) {
            case Contrail.Routing.BypassChina:
                rules.Add(Rule("domain", "geosite:cn", "direct"));
                rules.Add(Rule("ip", "geoip:cn", "direct"));
                break;
            case Contrail.Routing.GfwList:
                rules.Add(Rule("domain", "geosite:gfw", "proxy"));
                rules.Add(Rule("ip", "geoip:telegram", "proxy"));
                rules.Add(new JsonObject { ["type"] = "field", ["network"] = "tcp,udp", ["outboundTag"] = "direct" });
                break;
            default:
                strategy = "AsIs";
                break;
        }
        return new JsonObject { ["domainStrategy"] = strategy, ["rules"] = rules };
    }
}
