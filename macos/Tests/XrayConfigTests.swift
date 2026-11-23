import Foundation
import Testing

@testable import ContrailCore

@Suite struct XrayConfigTests {
    private func config(_ routing: Routing) throws -> [String: Any] {
        var s = Server()
        s.proto = .vless
        s.host = " example.com "
        s.port = 8443
        s.sni = "www.example.org"
        s.publicKey = " KEY "
        s.shortId = "ab"
        let data = try XrayConfig.make(
            server: s, uuid: " 00000000-0000-4000-8000-000000000000 ",
            bind: "127.0.0.1", port: 1080, routing: routing)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func serverAndInbound() throws {
        let c = try config(.bypassChina)
        let inbound = try #require((c["inbounds"] as? [[String: Any]])?.first)
        #expect(inbound["listen"] as? String == "127.0.0.1")
        #expect(inbound["port"] as? Int == 1080)
        #expect(inbound["protocol"] as? String == "mixed")

        let proxy = try #require((c["outbounds"] as? [[String: Any]])?.first)
        #expect(proxy["tag"] as? String == "proxy")
        let vnext = try #require(((proxy["settings"] as? [String: Any])?["vnext"] as? [[String: Any]])?.first)
        #expect(vnext["address"] as? String == "example.com")
        #expect(vnext["port"] as? Int == 8443)
        let user = try #require((vnext["users"] as? [[String: Any]])?.first)
        #expect(user["id"] as? String == "00000000-0000-4000-8000-000000000000")
        let reality = try #require((proxy["streamSettings"] as? [String: Any])?["realitySettings"] as? [String: Any])
        #expect(reality["publicKey"] as? String == "KEY")
        #expect(reality["serverName"] as? String == "www.example.org")
        #expect(reality["spiderX"] == nil)
    }

    private func outbounds(_ routing: Routing) throws -> [String] {
        let rules = try #require((try config(routing)["routing"] as? [String: Any])?["rules"] as? [[String: Any]])
        return rules.compactMap { $0["outboundTag"] as? String }
    }

    @Test func localNetworkAlwaysGoesDirect() throws {
        for routing in Routing.allCases {
            #expect(try outbounds(routing).prefix(2) == ["direct", "direct"])
        }
    }

    @Test func routingModes() throws {
        #expect(try outbounds(.global) == ["direct", "direct"])
        #expect(try outbounds(.bypassChina) == ["direct", "direct", "direct", "direct"])
        // GFW List Only proxies listed destinations and sends everything else direct.
        #expect(try outbounds(.gfwList) == ["direct", "direct", "proxy", "proxy", "direct"])
    }
}
