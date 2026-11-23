import AppKit
import SwiftUI

/// A standard settings window: toolbar tabs with icons, one pane per tab. Changes apply as they're made.
enum SettingsWindow {
    enum Tab: Int { case servers, general }

    @MainActor
    static func make(model: AppModel) -> NSWindow {
        let tabs = SettingsTabs()
        tabs.model = model
        tabs.tabStyle = .toolbar
        tabs.canPropagateSelectedChildViewControllerTitle = true
        tabs.addTabViewItem(pane("Servers", "server.rack", ServersPane(model: model).frame(width: 700, height: 540)))
        tabs.addTabViewItem(pane("General", "gearshape", GeneralPane(model: model).frame(width: 520, height: 580)))

        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        w.isReleasedWhenClosed = false
        w.center()
        return w
    }

    /// Ends any edit in progress and applies finished server edits (before a tab switch or closing).
    @MainActor
    static func finishEditing(in window: NSWindow?, model: AppModel) {
        window?.makeFirstResponder(nil)
        model.commitEdits()
    }

    static func select(_ tab: Tab, in window: NSWindow?) {
        (window?.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = tab.rawValue
    }

    @MainActor
    private static func pane<V: View>(_ title: String, _ symbol: String, _ view: V) -> NSTabViewItem {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        host.title = title
        let item = NSTabViewItem(viewController: host)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }
}

/// Leaving the Servers tab counts as leaving the server form: edits in progress are applied.
final class SettingsTabs: NSTabViewController {
    weak var model: AppModel?

    override func tabView(_ tabView: NSTabView, willSelect item: NSTabViewItem?) {
        if let model, selectedTabViewItemIndex == SettingsWindow.Tab.servers.rawValue {
            SettingsWindow.finishEditing(in: view.window, model: model)
        }
        super.tabView(tabView, willSelect: item)
    }
}

private func note(_ text: String) -> some View {
    Text(verbatim: text).foregroundStyle(.secondary)
}

// MARK: - Servers

struct ServersPane: View {
    @Bindable var model: AppModel
    @State private var selection: UUID?
    @State private var confirmDelete: Server?

