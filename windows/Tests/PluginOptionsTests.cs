using Xunit;

namespace Contrail.Tests;

public class PluginOptionsTests {
    [Fact]
    public void SplitsKnownOptionsAndKeepsOthersInOrder() {
        var o = PluginOptions.Parse("tls; host=example.com;loglevel=none;path=/ws;fastOpen");
        Assert.Equal("websocket", o.Mode);
        Assert.True(o.Tls);
        Assert.Equal("example.com", o.Host);
        Assert.Equal("/ws", o.Path);
        Assert.True(o.Mux);
        Assert.Equal("loglevel=none;fastOpen", o.Other);
        Assert.Equal("tls;host=example.com;path=/ws;loglevel=none;fastOpen", o.ToString());
    }

    [Fact]
    public void QuicAlwaysUsesTls() {
        var o = PluginOptions.Parse("");
        o.Mode = "quic";
        Assert.Equal("mode=quic;tls", o.ToString());
    }

    [Fact]
    public void TurningMuxOffDropsMuxCount() {
        var o = PluginOptions.Parse("mux=4;host=example.com");
        Assert.Equal("mux=4", o.Other);
        o.Mux = false;
        Assert.Equal("host=example.com;mux=0", o.ToString());
    }

    [Fact]
    public void EmptyStringIsDefaults() => Assert.Equal("", PluginOptions.Parse("").ToString());
}
