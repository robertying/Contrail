using System;
using System.Text;
using Xunit;

namespace Contrail.Tests;

public class ShadowsocksLinkTests {
    static ServerLinks.Parsed Parse(string link) {
        Assert.Equal(ServerLinks.Outcome.Ok, ServerLinks.TryParseSs(link, out var parsed, out _));
        return parsed!;
    }

    [Fact]
    public void Sip002WithPlugin() {
        // base64url("aes-128-gcm:secret") without padding
        var p = Parse("ss://YWVzLTEyOC1nY206c2VjcmV0@example.com:8388/?plugin=v2ray-plugin%3Btls%3Bhost%3Dexample.com#My%20Server");
        Assert.Equal(Protocol.Shadowsocks, p.Server.Protocol);
        Assert.Equal("aes-128-gcm", p.Server.Method);
        Assert.Equal("secret", p.Secret);
        Assert.Equal("example.com", p.Server.Host);
        Assert.Equal(8388, p.Server.Port);
        Assert.True(p.Server.PluginEnabled);
        Assert.Equal("tls;host=example.com", p.Server.PluginOptions);
        Assert.Equal("My Server", p.Server.Name);
    }

    [Fact]
    public void PercentEncodedUserinfoFor2022Ciphers() {
        var p = Parse("ss://2022-blake3-aes-128-gcm:a%2Bb%2F%3D@example.com:443");
        Assert.Equal("2022-blake3-aes-128-gcm", p.Server.Method);
        Assert.Equal("a+b/=", p.Secret);
        Assert.False(p.Server.PluginEnabled);
    }

    [Fact]
    public void LegacyForm() {
        string encoded = Convert.ToBase64String(Encoding.UTF8.GetBytes("chacha20-ietf-poly1305:pw@10.0.0.1:443"));
        var p = Parse($"ss://{encoded}#Legacy");
        Assert.Equal("chacha20-ietf-poly1305", p.Server.Method);
        Assert.Equal("pw", p.Secret);
        Assert.Equal("10.0.0.1", p.Server.Host);
        Assert.Equal("Legacy", p.Server.Name);
    }

    [Fact]
    public void Ipv6Host() {
        var p = Parse("ss://aes-256-gcm:pw@[2001:db8::1]:443");
        Assert.Equal("2001:db8::1", p.Server.Host);
        Assert.Equal("[2001:db8::1]:443", p.Server.HostPort);
    }

    [Theory]
    [InlineData("ss://rc4-md5:x@example.com:443", "UnsupportedMethod", "rc4-md5")]
    [InlineData("ss://aes-128-gcm:x@example.com:443/?plugin=obfs-local%3Bobfs%3Dhttp", "Unsupported", "obfs-local")]
    [InlineData("ss://aes-128-gcm:x@example.com:70000", "Invalid", null)]
    public void Rejects(string link, string outcome, string? reason) {
        // By name: xUnit test methods are public, and the app's types are internal.
        Assert.Equal(Enum.Parse<ServerLinks.Outcome>(outcome), ServerLinks.TryParseSs(link, out _, out string? unsupported));
        if (reason != null) Assert.Equal(reason, unsupported);
    }

    [Theory]
    [InlineData("aes-128-gcm")]
    [InlineData("2022-blake3-aes-256-gcm")]
    public void RoundTrip(string method) {
        var s = new Server {
            Name = "Tokyo 1",
            Host = "example.com",
            Port = 443,
            Method = method,
            PluginEnabled = true,
            PluginOptions = "tls;host=example.com;path=/ws",
        };
        var back = Parse(ServerLinks.Make(s, "p@ss:word/+="));
        Assert.Equal("p@ss:word/+=", back.Secret);
        Assert.True(ServerLinks.SameServer(s, "p@ss:word/+=", back.Server, back.Secret));
        Assert.Equal(s.Name, back.Server.Name);
    }
}

public class VlessLinkTests {
    internal const string Uuid = "00000000-0000-4000-8000-000000000000";
    internal const string Link = "vless://" + Uuid + "@example.com:443?encryption=none&security=reality&type=tcp"
        + "&flow=xtls-rprx-vision&sni=www.example.org&fp=firefox&pbk=PUBLICKEY&sid=ab12#Reality";

    static ServerLinks.Parsed Parse(string link) {
        Assert.Equal(ServerLinks.Outcome.Ok, ServerLinks.TryParseVless(link, out var parsed, out _));
        return parsed!;
    }

    [Fact]
    public void StandardLink() {
        var p = Parse(Link);
        Assert.Equal(Protocol.Vless, p.Server.Protocol);
        Assert.Equal(Uuid, p.Secret);
        Assert.Equal("example.com", p.Server.Host);
        Assert.Equal(443, p.Server.Port);
        Assert.Equal("xtls-rprx-vision", p.Server.Flow);
        Assert.Equal("www.example.org", p.Server.Sni);
        Assert.Equal("firefox", p.Server.Fingerprint);
        Assert.Equal("PUBLICKEY", p.Server.PublicKey);
        Assert.Equal("ab12", p.Server.ShortId);
        Assert.Equal("Reality", p.Server.Name);
    }

    [Fact]
    public void MissingFingerprintUsesDefault() {
        var p = Parse($"vless://{Uuid}@example.com:443?security=reality&sni=a.example&pbk=K");
        Assert.Equal(Server.DefaultFingerprint, p.Server.Fingerprint);
    }

    [Theory]
    [InlineData("security=reality&type=ws&sni=a&pbk=K", "Unsupported", "type=ws")]
    [InlineData("security=tls&sni=a", "Unsupported", "security=tls")]
    [InlineData("security=reality&sni=a", "Invalid", null)]
    public void Rejects(string query, string outcome, string? reason) {
        Assert.Equal(Enum.Parse<ServerLinks.Outcome>(outcome), ServerLinks.TryParseVless($"vless://{Uuid}@example.com:443?{query}", out _, out string? unsupported));
        if (reason != null) Assert.Equal(reason, unsupported);
    }

    [Fact]
    public void RoundTrip() {
        var original = Parse(Link);
        var back = Parse(ServerLinks.Make(original.Server, original.Secret));
        Assert.True(ServerLinks.SameServer(original.Server, original.Secret, back.Server, back.Secret));
        Assert.Equal(original.Server.Fingerprint, back.Server.Fingerprint);
        Assert.Equal(original.Server.Name, back.Server.Name);
    }
}

public class ParseAllTests {
    [Fact]
    public void FindsLinksInText() {
        string text = $"Server: {VlessLinkTests.Link}\nand ss://YWVzLTEyOC1nY206c2VjcmV0@example.com:8388 plus ss://rc4-md5:x@example.com:1";
        var found = ServerLinks.ParseAll(text, out var skipped);
        Assert.Equal(new[] { Protocol.Vless, Protocol.Shadowsocks }, found.ConvertAll(p => p.Server.Protocol));
        Assert.Equal(new[] { "rc4-md5" }, skipped.Methods);
        Assert.Equal(0, skipped.Invalid);
    }
}