    var body: some View {
        Group {
            if model.servers.isEmpty {
                ContentUnavailableView {
                    Label("No Servers", systemImage: "server.rack")
                } description: {
                    Text("Add a server, or copy ss:// or vless:// links and import them.")
                } actions: {
                    Button("Add Server") { add() }
                    Button("Import from Clipboard") { importLinks() }
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    serverList
                        .frame(width: 220)
                        .padding([.leading, .top, .bottom], 20)
                    if let id = selection, model.servers.contains(where: { $0.id == id }) {
                        ServerForm(model: model, id: id).id(id)
                    } else {
                        ContentUnavailableView("No Server Selected", systemImage: "server.rack")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .onAppear(perform: pickInitialSelection)
        .onChange(of: model.settingsSelection) { _, _ in pickInitialSelection() }
        .confirmationDialog(
            confirmDelete.map { "Delete “\($0.displayName)”?" } ?? "",
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            presenting: confirmDelete
        ) { server in
            Button("Delete", role: .destructive) { delete(server.id) }
        } message: { server in
            Text(
                server.proto == .vless
                    ? "Its UUID is removed from the Keychain." : "Its password is removed from the Keychain.")
        }
    }

    private var serverList: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(model.servers) { s in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: s.displayName).lineLimit(1)
                            Text(verbatim: s.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if s.id == model.selectedID {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.secondary)
                                .help("Used when Contrail is on")
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(s.id)
                    .contextMenu {
                        Button("Use This Server") { model.selectedID = s.id }
                            .disabled(s.id == model.selectedID)
                        Button("Copy Link") { copyLink(s.id) }
                        Divider()
                        Button("Delete…") { confirmDelete = s }
                    }
                }
                .onMove { model.servers.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered)
            .onDeleteCommand { if let s = selectedServer { confirmDelete = s } }

            // The add/remove bar under a list, as in System Settings and Xcode.
            HStack(spacing: 0) {
                Button {
                    add()
                } label: {
                    Image(systemName: "plus").frame(width: 24, height: 22)
                }
                .help("Add Server")
                Divider().frame(height: 16)
                Button {
                    if let s = selectedServer { confirmDelete = s }
                } label: {
                    Image(systemName: "minus").frame(width: 24, height: 22)
                }
                .help("Delete Server")
                .disabled(selectedServer == nil)
                Divider().frame(height: 16)
                Spacer()
                Menu {
                    Button("Import from Clipboard") { importLinks() }
                    Button("Copy Link") { if let id = selection { copyLink(id) } }
                        .disabled(selectedServer == nil)
                    Divider()
                    Button("Use This Server") { model.selectedID = selection }
                        .disabled(selectedServer == nil || selection == model.selectedID)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.trailing, 6)
                .help("More")
            }
            .buttonStyle(.borderless)
            .background(.background)
            .overlay(alignment: .top) { Divider() }
            .border(Color(nsColor: .separatorColor), width: 1)
            .padding(.top, -1)
        }
    }

    private var selectedServer: Server? { model.servers.first { $0.id == selection } }

    private func pickInitialSelection() {
        if let wanted = model.settingsSelection {
            selection = wanted
            model.settingsSelection = nil
        } else if selection == nil || !model.servers.contains(where: { $0.id == selection }) {
            selection = model.selectedID ?? model.servers.first?.id
        }
    }

    private func add() {
        selection = model.addServer()
    }

    private func delete(_ id: UUID) {
        let index = model.servers.firstIndex { $0.id == id } ?? 0
        model.removeServer(id)
        let next = model.servers.indices.contains(index) ? index : model.servers.count - 1
        selection = next >= 0 ? model.servers[next].id : nil
    }

    /// Copies the server's link. It contains the password or UUID, so it's marked as concealed:
    /// clipboard managers that follow the nspasteboard.org convention don't keep it in their history.
    private func copyLink(_ id: UUID) {
        guard let link = model.link(for: id) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(link, forType: .string)
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    private func importLinks() {
        let result = model.importLinks(NSPasteboard.general.string(forType: .string) ?? "")
        if let first = result.added.first {
            selection = first
        } else {
            AppDelegate.showImportAlert(result, window: NSApp.keyWindow)
        }
    }
}

/// Edits one server. Changes are saved as they're made; the password (or VLESS UUID) goes to the
/// Keychain when the field is left, so a half-typed one isn't tried against the server.
struct ServerForm: View {
    let model: AppModel
    let id: UUID
    @State private var draft: Server
    @State private var password: String
    @State private var saveError = false
    /// What's typed in the plugin's text fields, kept as typed (the options string would drop a
    /// half-typed "/" or ";").
    @State private var pluginText: [WritableKeyPath<PluginOptions, String>: String]
    /// The text field being edited. Every change (typed, picked or toggled) is saved as it's made, but the
    /// running engine only picks changes up when Return is pressed or the form is left: focus leaves its
    /// fields (moving between them doesn't count), another server or tab is shown, or the window closes.
    /// So a half-entered server is never tried.
    @FocusState private var editing: Field?
    private enum Field {
        case name, host, port, password, pluginHost, pluginPath, pluginOther, sni, publicKey, shortId, spiderX
    }

    init(model: AppModel, id: UUID) {
        self.model = model
        self.id = id
        _draft = State(initialValue: model.servers.first { $0.id == id } ?? Server())
        _password = State(initialValue: model.password(for: id))
        let options = PluginOptions((model.servers.first { $0.id == id } ?? Server()).pluginOptions)
        _pluginText = State(initialValue: [\.host: options.host, \.path: options.path, \.other: options.other])
    }

    var body: some View {
        Form {
            Section {
                Picker("Protocol", selection: $draft.proto) {
                    ForEach(ServerProtocol.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }

            Section {
                TextField(text: $draft.name, prompt: Text(verbatim: "Optional")) { Text("Name") }
                    .focused($editing, equals: .name)
                TextField(text: $draft.host, prompt: Text("Hostname or IP Address")) { Text("Server") }
                    .focused($editing, equals: .host)
                TextField("Port", value: $draft.port, format: .number.grouping(.never))
                    .focused($editing, equals: .port)
                SecureField(draft.proto == .vless ? "UUID" : "Password", text: $password)
                    .focused($editing, equals: .password)
                    .disabled(draft.proto == .shadowsocks && !Methods.needsPassword(draft.method))
                if saveError {
                    Label(
                        draft.proto == .vless
                            ? "Couldn’t Save the UUID to the Keychain" : "Couldn’t Save the Password to the Keychain",
                        systemImage: "xmark.octagon.fill"
                    )
                    .foregroundStyle(.red)
                }
                if draft.proto == .shadowsocks {
                    Picker("Encryption", selection: $draft.method) {
                        ForEach(choices(Methods.all, draft.method), id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                }
            }

            switch draft.proto {
            case .shadowsocks:
                Section {
                    Toggle("Use v2ray-plugin", isOn: $draft.plugin)
                    Group {
                        Picker("Mode", selection: plugin(\.mode)) {
                            ForEach(choices(PluginOptions.modes, pluginOptions.mode), id: \.self) {
                                Text(verbatim: PluginOptions.title($0)).tag($0)
                            }
                        }
                        Toggle("TLS", isOn: pluginOptions.mode == "quic" ? .constant(true) : plugin(\.tls))
                            .disabled(pluginOptions.mode == "quic")
                        TextField(text: pluginField(\.host), prompt: Text(verbatim: "example.com")) { Text("Host") }
                            .focused($editing, equals: .pluginHost)
                            .autocorrectionDisabled()
                        TextField(text: pluginField(\.path), prompt: Text(verbatim: "/")) { Text("Path") }
                            .focused($editing, equals: .pluginPath)
                            .autocorrectionDisabled()
                        Toggle("Multiplexing", isOn: plugin(\.mux))
                        TextField(text: pluginField(\.other), prompt: Text(verbatim: "Optional")) {
                            Text("Other Options")
                        }
                        .focused($editing, equals: .pluginOther)
                        .autocorrectionDisabled()
                    }
                    .disabled(!draft.plugin)
                } header: {
                    Text("Plugin")
                } footer: {
                    note(
                        "These must match the plugin settings on the server. QUIC always uses TLS. Other Options are passed to v2ray-plugin as they are, separated by semicolons."
                    )
                }
            case .vless:
                Section {
                    TextField(text: $draft.sni, prompt: Text(verbatim: "www.example.com")) { Text("Server Name") }
                        .focused($editing, equals: .sni)
                        .autocorrectionDisabled()
                    TextField("Public Key", text: $draft.publicKey)
                        .focused($editing, equals: .publicKey)
                        .autocorrectionDisabled()
                    TextField(text: $draft.shortId, prompt: Text(verbatim: "Optional")) { Text("Short ID") }
                        .focused($editing, equals: .shortId)
                        .autocorrectionDisabled()
                    Picker("Fingerprint", selection: $draft.fingerprint) {
                        ForEach(choices(VLESS.fingerprints, draft.fingerprint), id: \.self) {
                            Text(verbatim: $0).tag($0)
                        }
                    }
                    Picker("Flow", selection: $draft.flow) {
                        ForEach(choices(VLESS.flows, draft.flow), id: \.self) {
                            Text(verbatim: $0.isEmpty ? "None" : $0).tag($0)
                        }
                    }
                    TextField(text: $draft.spiderX, prompt: Text(verbatim: "Optional")) { Text("SpiderX") }
                        .focused($editing, equals: .spiderX)
                        .autocorrectionDisabled()
                } header: {
                    Text("REALITY")
                } footer: {
                    note("Copy these from the server’s REALITY settings, or import a vless:// link.")
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: draft) { _, new in
            var s = new
            s.port = min(65535, max(1, s.port))
            if s != new {
                draft = s
                return
            }
            model.updateServer(s)
        }
        // Return in any field, or leaving a field, finishes the edit.
        .onSubmit(finishEditing)
        .onChange(of: editing) { old, new in
            if old == .password { savePassword() }
            if old != nil && new == nil { model.commitEdits() }
        }
        .onDisappear(perform: finishEditing)
    }

    private var pluginOptions: PluginOptions { PluginOptions(draft.pluginOptions) }

    /// A binding to one v2ray-plugin setting, read from and written back to the options string.
    private func plugin<T>(_ key: WritableKeyPath<PluginOptions, T>) -> Binding<T> {
        Binding(
            get: { PluginOptions(draft.pluginOptions)[keyPath: key] },
            set: {
                var o = PluginOptions(draft.pluginOptions)
                o[keyPath: key] = $0
                draft.pluginOptions = o.string
            })
    }

    /// A plugin text field: shows what was typed, and writes it into the options string.
    private func pluginField(_ key: WritableKeyPath<PluginOptions, String>) -> Binding<String> {
        Binding(
            get: { pluginText[key] ?? "" },
            set: {
                pluginText[key] = $0
                var o = PluginOptions(draft.pluginOptions)
                o[keyPath: key] = $0
                draft.pluginOptions = o.string
            })
    }

    /// The standard choices, plus the current value if it is something else (e.g. from an imported link).
    private func choices(_ all: [String], _ current: String) -> [String] {
        all.contains(current) ? all : all + [current]
    }

    private func finishEditing() {
        savePassword()
        model.commitEdits()
    }

    private func savePassword() {
        saveError = !model.setPassword(password, for: id)
    }
}

// MARK: - General

struct GeneralPane: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Port") {
                    TextField("Port", value: $model.port, format: .number.grouping(.never))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                }
                Toggle("Allow Connections from Other Devices", isOn: $model.allowLAN)
            } header: {
                Text("Local Proxy")
            } footer: {
                note(lanNote)
            }

            Section {
                Toggle("Set as System Proxy", isOn: $model.systemProxy)
            } footer: {
                note("While Contrail is on, apps that use the system proxy settings go through it.")
            }

            Section {
                Toggle("Update Automatically", isOn: $model.autoUpdateRules)
                LabeledContent("Last Updated") {
                    HStack {
                        Text(verbatim: model.rulesStatus { $0.formatted(date: .abbreviated, time: .shortened) })
                            .foregroundStyle(model.rulesFailed ? .red : .secondary)
                        Button("Update Now") { model.updateRules() }
                            .disabled(model.rulesUpdating)
                    }
                }
            } header: {
                Text("Rule Lists")
            } footer: {
                note("Bypass China and GFW List Only use public lists of China IP ranges and domains, updated weekly.")
            }

            Section {
                Toggle("Launch at Login", isOn: $model.launchAtLogin)
            } footer: {
                note(Versions.app + "\n" + Versions.engines.joined(separator: " · "))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 12)
            }
        }
        .formStyle(.grouped)
    }

    private var lanNote: String {
        var s = "Contrail accepts SOCKS5 and HTTP connections on this port."
        if model.allowLAN {
            let ips = LocalAddresses.ipv4()
            s +=
                ips.isEmpty
                ? " Other devices on your network can connect to this Mac’s IP address."
                : " Other devices on your network can connect to \(ips.map { "\($0):\(model.port)" }.joined(separator: " or "))."
            s += " There’s no password, so anyone on the same network can use your server, including on public Wi-Fi."
        }
        return s
    }

}

/// This Mac's IPv4 addresses on its network interfaces (Wi-Fi, Ethernet).
enum LocalAddresses {
    static func ipv4() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                (Int32(ifa.ifa_flags) & IFF_UP) != 0, (Int32(ifa.ifa_flags) & IFF_LOOPBACK) == 0,
                String(cString: ifa.ifa_name).hasPrefix("en")
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                == 0
            {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
