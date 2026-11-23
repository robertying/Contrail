import Foundation

/// v2ray-plugin's client settings, split out of its SIP003 options string ("tls;host=…;path=…")
/// for the Settings form. The string stays what is saved, shared in links and passed to the plugin;
/// anything the form doesn't have a field for is kept in `other`, in its original order.
struct PluginOptions: Equatable {
    static let modes = ["websocket", "quic"]

    var mode = "websocket"
    var tls = false
    var host = ""
    var path = ""
    /// v2ray-plugin multiplexes connections unless told "mux=0".
    var mux = true
    var other = ""

    init(_ string: String) {
        var rest: [String] = []
        for item in string.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !item.isEmpty {
            let kv = item.split(separator: "=", maxSplits: 1).map(String.init)
            let key = kv[0].trimmingCharacters(in: .whitespaces)
            let value = kv.count > 1 ? kv[1].trimmingCharacters(in: .whitespaces) : ""
            switch key {
            case "tls" where kv.count == 1: tls = true
            case "host": host = value
            case "path": path = value
            case "mode" where !value.isEmpty: mode = value.lowercased()
            case "mux" where value == "0": mux = false
            case "mux" where value == "1": mux = true
            default: rest.append(item)
            }
        }
        other = rest.joined(separator: ";")
    }

    var string: String {
        var items: [String] = []
        if mode != "websocket" { items.append("mode=\(mode)") }
        // QUIC always uses TLS.
        if tls || mode == "quic" { items.append("tls") }
        let host = host.trimmingCharacters(in: .whitespaces)
        if !host.isEmpty { items.append("host=\(host)") }
        let path = path.trimmingCharacters(in: .whitespaces)
        if !path.isEmpty { items.append("path=\(path)") }
        if !mux { items.append("mux=0") }
        // A mux count such as "mux=4" stays in other, unless multiplexing is turned off.
        items += other.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && (mux || !$0.hasPrefix("mux=")) }
        return items.joined(separator: ";")
    }

    static func title(_ mode: String) -> String {
        switch mode {
        case "websocket": "WebSocket"
        case "quic": "QUIC"
        default: mode
        }
    }
}
