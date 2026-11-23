using System.Collections.Generic;
using System.Linq;

namespace Contrail;

/// v2ray-plugin's client settings, split out of its SIP003 options string ("tls;host=…;path=…")
/// for the Settings form. The string stays what is saved, shared in links and passed to the plugin;
/// anything the form doesn't have a field for is kept in Other, in its original order.
sealed class PluginOptions {
    public static readonly string[] Modes = { "websocket", "quic" };

    public string Mode = "websocket";
    public bool Tls;
    public string Host = "";
    public string Path = "";
    /// v2ray-plugin multiplexes connections unless told "mux=0".
    public bool Mux = true;
    public string Other = "";

    public static PluginOptions Parse(string options) {
        var o = new PluginOptions();
        var rest = new List<string>();
        foreach (var raw in options.Split(';')) {
            string item = raw.Trim();
            if (item.Length == 0) continue;
            int eq = item.IndexOf('=');
            string key = (eq < 0 ? item : item[..eq]).Trim();
            string value = eq < 0 ? "" : item[(eq + 1)..].Trim();
            switch (key) {
                case "tls" when eq < 0: o.Tls = true; break;
                case "host": o.Host = value; break;
                case "path": o.Path = value; break;
                case "mode" when value.Length > 0: o.Mode = value.ToLowerInvariant(); break;
                case "mux" when value == "0": o.Mux = false; break;
                case "mux" when value == "1": o.Mux = true; break;
                default: rest.Add(item); break;
            }
        }
        o.Other = string.Join(';', rest);
        return o;
    }

    public override string ToString() {
        var items = new List<string>();
        if (Mode != "websocket") items.Add($"mode={Mode}");
        // QUIC always uses TLS.
        if (Tls || Mode == "quic") items.Add("tls");
        if (Host.Trim() is { Length: > 0 } host) items.Add($"host={host}");
        if (Path.Trim() is { Length: > 0 } path) items.Add($"path={path}");
        if (!Mux) items.Add("mux=0");
        // A mux count such as "mux=4" stays in Other, unless multiplexing is turned off.
        items.AddRange(Other.Split(';').Select(i => i.Trim()).Where(i => i.Length > 0 && (Mux || !i.StartsWith("mux="))));
        return string.Join(';', items);
    }

    public static string Title(string mode) => mode switch { "websocket" => "WebSocket", "quic" => "QUIC", _ => mode };
}
