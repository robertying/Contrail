using System;
using System.Linq;
using System.Text.Json.Nodes;
using Xunit;

namespace Contrail.Tests;

public class XrayConfigTests {
    static JsonNode Config(Routing routing) {
        var s = new Server {
            Protocol = Protocol.Vless,
            Host = "example.com",
            Port = 8443,
            Sni = "www.example.org",
            PublicKey = " KEY ",
            ShortId = "ab",
        };
        return JsonNode.Parse(XrayConfig.Build(s, "00000000-0000-4000-8000-000000000000", "127.0.0.1", 1080, routing))!;
    }

    [Fact]
    public void ServerAndInbound() {
        var c = Config(Routing.BypassChina);
        var inbound = c["inbounds"]![0]!;
        Assert.Equal("127.0.0.1", (string?)inbound["listen"]);
        Assert.Equal(1080, (int?)inbound["port"]);
        Assert.Equal("mixed", (string?)inbound["protocol"]);

        var proxy = c["outbounds"]![0]!;
        Assert.Equal("proxy", (string?)proxy["tag"]);
        var settings = proxy["settings"]!;
        Assert.Equal("example.com", (string?)settings["address"]);
        Assert.Equal(8443, (int?)settings["port"]);
        Assert.Equal("00000000-0000-4000-8000-000000000000", (string?)settings["id"]);
        Assert.Equal("none", (string?)settings["encryption"]);
        var reality = proxy["streamSettings"]!["realitySettings"]!;
        Assert.Equal("KEY", (string?)reality["publicKey"]);
        Assert.Equal("www.example.org", (string?)reality["serverName"]);
        Assert.Null(reality["spiderX"]);
    }

    static string[] Outbounds(Routing routing) =>
        Config(routing)["routing"]!["rules"]!.AsArray().Select(r => (string)r!["outboundTag"]!).ToArray();

    [Theory]
    [InlineData("Global", new[] { "direct", "direct" })]
    [InlineData("BypassChina", new[] { "direct", "direct", "direct", "direct" })]
    // GFW List Only proxies listed destinations and sends everything else direct.
    [InlineData("GfwList", new[] { "direct", "direct", "proxy", "proxy", "direct" })]
    public void RoutingModes(string routing, string[] outbounds) =>
        // By name: xUnit test methods are public, and the app's types are internal.
        Assert.Equal(outbounds, Outbounds(Enum.Parse<Routing>(routing)));
}
