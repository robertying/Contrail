import Foundation

/// The Xray configuration for a VLESS-REALITY server: one local SOCKS5 and HTTP port, the server
/// as the "proxy" outbound, and routing rules for the routing mode using geoip.dat and geosite.dat.
enum XrayConfig {
    static func make(server s: Server, uuid: String, bind: String, port: Int, routing: Routing) throws -> Data {
        var reality: [String: Any] = [
            "serverName": s.sni.trimmingCharacters(in: .whitespaces),
            "fingerprint": s.fingerprint.isEmpty ? VLESS.defaultFingerprint : s.fingerprint,
            "publicKey": s.publicKey.trimmingCharacters(in: .whitespaces),
            "shortId": s.shortId.trimmingCharacters(in: .whitespaces),
        ]
        let spiderX = s.spiderX.trimmingCharacters(in: .whitespaces)
        if !spiderX.isEmpty { reality["spiderX"] = spiderX }

        let config: [String: Any] = [
            // No access log: it would add a line for every connection.
            "log": ["loglevel": "warning", "access": "none"],
            "inbounds": [
                [
                    "tag": "local",
                    "listen": bind,
                    "port": port,
                    "protocol": "mixed",
                    "settings": ["udp": true],
                    "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true],
                ]
            ],
            "outbounds": [
                [
                    "tag": "proxy",
                    "protocol": "vless",
                    "settings": [
                        "vnext": [
                            [
                                "address": s.trimmedHost,
                                "port": s.port,
                                "users": [
                                    [
                                        "id": uuid.trimmingCharacters(in: .whitespaces), "encryption": "none",
                                        "flow": s.flow,
                                    ]
                                ],
                            ]
                        ]
                    ],
                    "streamSettings": ["network": "raw", "security": "reality", "realitySettings": reality],
                ],
                ["tag": "direct", "protocol": "freedom"],
                ["tag": "block", "protocol": "blackhole"],
            ],
            "routing": rules(for: routing),
        ]
        return try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
    }

    private static func rule(_ key: String, _ values: [String], _ outbound: String) -> [String: Any] {
        ["type": "field", key: values, "outboundTag": outbound]
    }

    /// The same three modes as the sslocal rule lists, in Xray's terms. Local network addresses always go direct.
    static func rules(for routing: Routing) -> [String: Any] {
        let local = [rule("ip", ["geoip:private"], "direct"), rule("domain", ["geosite:private"], "direct")]
        switch routing {
        case .bypassChina:
            return [
                "domainStrategy": "IPIfNonMatch",
                "rules": local + [rule("domain", ["geosite:cn"], "direct"), rule("ip", ["geoip:cn"], "direct")],
            ]
        case .gfwList:
            return [
                "domainStrategy": "IPIfNonMatch",
                "rules": local + [
                    rule("domain", ["geosite:gfw"], "proxy"), rule("ip", ["geoip:telegram"], "proxy"),
                    ["type": "field", "network": "tcp,udp", "outboundTag": "direct"],
                ],
            ]
        case .global:
            return ["domainStrategy": "AsIs", "rules": local]
        }
    }
}
