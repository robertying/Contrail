import Foundation
import Security

enum ServerProtocol: String, Codable, CaseIterable {
    case shadowsocks, vless

    var title: String {
        switch self {
        case .shadowsocks: "Shadowsocks"
        case .vless: "VLESS"
        }
    }
}

/// A Shadowsocks or VLESS-REALITY server. Its secret (the Shadowsocks password or the VLESS UUID)
/// is kept in the Keychain, not here.
struct Server: Codable, Identifiable, Hashable {
    var id = UUID()
    var proto = ServerProtocol.shadowsocks
    var name = ""
    var host = ""
    var port = 443
    // Shadowsocks
    var method = Methods.defaultMethod
    var plugin = true
    var pluginOptions = ""
    // VLESS with REALITY
    var flow = VLESS.defaultFlow
    var sni = ""
    var fingerprint = VLESS.defaultFingerprint
    var publicKey = ""
    var shortId = ""
    var spiderX = ""

    enum CodingKeys: String, CodingKey {
        case id
        case proto = "protocol"
        case name, host, port, method, plugin, pluginOptions
        case flow, sni, fingerprint, publicKey, shortId, spiderX
    }

    init() {}

    /// Lenient decoding: a missing or unreadable field falls back to its default instead of dropping the server.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Server()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decode(T.self, forKey: key)) ?? fallback
        }
        id = value(.id, d.id)
        proto = value(.proto, d.proto)
        name = value(.name, d.name)
        host = value(.host, d.host)
        port = value(.port, d.port)
        method = value(.method, d.method)
        plugin = value(.plugin, d.plugin)
        pluginOptions = value(.pluginOptions, d.pluginOptions)
        flow = value(.flow, d.flow)
        sni = value(.sni, d.sni)
        fingerprint = value(.fingerprint, d.fingerprint)
        publicKey = value(.publicKey, d.publicKey)
        shortId = value(.shortId, d.shortId)
        spiderX = value(.spiderX, d.spiderX)
    }

    var trimmedHost: String { host.trimmingCharacters(in: .whitespaces) }

    /// host:port, with brackets around an IPv6 address.
    var address: String {
        let h = trimmedHost
        return h.contains(":") ? "[\(h)]:\(port)" : "\(h):\(port)"
    }

    var displayName: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { return n }
        return trimmedHost.isEmpty ? "New Server" : address
    }

    /// Everything the engine is started with for this server, so renaming it doesn't restart the engine.
    var engineSettings: [String] {
        switch proto {
        case .shadowsocks:
            return ["ss", trimmedHost, "\(port)", method, "\(plugin)", plugin ? pluginOptions : ""]
        case .vless:
            return ["vless", trimmedHost, "\(port)", flow, sni, fingerprint, publicKey, shortId, spiderX]
        }
    }

    /// The second line in the server list.
    var detail: String {
        let where_ = trimmedHost.isEmpty ? "No Address" : address
        return proto == .vless ? "VLESS · \(where_)" : where_
    }

    /// Same connection settings, ignoring the id and name (used to skip duplicate imports).
    func sameEndpoint(as other: Server) -> Bool {
        guard proto == other.proto, trimmedHost.lowercased() == other.trimmedHost.lowercased(), port == other.port
        else { return false }
        switch proto {
        case .shadowsocks:
            return method == other.method && plugin == other.plugin && (!plugin || pluginOptions == other.pluginOptions)
        case .vless:
            return sni == other.sni && publicKey == other.publicKey && shortId == other.shortId && flow == other.flow
        }
    }
}

enum VLESS {
    static let defaultFlow = "xtls-rprx-vision"
    static let flows = ["xtls-rprx-vision", ""]
    static let defaultFingerprint = "chrome"
    static let fingerprints = ["chrome", "firefox", "safari", "ios", "android", "edge", "randomized"]
}

enum Methods {
    static let all = [
        "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305",
        "aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "none",
    ]
    static let defaultMethod = "aes-128-gcm"
    static func needsPassword(_ method: String) -> Bool { method != "none" && method != "plain" }
}

