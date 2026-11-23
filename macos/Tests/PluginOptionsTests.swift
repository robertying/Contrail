import Testing

@testable import ContrailCore

@Suite struct PluginOptionsTests {
    @Test func splitsKnownOptionsAndKeepsOthersInOrder() {
        let o = PluginOptions("tls; host=example.com;loglevel=none;path=/ws;fastOpen")
        #expect(o.mode == "websocket")
        #expect(o.tls)
        #expect(o.host == "example.com")
        #expect(o.path == "/ws")
        #expect(o.mux)
        #expect(o.other == "loglevel=none;fastOpen")
        #expect(o.string == "tls;host=example.com;path=/ws;loglevel=none;fastOpen")
    }

    @Test func quicAlwaysUsesTLS() {
        var o = PluginOptions("")
        o.mode = "quic"
        #expect(o.string == "mode=quic;tls")
    }

    @Test func turningMuxOffDropsMuxCount() {
        var o = PluginOptions("mux=4;host=example.com")
        #expect(o.other == "mux=4")
        o.mux = false
        #expect(o.string == "host=example.com;mux=0")
    }

    @Test func emptyStringIsDefaults() {
        #expect(PluginOptions("").string == "")
    }
}
