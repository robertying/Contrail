import Foundation

/// Share links, the common way to pass a server around:
///   ss://base64url(method:password)@host:port/?plugin=v2ray-plugin%3Btls%3Bhost%3Dexample.com#Name   (SIP002)
///   vless://uuid@host:port?encryption=none&security=reality&type=tcp&flow=xtls-rprx-vision&sni=…&fp=chrome&pbk=…&sid=…#Name
/// For ss:// it also reads percent-encoded userinfo (used for 2022 ciphers) and the legacy
/// ss://base64(method:password@host:port)#Name form.
enum ServerLink {
    struct Imported {
        var server: Server
        /// The Shadowsocks password or the VLESS UUID.
        var password: String
    }

    enum Failure: Error {
        case invalid
        case unsupportedPlugin(String)
        case unsupportedMethod(String)
        /// A VLESS setting other than REALITY over TCP, e.g. "type=ws".
        case unsupportedVLESS(String)
    }

    /// Every ss:// and vless:// link in the text, plus how many were skipped and why.
    static func parseAll(_ text: String) -> (found: [Imported], skipped: [Failure]) {
        var found: [Imported] = []
        var skipped: [Failure] = []
        // Links can sit inside other text ("Server: vless://…"); the lookbehind keeps the ss:// in vless:// from matching.
        let pattern = #"(?i)(?<![a-z0-9])(?:ss|vless)://[^\s"'<>]+"#
        let regex = try! NSRegularExpression(pattern: pattern)
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let word = String(text[range])
            switch word.lowercased().hasPrefix("ss://") ? parse(word) : parseVLESS(word) {
            case .success(let s): found.append(s)
            case .failure(let f): skipped.append(f)
            }
        }
        return (found, skipped)
    }

    static func parse(_ link: String) -> Result<Imported, Failure> {
        var rest = Substring(link.dropFirst(5))
        var name = ""
        if let hash = rest.firstIndex(of: "#") {
            name = String(rest[rest.index(after: hash)...]).removingPercentEncoding ?? ""
            rest = rest[..<hash]
        }
        var query = ""
        if let q = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: q)...])
            rest = rest[..<q]
        }
        while rest.hasSuffix("/") { rest = rest.dropLast() }

        var userinfo: String
        var hostPort: Substring
        if let at = rest.lastIndex(of: "@") {
            let raw = String(rest[..<at])
            hostPort = rest[rest.index(after: at)...]
            // Base64 has no colon, so a colon means percent-encoded method:password.
            if let decoded = raw.removingPercentEncoding, decoded.contains(":") {
                userinfo = decoded
            } else if let decoded = base64(raw) {
                userinfo = decoded
            } else {
                return .failure(.invalid)
            }
        } else {
            // Legacy: everything before the fragment is base64(method:password@host:port).
            guard let decoded = base64(String(rest)), let at = decoded.lastIndex(of: "@") else {
                return .failure(.invalid)
            }
            userinfo = String(decoded[..<at])
            hostPort = decoded[decoded.index(after: at)...]
        }

        guard let colon = userinfo.firstIndex(of: ":") else { return .failure(.invalid) }
        var server = Server()
        server.method = userinfo[..<colon].lowercased()
        if server.method == "plain" { server.method = "none" }  // another name for no encryption
        let password = String(userinfo[userinfo.index(after: colon)...])
        guard Methods.all.contains(server.method) else { return .failure(.unsupportedMethod(server.method)) }

        guard let (host, port) = splitHostPort(hostPort) else { return .failure(.invalid) }
        server.host = host
        server.port = port
        server.name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        server.plugin = false
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "v2ray-plugin":
                // Shadowrocket's form: base64 JSON like {"mode":"websocket","host":"…","path":"/…","tls":true,"mux":true}.
                guard let options = shadowrocketPluginOptions(String(kv[1])) else { return .failure(.invalid) }
                server.plugin = true
                server.pluginOptions = options
                continue
            case "obfs" where kv[1] != "none":
                // Shadowrocket's form for simple-obfs, which isn't included.
                return .failure(.unsupportedPlugin("obfs-local"))
            case "plugin":
                break
            default:
                continue
            }
            let value = String(kv[1]).replacingOccurrences(of: "+", with: "%20").removingPercentEncoding ?? ""
            let parts = value.split(separator: ";", maxSplits: 1)
            let plugin = parts.first.map(String.init) ?? ""
            switch plugin {
            case "", "none": break
            case "v2ray-plugin":
                server.plugin = true
                server.pluginOptions = parts.count > 1 ? String(parts[1]) : ""
            default:
                return .failure(.unsupportedPlugin(plugin))
            }
        }
        return .success(Imported(server: server, password: password))
    }

    /// Turns Shadowrocket's base64 JSON v2ray-plugin settings into SIP003 options ("tls;host=…;path=…").
    static func shadowrocketPluginOptions(_ value: String) -> String? {
        guard let json = base64(value), let data = json.data(using: .utf8),
            let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        func flag(_ key: String) -> Bool? {
            if let b = o[key] as? Bool { return b }
            if let n = o[key] as? Int { return n != 0 }
            if let t = o[key] as? String { return ["1", "true"].contains(t.lowercased()) }
            return nil
        }
        var options: [String] = []
        let mode = (o["mode"] as? String ?? "websocket").lowercased()
        if mode != "websocket" && !mode.isEmpty { options.append("mode=\(mode)") }
        if flag("tls") == true { options.append("tls") }
        if let host = o["host"] as? String, !host.isEmpty { options.append("host=\(host)") }
        if let path = o["path"] as? String, !path.isEmpty, path != "/" { options.append("path=\(path)") }
        // v2ray-plugin multiplexes by default; Shadowrocket's "mux": false turns it off.
        if flag("mux") == false { options.append("mux=0") }
        return options.joined(separator: ";")
    }

    static func make(_ server: Server, password: String) -> String {
        if server.proto == .vless { return makeVLESS(server, uuid: password) }
        let userinfo: String
        if server.method.hasPrefix("2022-") {
            userinfo = percent(server.method) + ":" + percent(password)
        } else {
            userinfo = Data("\(server.method):\(password)".utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        var link = "ss://\(userinfo)@\(server.address)"
        if server.plugin {
            let opts = server.pluginOptions.trimmingCharacters(in: .whitespaces)
            link += "/?plugin=" + percent(opts.isEmpty ? "v2ray-plugin" : "v2ray-plugin;\(opts)")
        }
        let name = server.name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { link += "#" + percent(name) }
        return link
    }

    static func parseVLESS(_ link: String) -> Result<Imported, Failure> {
        var rest = Substring(link.dropFirst("vless://".count))
        var name = ""
        if let hash = rest.firstIndex(of: "#") {
            name = String(rest[rest.index(after: hash)...]).removingPercentEncoding ?? ""
            rest = rest[..<hash]
        }
        var query: [String: String] = [:]
        if let q = rest.firstIndex(of: "?") {
            for pair in rest[rest.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard let key = kv.first else { continue }
                query[String(key)] = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? "") : ""
            }
            rest = rest[..<q]
        }
        while rest.hasSuffix("/") { rest = rest.dropLast() }

        // Shadowrocket's form: vless://base64(method:uuid@host:port)?remarks=…&tls=1&peer=…&xtls=2&pbk=…&sid=…&fingerprint=…
        // Translate it to the standard keys, then parse both the same way.
        var userAndAddress = String(rest)
        if !rest.contains("@") {
            guard let decoded = base64(String(rest)), let colon = decoded.firstIndex(of: ":") else {
                return .failure(.invalid)
            }
            userAndAddress = String(decoded[decoded.index(after: colon)...])
            if name.isEmpty { name = query["remarks"] ?? "" }
            if query["security"] == nil {
                query["security"] = (query["pbk"] ?? "").isEmpty ? (query["tls"] == "1" ? "tls" : "none") : "reality"
            }
            if query["type"] == nil {
                switch query["obfs"] ?? "none" {
                case "", "none": query["type"] = "tcp"
                case "websocket": query["type"] = "ws"
                case let other: query["type"] = other
                }
            }
            if query["flow"] == nil {
                switch query["xtls"] ?? "" {
                case "", "0": query["flow"] = ""
                case "2": query["flow"] = "xtls-rprx-vision"
                default: return .failure(.unsupportedVLESS("xtls=\(query["xtls"]!)"))
                }
            }
        }
        // Other apps' names for the server name and fingerprint.
        if query["sni"] == nil { query["sni"] = query["peer"] }
        if query["fp"] == nil { query["fp"] = query["fingerprint"] }

        guard let at = userAndAddress.lastIndex(of: "@"),
            let uuid = String(userAndAddress[..<at]).removingPercentEncoding, !uuid.isEmpty,
            let (host, port) = splitHostPort(userAndAddress[userAndAddress.index(after: at)...])
        else { return .failure(.invalid) }

        let security = query["security"] ?? ""
        let type = query["type"] ?? "tcp"
        let encryption = query["encryption"] ?? "none"
        let header = query["headerType"] ?? "none"
        if security != "reality" {
            return .failure(.unsupportedVLESS("security=\(security.isEmpty ? "none" : security)"))
        }
        if type != "tcp" && type != "raw" { return .failure(.unsupportedVLESS("type=\(type)")) }
        if encryption != "none" && !encryption.isEmpty {
            return .failure(.unsupportedVLESS("encryption=\(encryption)"))
        }
        if header != "none" && !header.isEmpty { return .failure(.unsupportedVLESS("headerType=\(header)")) }
        guard let sni = query["sni"], !sni.isEmpty, let pbk = query["pbk"], !pbk.isEmpty else {
            return .failure(.invalid)
        }

        var s = Server()
        s.proto = .vless
        s.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        s.host = host
        s.port = port
        s.flow = query["flow"] ?? ""
        s.sni = sni
        s.publicKey = pbk
        s.shortId = query["sid"] ?? ""
        let fp = (query["fp"] ?? "").lowercased()
        s.fingerprint = fp.isEmpty ? VLESS.defaultFingerprint : fp
        s.spiderX = query["spx"] ?? ""
        return .success(Imported(server: s, password: uuid))
    }

    static func makeVLESS(_ s: Server, uuid: String) -> String {
        var items = [("encryption", "none"), ("security", "reality"), ("type", "tcp")]
        if !s.flow.isEmpty { items.append(("flow", s.flow)) }
        items += [("sni", s.sni), ("fp", s.fingerprint), ("pbk", s.publicKey)]
        if !s.shortId.isEmpty { items.append(("sid", s.shortId)) }
        if !s.spiderX.isEmpty { items.append(("spx", s.spiderX)) }
        var link =
            "vless://\(percent(uuid.trimmingCharacters(in: .whitespaces)))@\(s.address)?"
            + items.map { "\($0.0)=\(percent($0.1.trimmingCharacters(in: .whitespaces)))" }.joined(separator: "&")
        let name = s.name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { link += "#" + percent(name) }
        return link
    }

    private static func splitHostPort(_ s: Substring) -> (String, Int)? {
        let host: Substring
        let portText: Substring
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            host = s[s.index(after: s.startIndex)..<close]
            let after = s[s.index(after: close)...]
            guard after.hasPrefix(":") else { return nil }
            portText = after.dropFirst()
        } else {
            guard let colon = s.lastIndex(of: ":") else { return nil }
            host = s[..<colon]
            portText = s[s.index(after: colon)...]
        }
        guard !host.isEmpty, let port = Int(portText), (1...65535).contains(port) else { return nil }
        return (String(host), port)
    }

    /// Standard or URL-safe base64, with or without padding.
    private static func base64(_ s: String) -> String? {
        var t = (s.removingPercentEncoding ?? s)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while t.count % 4 != 0 { t += "=" }
        guard let data = Data(base64Encoded: t) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Percent-encodes everything but RFC 3986 unreserved characters.
    private static func percent(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