enum Routing: String, CaseIterable {
    case bypassChina, gfwList, global

    var title: String {
        switch self {
        case .bypassChina: "Bypass China"
        case .gfwList: "GFW List Only"
        case .global: "Global"
        }
    }

    /// The sslocal ACL file for this mode. Global still sends local network addresses direct.
    var ruleList: String {
        switch self {
        case .bypassChina: "chinalist"
        case .gfwList: "gfwlist"
        case .global: "lanlist"
        }
    }
}

/// Settings in UserDefaults (domain io.ruiying.Contrail).
enum Prefs {
    private static let d = UserDefaults.standard

    enum Key {
        static let servers = "servers"
        static let selected = "selectedServer"
        static let enabled = "enabled"
        static let routing = "routing"
        static let systemProxy = "systemProxy"
        static let port = "localPort"
        static let allowLAN = "allowLAN"
        static let autoUpdateRules = "autoUpdateRules"
        static let rulesUpdated = "rulesUpdated"
    }

    static let defaultPort = 1080
    static let portRange = 1024...65535

    static func registerDefaults() {
        d.register(defaults: [
            Key.enabled: false,
            Key.routing: Routing.bypassChina.rawValue,
            Key.systemProxy: true,
            Key.port: defaultPort,
            Key.allowLAN: false,
            Key.autoUpdateRules: true,
        ])
    }

    static var servers: [Server] {
        get { d.data(forKey: Key.servers).flatMap { try? JSONDecoder().decode([Server].self, from: $0) } ?? [] }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: Key.servers) }
    }
    static var selected: UUID? {
        get { d.string(forKey: Key.selected).flatMap(UUID.init(uuidString:)) }
        set { d.set(newValue?.uuidString, forKey: Key.selected) }
    }
    static var enabled: Bool {
        get { d.bool(forKey: Key.enabled) }
        set { d.set(newValue, forKey: Key.enabled) }
    }
    static var routing: Routing {
        get { Routing(rawValue: d.string(forKey: Key.routing) ?? "") ?? .bypassChina }
        set { d.set(newValue.rawValue, forKey: Key.routing) }
    }
    static var systemProxy: Bool {
        get { d.bool(forKey: Key.systemProxy) }
        set { d.set(newValue, forKey: Key.systemProxy) }
    }
    static var port: Int {
        get { min(portRange.upperBound, max(portRange.lowerBound, d.integer(forKey: Key.port))) }
        set { d.set(newValue, forKey: Key.port) }
    }
    static var allowLAN: Bool {
        get { d.bool(forKey: Key.allowLAN) }
        set { d.set(newValue, forKey: Key.allowLAN) }
    }
    static var autoUpdateRules: Bool {
        get { d.bool(forKey: Key.autoUpdateRules) }
        set { d.set(newValue, forKey: Key.autoUpdateRules) }
    }
    static var rulesUpdated: Date? {
        get { d.object(forKey: Key.rulesUpdated) as? Date }
        set { d.set(newValue, forKey: Key.rulesUpdated) }
    }
}

/// Server secrets (Shadowsocks passwords, VLESS UUIDs) in the login Keychain:
/// service io.ruiying.Contrail, account = server id.
enum Keychain {
    private static let service = "io.ruiying.Contrail"

    private static func base(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }

    static func password(for id: UUID) -> String? {
        var q = base(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
        case errSecItemNotFound:
            return nil
        default:
            Log.write("keychain", "read failed: \(status)")
            return nil
        }
    }

    /// Stores the password, or removes the item when it is empty. Returns false if the Keychain refused.
    @discardableResult
    static func setPassword(_ value: String, for id: UUID, label: String) -> Bool {
        if value.isEmpty { return delete(id) }
        let data = Data(value.utf8)
        var status = SecItemUpdate(
            base(id) as CFDictionary,
            [kSecValueData as String: data, kSecAttrLabel as String: label] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base(id)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = label
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess { Log.write("keychain", "save failed: \(status)") }
        return status == errSecSuccess
    }

    @discardableResult
    static func delete(_ id: UUID) -> Bool {
        let status = SecItemDelete(base(id) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
