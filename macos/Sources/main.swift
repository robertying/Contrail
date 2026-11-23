import AppKit

Prefs.registerDefaults()

let args = Array(CommandLine.arguments.dropFirst())

switch args.first {
case "import":
    // Contrail import [ss://… vless://… …]: adds servers from links given as arguments or on standard input.
    let text =
        args.count > 1
        ? args.dropFirst().joined(separator: "\n")
        : String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    var servers = Prefs.servers
    let r = ServerImport.run(text, into: &servers)
    Prefs.servers = servers
    if Prefs.selected == nil, let first = r.added.first { Prefs.selected = first }
    DistributedNotificationCenter.default().postNotificationName(
        AppDelegate.reloadNotification, object: nil,
        userInfo: nil, deliverImmediately: true)
    print(
        "added \(r.added.count), already present \(r.duplicates), invalid \(r.invalid)"
            + (r.unsupportedPlugins.isEmpty
                ? "" : ", unsupported plugin: \(r.unsupportedPlugins.sorted().joined(separator: ", "))")
            + (r.unsupportedMethods.isEmpty
                ? "" : ", unsupported encryption: \(r.unsupportedMethods.sorted().joined(separator: ", "))")
            + (r.unsupportedVLESS.isEmpty
                ? "" : ", unsupported VLESS settings: \(r.unsupportedVLESS.sorted().joined(separator: ", "))"))
    exit(r.added.isEmpty && r.duplicates == 0 ? 1 : 0)

case "remove":
    // Contrail remove <name|id>…: deletes servers and their saved passwords or UUIDs.
    var servers = Prefs.servers
    var removed = 0
    for key in args.dropFirst() {
        for s in servers where s.id.uuidString.caseInsensitiveCompare(key) == .orderedSame || s.displayName == key {
            Keychain.delete(s.id)
            servers.removeAll { $0.id == s.id }
            if Prefs.selected == s.id { Prefs.selected = nil }
            removed += 1
        }
    }
    Prefs.servers = servers
    if Prefs.selected == nil { Prefs.selected = servers.first?.id }
    DistributedNotificationCenter.default().postNotificationName(
        AppDelegate.reloadNotification, object: nil,
        userInfo: nil, deliverImmediately: true)
    print("removed \(removed)")
    exit(removed > 0 ? 0 : 1)

case "help", "--help", "-h":
    print(
        """
        Contrail — menu bar proxy app for Shadowsocks (with v2ray-plugin) and VLESS-REALITY.
          Contrail                    run the app
          Contrail import [links…]    add servers from ss:// and vless:// links (arguments or standard input)
          Contrail remove <name|id>…  delete servers and their saved passwords or UUIDs
        """)
    exit(0)

default:
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
