<img src="icon/contrail.svg" alt="Contrail icon" width="96">

# Contrail

A menu bar (macOS) and notification area (Windows) proxy app for **Shadowsocks** and **VLESS with REALITY** servers. It bundles [shadowsocks-rust](https://github.com/shadowsocks/shadowsocks-rust), [v2ray-plugin](https://github.com/shadowsocks/v2ray-plugin), and [Xray](https://github.com/XTLS/Xray-core), and gives both kinds of server one local SOCKS5 and HTTP port.

- **Routing:** Bypass China, GFW List Only, or Global. The rule lists come from [shadowsocks-acl](https://github.com/robertying/shadowsocks-acl) (Shadowsocks) and [v2ray-rules-dat](https://github.com/Loyalsoldier/v2ray-rules-dat) (VLESS), and are updated weekly.
- **Servers** are added in Settings or imported from `ss://` and `vless://` links. VLESS servers are supported with REALITY over TCP only.
- **Secrets** stay in the Keychain (macOS) or Credential Manager (Windows).
- **System proxy:** your previous proxy settings are put back when Contrail turns off or quits, or at the next launch after a crash.

## Requirements

- macOS 14 or later on Apple silicon
- 64-bit Windows 10 or later

## Building

Both build scripts first run [`deps/fetch.sh`](deps/fetch.sh), which downloads the engines at the versions pinned there and checks them against pinned SHA-256 sums.

**macOS** needs the Xcode Command Line Tools:

```sh
macos/build.sh             # build, install to /Applications, and open
macos/build.sh --no-install
```

It signs with your Developer ID or Apple Development certificate if you have one. With an ad hoc signature, macOS asks for Keychain access again after every rebuild.

**Windows** needs the [.NET 10 SDK](https://dotnet.microsoft.com/download) and builds on macOS, Linux, or Windows:

```sh
windows/build.sh
```

It produces a single self-contained `windows/build/Contrail.exe`.

**Releases:** `./package.sh` builds both apps into `dist/`. The Mac app is signed with Developer ID and notarized using a `notarytool` keychain profile (`notary`, or set `NOTARY_PROFILE`).

## Command line (macOS)

Servers can also be imported or removed from a script. Pass links on standard input, since arguments show up in shell history:

```sh
pbpaste | /Applications/Contrail.app/Contents/MacOS/Contrail import
/Applications/Contrail.app/Contents/MacOS/Contrail remove 'Server Name'
```

## Development

```sh
swift test --package-path macos     # unit tests
dotnet test windows/Tests
xcrun swift-format format -i -r macos/Sources macos/Tests macos/Package.swift
dotnet format windows/Contrail.csproj && dotnet format windows/Tests
```

Swift formatting follows [`.swift-format`](.swift-format) and C# follows [`.editorconfig`](.editorconfig).

## License

Contrail is under the [MIT License](LICENSE). The bundled engines and data have their own licenses, listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
