import AppKit
import Observation
import ServiceManagement

/// The app's state: servers and settings (saved as they change), the engine, the system proxy and
/// the rule lists. The menu and the Settings window both read and change it.
@MainActor
@Observable
final class AppModel {
    var servers: [Server] = Prefs.servers {
        didSet { Prefs.servers = servers }
    }
    var selectedID: UUID? = Prefs.selected {
        didSet {
            Prefs.selected = selectedID
            if oldValue != selectedID { apply() }
        }
    }
    var enabled = Prefs.enabled {
        didSet {
            Prefs.enabled = enabled
            if oldValue != enabled {
                Log.write("app", enabled ? "turned on" : "turned off")
                apply()
            }
        }
    }
    var routing = Prefs.routing {
        didSet {
            Prefs.routing = routing
            if oldValue != routing { apply() }
        }
    }
    var systemProxy = Prefs.systemProxy {
        didSet {
            Prefs.systemProxy = systemProxy
            syncSystemProxy()
        }
    }
    var port = Prefs.port {
        didSet {
            let clamped = min(Prefs.portRange.upperBound, max(Prefs.portRange.lowerBound, port))
            if clamped != port {
                port = clamped
                return
            }
            Prefs.port = port
            if oldValue != port { apply() }
        }
    }
    var allowLAN = Prefs.allowLAN {
        didSet {
            Prefs.allowLAN = allowLAN
            if oldValue != allowLAN { apply() }
        }
    }
    var autoUpdateRules = Prefs.autoUpdateRules {
        didSet {
            Prefs.autoUpdateRules = autoUpdateRules
            if autoUpdateRules { updateRulesIfStale() }
        }
    }
    private(set) var rulesUpdated = Prefs.rulesUpdated
    private(set) var rulesUpdating = false
    private(set) var rulesFailed = false
    private(set) var state: Engine.State = .stopped

    enum Reachability: Equatable {
        case unknown
        case connected(ms: Int)
        case unreachable
    }
    /// Whether traffic gets through the server, from the latest connection check while running.
    private(set) var reachability = Reachability.unknown

    /// The server the Settings window should show; set when the menu opens it for a server.
    var settingsSelection: UUID?
    /// Called when the on/off state or status changes (the menu bar icon follows it).
    @ObservationIgnored var onStatusChange: (() -> Void)?

    @ObservationIgnored private let engine = Engine()
    @ObservationIgnored private var running: LaunchConfig?
    /// The port the system proxy was pointed at, while it is.
    @ObservationIgnored private var proxyPort: Int?
    @ObservationIgnored private var ruleTimer: Timer?
    @ObservationIgnored private var networkWatcher: NetworkWatcher?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var checkTimer: Timer?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?

    init() {
        if let id = selectedID, !servers.contains(where: { $0.id == id }) { selectedID = servers.first?.id }
        if selectedID == nil { selectedID = servers.first?.id }
        engine.onChange = { [weak self] in self?.engineChanged() }
    }

