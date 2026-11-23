import Foundation
import Testing

@testable import ContrailCore

private func imported(_ link: String) throws -> ServerLink.Imported {
    try (link.hasPrefix("vless://") ? ServerLink.parseVLESS(link) : ServerLink.parse(link)).get()
}

private func failure(_ link: String) -> ServerLink.Failure? {
    switch link.hasPrefix("vless://") ? ServerLink.parseVLESS(link) : ServerLink.parse(link) {
    case .success: nil
    case .failure(let f): f
    }
}

@Suite struct ShadowsocksLinks {
    @Test func sip002WithPlugin() throws {
        // base64url("aes-128-gcm:secret") without padding
        let link =
            "ss://YWVzLTEyOC1nY206c2VjcmV0@example.com:8388/?plugin=v2ray-plugin%3Btls%3Bhost%3Dexample.com#My%20Server"
        let i = try imported(link)
        #expect(i.server.proto == .shadowsocks)
        #expect(i.server.method == "aes-128-gcm")
        #expect(i.password == "secret")
        #expect(i.server.host == "example.com")
        #expect(i.server.port == 8388)
        #expect(i.server.plugin)
        #expect(i.server.pluginOptions == "tls;host=example.com")
        #expect(i.server.name == "My Server")
    }

    @Test func percentEncodedUserinfoFor2022Ciphers() throws {
        let i = try imported("ss://2022-blake3-aes-128-gcm:a%2Bb%2F%3D@example.com:443")
        #expect(i.server.method == "2022-blake3-aes-128-gcm")
        #expect(i.password == "a+b/=")
        #expect(!i.server.plugin)
    }

    @Test func legacyForm() throws {
        let encoded = Data("chacha20-ietf-poly1305:pw@10.0.0.1:443".utf8).base64EncodedString()
        let i = try imported("ss://\(encoded)#Legacy")
        #expect(i.server.method == "chacha20-ietf-poly1305")
        #expect(i.password == "pw")
        #expect(i.server.host == "10.0.0.1")
        #expect(i.server.name == "Legacy")
    }

    @Test func ipv6Host() throws {
        let i = try imported("ss://aes-256-gcm:pw@[2001:db8::1]:443")
        #expect(i.server.host == "2001:db8::1")
        #expect(i.server.address == "[2001:db8::1]:443")
    }

    @Test func plainIsReadAsNone() throws {
        #expect(try imported("ss://plain:x@example.com:443").server.method == "none")
    }

    @Test func rejectsUnsupportedMethodPluginAndBadPort() {
        guard case .unsupportedMethod("rc4-md5") = failure("ss://rc4-md5:x@example.com:443") else {
            Issue.record("expected unsupportedMethod")
            return
        }
        guard
            case .unsupportedPlugin("obfs-local") = failure(
                "ss://aes-128-gcm:x@example.com:443/?plugin=obfs-local%3Bobfs%3Dhttp")
        else {
            Issue.record("expected unsupportedPlugin")
            return
        }
        guard case .invalid = failure("ss://aes-128-gcm:x@example.com:70000") else {
            Issue.record("expected invalid")
            return
        }
    }

    @Test func shadowrocketPluginOptions() {
        let json = #"{"mode":"websocket","host":"example.com","path":"/ws","tls":true,"mux":false}"#
        let encoded = Data(json.utf8).base64EncodedString()
        #expect(ServerLink.shadowrocketPluginOptions(encoded) == "tls;host=example.com;path=/ws;mux=0")
    }

    @Test(arguments: ["aes-128-gcm", "2022-blake3-aes-256-gcm"])
    func roundTrip(method: String) throws {
        var s = Server()
        s.name = "Tokyo 1"
        s.host = "example.com"
        s.port = 443
        s.method = method
        s.plugin = true
        s.pluginOptions = "tls;host=example.com;path=/ws"
        let back = try imported(ServerLink.make(s, password: "p@ss:word/+="))
        #expect(back.password == "p@ss:word/+=")
        #expect(back.server.sameEndpoint(as: s))
        #expect(back.server.name == s.name)
    }
}

@Suite struct VLESSLinks {
    static let uuid = "00000000-0000-4000-8000-000000000000"
    static let link =
        "vless://\(uuid)@example.com:443?encryption=none&security=reality&type=tcp&flow=xtls-rprx-vision"
        + "&sni=www.example.org&fp=firefox&pbk=PUBLICKEY&sid=ab12#Reality"

    @Test func standardLink() throws {
        let i = try imported(Self.link)
        #expect(i.server.proto == .vless)
        #expect(i.password == Self.uuid)
        #expect(i.server.host == "example.com")
        #expect(i.server.port == 443)
        #expect(i.server.flow == "xtls-rprx-vision")
        #expect(i.server.sni == "www.example.org")
        #expect(i.server.fingerprint == "firefox")
        #expect(i.server.publicKey == "PUBLICKEY")
        #expect(i.server.shortId == "ab12")
        #expect(i.server.name == "Reality")
    }

    @Test func missingFingerprintUsesDefault() throws {
        let i = try imported("vless://\(Self.uuid)@example.com:443?security=reality&sni=a.example&pbk=K")
        #expect(i.server.fingerprint == VLESS.defaultFingerprint)
    }

    @Test func rejectsOtherTransportsAndSecurity() {
        guard
            case .unsupportedVLESS("type=ws") = failure(
                "vless://\(Self.uuid)@example.com:443?security=reality&type=ws&sni=a&pbk=K")
        else {
            Issue.record("expected type=ws")
            return
        }
        guard
            case .unsupportedVLESS("security=tls") = failure("vless://\(Self.uuid)@example.com:443?security=tls&sni=a")
        else {
            Issue.record("expected security=tls")
            return
        }
        guard case .invalid = failure("vless://\(Self.uuid)@example.com:443?security=reality&sni=a") else {
            Issue.record("expected invalid without a public key")
            return
        }
    }

    @Test func roundTrip() throws {
        let original = try imported(Self.link)
        let back = try imported(ServerLink.make(original.server, password: original.password))
        #expect(back.password == original.password)
        #expect(back.server.sameEndpoint(as: original.server))
        #expect(back.server.fingerprint == original.server.fingerprint)
        #expect(back.server.name == original.server.name)
    }
}

@Suite struct FindingLinks {
    @Test func findsLinksInText() {
        let text =
            "Server: \(VLESSLinks.link)\nand ss://YWVzLTEyOC1nY206c2VjcmV0@example.com:8388 plus ss://rc4-md5:x@example.com:1"
        let (found, skipped) = ServerLink.parseAll(text)
        #expect(found.map(\.server.proto) == [.vless, .shadowsocks])
        #expect(skipped.count == 1)
    }
}
