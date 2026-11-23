import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private static let showSettingsNotification = Notification.Name("io.ruiying.Contrail.showSettings")
    nonisolated static let reloadNotification = Notification.Name("io.ruiying.Contrail.reload")

    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var menuOpen = false
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        // One copy only: a second one would fight over the port and the system proxy.
        // Opening it again shows the running copy's Settings window instead.
        let me = ProcessInfo.processInfo.processIdentifier
        if let id = Bundle.main.bundleIdentifier,
            NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
                $0.processIdentifier != me
            })
        {
            DistributedNotificationCenter.default().postNotificationName(
                Self.showSettingsNotification, object: nil,
                userInfo: nil, deliverImmediately: true)
            exit(0)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showSettingsFromMenu),
            name: Self.showSettingsNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(reloadServers),
            name: Self.reloadNotification, object: nil)

        installEditMenu()
        Log.write("app", "\(Versions.app) started (\(Versions.engines.joined(separator: ", ")))")

        model = AppModel()
        model.onStatusChange = { [weak self] in self?.statusChanged() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = StatusIcon.make()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        // `kill` (SIGTERM) and Ctrl-C go through a normal quit, so the engine stops and the system proxy is cleared.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }

        model.start()
        statusChanged()

        // Nothing to connect to yet: show where to add a server.
        if model.servers.isEmpty { showSettings() }
    }

    func applicationWillTerminate(_ note: Notification) {
        model?.shutdown()
        Log.write("app", "quit")
    }

    /// Opening the app from Finder or Spotlight while it runs shows Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings()
        return false
    }

    /// A menu bar app has no visible main menu, but text fields still get ⌘X/⌘C/⌘V/⌘A/⌘Z
    /// only through one. This main menu is never shown; it just carries the key equivalents.
    private func installEditMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func statusChanged() {
        // Dimmed while not proxying (off, failed, or the server can't be reached), like other menu bar
        // extras that are off.
        statusItem?.button?.appearsDisabled = !(model.enabled && model.isRunning && model.reachability != .unreachable)
        statusItem?.button?.toolTip = "Contrail: \(model.statusText)"
        if menuOpen, let menu = statusItem?.menu { menuNeedsUpdate(menu) }
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        // Opening the menu counts as leaving Settings: apply edits in progress, so the menu shows (and
        // its actions use) the finished server.
        if let window = settingsWindow { SettingsWindow.finishEditing(in: window, model: model) }
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        add(toggle("Contrail", on: model.enabled, #selector(toggleEnabled)), status: model.statusText, to: menu)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Server"))
        if model.servers.isEmpty {
            menu.addItem(info("No Servers"))
        }
        for s in model.servers {
            let i = item(s.displayName, #selector(selectServer(_:)))
            i.representedObject = s.id
            i.state = s.id == model.selectedID ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(item("Import from Clipboard", #selector(importFromClipboard)))

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Routing"))
        for r in Routing.allCases {
            let i = item(r.title, #selector(selectRouting(_:)))
            i.representedObject = r.rawValue
            i.state = r == model.routing ? .on : .off
            menu.addItem(i)
        }
        let rules = item("Update Rule Lists", #selector(updateRules))
        rules.isEnabled = !model.rulesUpdating
        add(rules, status: model.rulesStatusText, to: menu)

        menu.addItem(.separator())
        menu.addItem(toggle("Set as System Proxy", on: model.systemProxy, #selector(toggleSystemProxy)))
        menu.addItem(item("Copy Terminal Proxy Command", #selector(copyTerminalCommand)))

        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(showSettingsFromMenu), key: ","))
        menu.addItem(toggle("Launch at Login", on: model.launchAtLogin, #selector(toggleLogin)))
        menu.addItem(item("Open Log", #selector(openLog)))
        menu.addItem(.separator())
        menu.addItem(item("Quit Contrail", #selector(quit), key: "q"))
    }

    /// An item with its status as a subtitle (or as a grey line above it before macOS 14.4).
    private func add(_ item: NSMenuItem, status: String, to menu: NSMenu) {
        if #available(macOS 14.4, *) {
            item.subtitle = status
        } else {
            menu.addItem(info(status))
        }
        menu.addItem(item)
    }

    private func info(_ text: String) -> NSMenuItem {
        let i = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    private func toggle(_ title: String, on: Bool, _ action: Selector) -> NSMenuItem {
        let i = item(title, action)
        i.state = on ? .on : .off
        return i
    }

    // MARK: Actions

    @objc private func toggleEnabled() {
        if !model.enabled && model.servers.isEmpty {
            showSettings()
            return
        }
        model.enabled.toggle()
    }

    @objc private func selectServer(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { model.selectedID = id }
    }

    @objc private func selectRouting(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let r = Routing(rawValue: raw) { model.routing = r }
    }

    @objc private func updateRules() { model.updateRules() }

    @objc private func toggleSystemProxy() { model.systemProxy.toggle() }

    @objc private func copyTerminalCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.terminalCommand, forType: .string)
    }

    @objc private func importFromClipboard() {
        let result = model.importLinks(NSPasteboard.general.string(forType: .string) ?? "")
        if let first = result.added.first {
            model.settingsSelection = first
            showSettings(tab: .servers)
        } else {
            Self.showImportAlert(result, window: nil)
        }
    }

    /// Explains an import that added nothing.
    static func showImportAlert(_ result: ServerImport.Result, window: NSWindow?) {
        let a = NSAlert()
        if result.duplicates > 0 && result.unsupportedPlugins.isEmpty && result.unsupportedMethods.isEmpty
            && result.unsupportedVLESS.isEmpty
        {
            a.messageText = "Already Added"
            a.informativeText = "The servers on the clipboard are already in the list."
        } else if !result.unsupportedVLESS.isEmpty {
            a.messageText = "Unsupported VLESS Settings"
            a.informativeText =
                "These links use \(result.unsupportedVLESS.sorted().joined(separator: ", ")). Only VLESS with REALITY over TCP is supported."
        } else if !result.unsupportedPlugins.isEmpty {
            a.messageText = "Unsupported Plugin"
            a.informativeText =
                "These links use \(result.unsupportedPlugins.sorted().joined(separator: ", ")). Only v2ray-plugin is included."
        } else if !result.unsupportedMethods.isEmpty {
            a.messageText = "Unsupported Encryption"
            a.informativeText =
                "These links use \(result.unsupportedMethods.sorted().joined(separator: ", ")), which isn’t offered."
        } else if result.invalid > 0 {
            a.messageText = "Couldn’t Read These Links"
            a.informativeText =
                "The links on the clipboard are incomplete or in a format Contrail doesn’t recognize. VLESS links need the REALITY server name and public key."
        } else {
            a.messageText = "No Server Links Found"
            a.informativeText = "Copy one or more ss:// or vless:// links, then try again."
        }
        if let window {
            a.beginSheetModal(for: window)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
    }

    @objc private func toggleLogin() { model.launchAtLogin.toggle() }

    @objc private func openLog() { NSWorkspace.shared.open(Log.url) }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showSettingsFromMenu() { showSettings() }

    @objc private func reloadServers() { model.reloadServers() }

    func showSettings(tab: SettingsWindow.Tab? = nil) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindow.make(model: model)
            settingsWindow?.delegate = self
        }
        if let tab { SettingsWindow.select(tab, in: settingsWindow) }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Free the window and its SwiftUI views on close; it's rebuilt on next open.
    func windowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow, window === settingsWindow else { return }
        // Closing finishes any edit in progress and applies it.
        SettingsWindow.finishEditing(in: window, model: model)
        DispatchQueue.main.async { self.settingsWindow = nil }
    }
}

/// The versions of the app and its bundled engines, from Info.plist (build.sh writes the engines').
enum Versions {
    private static func value(_ key: String) -> String {
        Bundle.main.infoDictionary?[key] as? String ?? "?"
    }

    static var app: String { "Contrail \(value("CFBundleShortVersionString")) (\(value("CFBundleVersion")))" }

    static var engines: [String] {
        [
            "shadowsocks-rust \(value("ShadowsocksRustVersion"))",
            "v2ray-plugin \(value("V2RayPluginVersion"))",
            "Xray \(value("XrayVersion"))",
        ]
    }
}