    func start() {
        // Clean up after a previous session that didn't quit normally.
        Engine.killLeftover()
        // After a crash the snapshot knows which port the proxy pointed at, even if the setting changed since.
        let leftover = SystemProxy.snapshotPort ?? port
        if SystemProxy.hasSnapshot || SystemProxy.pointsAt(port: leftover) { SystemProxy.disable(port: leftover) }

        apply()
        updateRulesIfStale()
        ruleTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateRulesIfStale() }
        }
        networkWatcher = NetworkWatcher { [weak self] in
            guard let self else { return }
            if let p = self.proxyPort {
                SystemProxy.enableOnNewServices(port: p)
            }
            if self.state == .running { self.checkConnection() }
        }
        // Timers that came due during sleep fire right at wake, often before the network is back.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.state == .running else { return }
                self.checkConnection()
            }
        }
    }

    func shutdown() {
        // Take over the system proxy first: stopping the engine would otherwise queue the restore in
        // the background, and the app could exit before it runs.
        let port = proxyPort
        proxyPort = nil
        engine.stopAndWait()
        if let port { SystemProxy.disable(port: port, wait: true) }
    }

    // MARK: Status

    var selectedServer: Server? { servers.first { $0.id == selectedID } }

    var isRunning: Bool { state == .running }

    var statusText: String {
        guard enabled else { return "Off" }
        guard selectedServer != nil else { return "No Server Selected" }
        switch state {
        case .stopped, .starting: return "Starting…"
        case .running:
            switch reachability {
            case .unknown: return "Connecting…"
            case .connected(let ms): return "Connected · \(ms) ms"
            case .unreachable: return "Can’t Reach Server"
            }
        case .failed(let text): return text
        }
    }

    var rulesStatusText: String {
        rulesStatus { "Updated \($0.formatted(date: .abbreviated, time: .omitted))" }
    }

    /// The rule lists' state, with `updated` describing the date of the last update.
    func rulesStatus(updated: (Date) -> String) -> String {
        if rulesUpdating { return "Updating…" }
        if rulesFailed { return "Update Failed" }
        guard let date = rulesUpdated else { return "Built-In Lists" }
        return updated(date)
    }

    var proxyAddress: String { "127.0.0.1:\(port)" }

    var terminalCommand: String {
        "export https_proxy=http://\(proxyAddress) http_proxy=http://\(proxyAddress) all_proxy=socks5h://\(proxyAddress)"
    }

    // MARK: Engine

    /// Starts, restarts or stops the engine to match the settings. Restarts only when something the
    /// engine uses changed (not, say, the server's name), or when it isn't running.
    func apply(force: Bool = false) {
        guard enabled, let server = selectedServer else {
            running = nil
            engine.stop()
            return
        }
        let config = LaunchConfig(
            server: server,
            secret: Keychain.password(for: server.id) ?? "",
            port: port,
            allowLAN: allowLAN,
            routing: routing,
            ruleList: RuleLists.url(for: routing),
            geoFolder: RuleLists.geoFolder)
        if !force && config == running && (state == .running || state == .starting) { return }
        running = config
        engine.start(config)
    }

    private func engineChanged() {
        state = engine.state
        syncSystemProxy()
        if state == .running {
            checkConnection()
        } else {
            checkTask?.cancel()
            checkTimer?.invalidate()
            checkTimer = nil
            reachability = .unknown
        }
        onStatusChange?()
    }

    /// Checks that traffic gets through the server, then schedules the next check. The previous
    /// result stays shown while it runs.
    func checkConnection() {
        checkTask?.cancel()
        checkTimer?.invalidate()
        checkTimer = nil
        let port = port
        checkTask = Task { @MainActor in
            let ms = await ConnectionCheck.run(port: port)
            guard !Task.isCancelled, state == .running else { return }
            let result: Reachability = ms.map { .connected(ms: $0) } ?? .unreachable
            if (result == .unreachable) != (reachability == .unreachable) || reachability == .unknown {
                Log.write("check", ms.map { "server reachable (\($0) ms)" } ?? "server not reachable")
            }
            reachability = result
            onStatusChange?()
            // Every 5 minutes, or after 30 seconds following a failure: one often comes from the network
            // settling (after waking or switching networks) and shouldn't stay shown for long.
            scheduleCheck(after: result == .unreachable ? 30 : 300)
        }
    }

    private func scheduleCheck(after seconds: TimeInterval) {
        checkTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.checkConnection() }
        }
    }

    /// Points the system proxy at Contrail while the engine is up. During a restart on the same port
    /// it stays in place, so apps don't briefly go direct; it is restored if the engine stops or
    /// can't start, or before the port changes.
    private func syncSystemProxy() {
        let want: Int?
        switch state {
        case .running: want = systemProxy ? port : nil
        case .starting: want = systemProxy && proxyPort == port ? port : nil
        case .stopped, .failed: want = nil
        }
        guard want != proxyPort else { return }
        if let old = proxyPort { SystemProxy.disable(port: old) }
        if let new = want { SystemProxy.enable(port: new) }
        proxyPort = want
    }

    // MARK: Servers

    @discardableResult
    func addServer() -> UUID {
        let s = Server()
        servers.append(s)
        if selectedID == nil { selectedID = s.id }
        return s.id
    }

    func removeServer(_ id: UUID) {
        guard let i = servers.firstIndex(where: { $0.id == id }) else { return }
        Keychain.delete(id)
        servers.remove(at: i)
        if selectedID == id { selectedID = servers.first?.id }
    }

    /// Saves an edit. The engine picks it up when the edit is finished (`commitEdits`), not per keystroke.
    func updateServer(_ server: Server) {
        guard let i = servers.firstIndex(where: { $0.id == server.id }), servers[i] != server else { return }
        servers[i] = server
    }

    /// Applies finished edits to the running engine; restarts only if the server in use changed in a
    /// way the engine cares about.
    func commitEdits() {
        if enabled { apply() }
    }

    func password(for id: UUID) -> String { Keychain.password(for: id) ?? "" }

    /// Returns false if the Keychain refused.
    @discardableResult
    func setPassword(_ password: String, for id: UUID) -> Bool {
        guard password != self.password(for: id) else { return true }
        let name = servers.first { $0.id == id }?.displayName ?? "Server"
        return Keychain.setPassword(password, for: id, label: "Contrail (\(name))")
    }

    func link(for id: UUID) -> String? {
        guard let s = servers.first(where: { $0.id == id }) else { return nil }
        return ServerLink.make(s, password: password(for: id))
    }

    func importLinks(_ text: String) -> ServerImport.Result {
        var list = servers
        let result = ServerImport.run(text, into: &list)
        servers = list
        if selectedID == nil, let first = result.added.first { selectedID = first }
        return result
    }

    /// Picks up servers added by `Contrail import` while the app runs.
    func reloadServers() {
        servers = Prefs.servers
        if selectedID == nil || !servers.contains(where: { $0.id == selectedID }) {
            selectedID = Prefs.selected ?? servers.first?.id
        }
        apply()
    }

    // MARK: Rule lists

    func updateRules() {
        guard !rulesUpdating else { return }
        rulesUpdating = true
        rulesFailed = false
        Task { @MainActor in
            // Right after launch the engine may still be starting; give it a moment so the
            // download can go through it.
            for _ in 0..<30 where enabled && state == .starting {
                try? await Task.sleep(for: .milliseconds(500))
            }
            // Whatever arrives is installed; a part that failed is tried again next time.
            let result = await RuleLists.update(proxyPort: state == .running ? port : nil)
            if result.failed {
                rulesFailed = true
            } else {
                Prefs.rulesUpdated = Date()
                rulesUpdated = Prefs.rulesUpdated
            }
            // The engines read the data at startup, so restart only if the running engine's data changed
            // (open connections drop on a restart).
            if enabled, let server = selectedServer {
                let affected =
                    server.proto == .shadowsocks ? result.changedLists.contains(routing.ruleList) : result.geoChanged
                if affected { apply(force: true) }
            }
            rulesUpdating = false
        }
    }

    private func updateRulesIfStale() {
        if autoUpdateRules && RuleLists.isStale { updateRules() }
    }

    // MARK: Launch at Login

    var launchAtLogin: Bool {
        get {
            _ = launchAtLoginToken
            return SMAppService.mainApp.status == .enabled
        }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Log.write("app", "launch at login change failed: \(error)")
                let a = NSAlert(error: error)
                a.messageText = "Couldn’t Change Launch at Login"
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
            }
            launchAtLoginToken += 1
        }
    }
    /// Lets views observe launchAtLogin, which lives in ServiceManagement rather than here.
    private var launchAtLoginToken = 0
}
