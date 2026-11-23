import Darwin
import Foundation

/// What the engine is started with. A change to any of it means a restart; the server's name and other
/// display-only details don't count.
struct LaunchConfig: Equatable {
    var server: Server
    /// The Shadowsocks password or the VLESS UUID.
    var secret: String
    var port: Int
    var allowLAN: Bool
    var routing: Routing
    /// sslocal's ACL file for the routing mode.
    var ruleList: URL
    /// The folder with Xray's geoip.dat and geosite.dat.
    var geoFolder: URL

    static func == (a: LaunchConfig, b: LaunchConfig) -> Bool {
        a.server.engineSettings == b.server.engineSettings && a.secret == b.secret && a.port == b.port
            && a.allowLAN == b.allowLAN && a.routing == b.routing && a.ruleList == b.ruleList
            && a.geoFolder == b.geoFolder
    }
}

/// Runs the engine for the selected server, the bundled sslocal (with v2ray-plugin) for Shadowsocks
/// or Xray for VLESS, and tracks whether it is up.
@MainActor
final class Engine {
    enum State: Equatable {
        case stopped, starting, running
        /// The text is the full status line, e.g. "Couldn’t Start: …".
        case failed(String)
    }

    private(set) var state: State = .stopped {
        didSet {
            guard state != oldValue else { return }
            if case .failed(let text) = state { Log.write("engine", text) }
            onChange?()
        }
    }
    var onChange: (() -> Void)?

    private var process: Process?
    private var config: LaunchConfig?
    /// Bumped on every start and stop, so callbacks from an older process are ignored.
    private var generation = 0
    private var restarts: [Date] = []

    nonisolated static let sslocal = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/sslocal")
    nonisolated static let plugin = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/v2ray-plugin")
    nonisolated static let xray = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/xray")
    nonisolated private static let pidFile = AppFolders.support.appendingPathComponent("engine.pid")

    func start(_ config: LaunchConfig) {
        self.config = config
        restarts = []
        launch()
    }

    func stop() {
        generation += 1
        config = nil
        let old = process
        process = nil
        if let old { Self.terminate(old) }
        state = .stopped
    }

    /// For quitting: stop and give the engine a moment to close its port (and sslocal its plugin).
    func stopAndWait() {
        let old = process
        stop()
        guard let old else { return }
        for _ in 0..<30 where old.isRunning { usleep(100_000) }
        if old.isRunning { kill(old.processIdentifier, SIGKILL) }
    }

    /// Stops a copy left running by a previous session that ended without cleaning up.
    static func killLeftover() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return }
        try? FileManager.default.removeItem(at: pidFile)
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let ours = [sslocal, xray].map { $0.resolvingSymlinksInPath().path }
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, ours.contains(String(cString: buf)) else { return }
        Log.write(
            "engine", "stopping leftover \(URL(fileURLWithPath: String(cString: buf)).lastPathComponent) (pid \(pid))")
        kill(pid, SIGTERM)
        // Wait for it to let go of the port before the new engine checks it.
        for _ in 0..<30 where kill(pid, 0) == 0 { usleep(100_000) }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    /// Stops bundled v2ray-plugin processes whose sslocal is gone (sslocal stops the plugin when it
    /// exits normally, but not when it is killed outright).
    nonisolated static func killOrphanedPlugins() {
        let path = plugin.resolvingSymlinksInPath().path
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(count) * 2)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        for pid in pids.prefix(Int(max(0, n))) where pid > 0 {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0,
                info.pbi_ppid == 1
            else { continue }
            var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, String(cString: buf) == path else { continue }
            Log.write("engine", "stopping orphaned v2ray-plugin (pid \(pid))")
            kill(pid, SIGTERM)
        }
    }

    // MARK: -

    private func launch() {
        generation += 1
        let gen = generation
        let old = process
        process = nil
        if let old { Self.terminate(old) }
        state = .starting
        Task { @MainActor in
            if let old { await Self.waitForExit(old) }
            await Task.detached { Self.killOrphanedPlugins() }.value
            guard gen == generation, let config else { return }
            await run(config, gen)
        }
    }

    /// What to run for a server: executable, arguments, environment, config for standard input,
    /// and the output line that means it is listening.
    private struct Launch {
        var tag: String
        var executable: URL
        var arguments: [String]
        var environment: [String: String] = [:]
        var input: Data?
        var ready: @Sendable (String) -> Bool
        var summary: String
    }

    private func launchSpec(_ c: LaunchConfig, bind: String) throws -> Launch {
        let s = c.server
        switch s.proto {
        case .shadowsocks:
            var args = [
                "-b", "\(bind):\(c.port)", "-U", "--log-without-time",
                "-s", s.address, "-m", s.method, "--acl", c.ruleList.path,
            ]
            if s.plugin {
                args += [
                    "--plugin", Self.plugin.path, "--plugin-opts",
                    Self.pluginOptions(s.pluginOptions, serverHost: s.trimmedHost),
                ]
            }
            return Launch(
                tag: "sslocal", executable: Self.sslocal, arguments: args,
                environment: ["SS_SERVER_PASSWORD": c.secret],
                ready: { $0.contains("TCP listening on") },
                summary: "\(s.method)\(s.plugin ? ", v2ray-plugin" : ""), rules \(c.ruleList.lastPathComponent)")
        case .vless:
            // The config, with the UUID, goes in through standard input, never to disk.
            let config = try XrayConfig.make(server: s, uuid: c.secret, bind: bind, port: c.port, routing: c.routing)
            return Launch(
                tag: "xray", executable: Self.xray, arguments: ["run", "-c", "stdin:"],
                environment: ["XRAY_LOCATION_ASSET": c.geoFolder.path], input: config,
                ready: { $0.contains("core: Xray") && $0.contains("started") },
                summary: "VLESS REALITY, \(c.routing.title)")
        }
    }

    private func run(_ c: LaunchConfig, _ gen: Int) async {
        let s = c.server
        if s.trimmedHost.isEmpty {
            state = .failed("Couldn’t Start: No Server Address")
            return
        }
        switch s.proto {
        case .shadowsocks where Methods.needsPassword(s.method) && c.secret.isEmpty:
            state = .failed("Couldn’t Start: No Password for \(s.displayName)")
            return
        case .vless where c.secret.trimmingCharacters(in: .whitespaces).isEmpty:
            state = .failed("Couldn’t Start: No UUID for \(s.displayName)")
            return
        case .vless
        where s.sni.trimmingCharacters(in: .whitespaces).isEmpty
            || s.publicKey.trimmingCharacters(in: .whitespaces).isEmpty:
            state = .failed("Couldn’t Start: Missing REALITY Settings")
            return
        default:
            break
        }
        let bind = c.allowLAN ? "0.0.0.0" : "127.0.0.1"
        let free = await Task.detached { Self.portAvailable(bind: bind, port: c.port) }.value
        guard gen == generation else { return }
        if !free {
            Log.write("engine", "port \(c.port) is in use")
            state = .failed("Port \(c.port) Is in Use")
            return
        }

        let spec: Launch
        do {
            spec = try launchSpec(c, bind: bind)
        } catch {
            state = .failed("Couldn’t Start: \(error.localizedDescription)")
            return
        }
        var env = ProcessInfo.processInfo.environment
        env.merge(spec.environment) { $1 }

        let p = Process()
        p.executableURL = spec.executable
        p.arguments = spec.arguments
        p.environment = env
        p.currentDirectoryURL = AppFolders.support
        let tail = OutputTail(tag: spec.tag, ready: spec.ready)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let input = Pipe()
        p.standardInput = spec.input == nil ? FileHandle.nullDevice : input
        pipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil } else { tail.append(data) }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in self?.exited(gen: gen, code: code, line: tail.summary) }
        }

        Log.write(
            spec.tag, "starting: \(s.displayName) (\(s.address), \(spec.summary)), listening on \(bind):\(c.port)")
        do {
            try p.run()
        } catch {
            Log.write(spec.tag, "could not launch: \(error.localizedDescription)")
            state = .failed("Couldn’t Start: \(error.localizedDescription)")
            return
        }
        if let data = spec.input {
            let h = input.fileHandleForWriting
            try? h.write(contentsOf: data)
            try? h.close()
        }
        process = p
        try? "\(p.processIdentifier)\n".write(to: Self.pidFile, atomically: true, encoding: .utf8)

        // Up once it says it's listening (probing the port would log an error in sslocal).
        // Loading large rule lists takes a moment.
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(100))
            guard gen == generation, p.isRunning else { return }
            if tail.listening {
                state = .running
                return
            }
        }
        guard gen == generation else { return }
        Log.write(spec.tag, "not listening after 10 seconds; stopping it")
        process = nil
        Self.terminate(p)
        state = .failed("Couldn’t Start: Not Listening on Port \(c.port)")
    }

    private func exited(gen: Int, code: Int32, line: String) {
        guard gen == generation else { return }
        Log.write("engine", "exited with status \(code)")
        process = nil
        try? FileManager.default.removeItem(at: Self.pidFile)
        let reason = line.isEmpty ? "Exited with Status \(code)" : line
        switch state {
        case .starting:
            state = .failed("Couldn’t Start: \(reason)")
        case .running:
            // Unexpected exit: try again a few times before giving up.
            let now = Date()
            restarts = restarts.filter { now.timeIntervalSince($0) < 300 }
            guard restarts.count < 3 else {
                state = .failed("Stopped: \(reason)")
                return
            }
            restarts.append(now)
            state = .starting
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard gen == generation, config != nil else { return }
                launch()
            }
        default:
            break
        }
    }

    /// The user's plugin options as v2ray-plugin gets them: with its per-connection access log turned off
    /// (it would fill the log with a line for every connection), and with TLS (or QUIC, which uses TLS)
    /// but no host, the server's own hostname as the host. v2ray-plugin would otherwise use
    /// "cloudfront.com" as the TLS server name, where other clients use the server address.
    nonisolated static func pluginOptions(_ options: String, serverHost: String) -> String {
        var parsed = PluginOptions(options)
        if (parsed.tls || parsed.mode == "quic") && parsed.host.trimmingCharacters(in: .whitespaces).isEmpty
            && !serverHost.isEmpty && Int(serverHost.replacingOccurrences(of: ".", with: "")) == nil
            && !serverHost.contains(":")
        {
            parsed.host = serverHost
        }
        let opts = parsed.string
        let keys = opts.split(separator: ";").map { $0.split(separator: "=").first.map(String.init) ?? "" }
        if keys.contains("disableAccessLog") { return opts }
        return opts.isEmpty ? "disableAccessLog" : "\(opts);disableAccessLog"
    }

    private static func terminate(_ p: Process) {
        p.terminationHandler = nil
        if p.isRunning { p.terminate() }
        try? FileManager.default.removeItem(at: pidFile)
    }

    private static func waitForExit(_ p: Process) async {
        for _ in 0..<30 where p.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if p.isRunning {
            kill(p.processIdentifier, SIGKILL)
            for _ in 0..<10 where p.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        }
    }

    /// Whether the engine can have the port: nothing answers on 127.0.0.1 (the address the system proxy
    /// uses, even if another app listens on a different address there), and binding works.
    nonisolated static func portAvailable(bind: String, port: Int) -> Bool {
        if answers(port: port) { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr(bind)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// Whether something accepts connections on 127.0.0.1:port.
    nonisolated private static func answers(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

/// Copies the engine's output to the log and keeps the line that best explains an exit.
private final class OutputTail: @unchecked Sendable {
    private let tag: String
    private let ready: @Sendable (String) -> Bool
    private let lock = NSLock()
    private var partial = Data()
    private var last = ""
    private var lastError = ""
    private var sawListening = false
    /// Rust prints a panic's message on the line after "panicked at file:line:col:".
    private var panicMessageNext = false

    init(tag: String, ready: @escaping @Sendable (String) -> Bool) {
        self.tag = tag
        self.ready = ready
    }

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        partial.append(data)
        while let nl = partial.firstIndex(of: 0x0A) {
            let line = String(decoding: partial[partial.startIndex..<nl], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            partial.removeSubrange(partial.startIndex...nl)
            guard !line.isEmpty else { continue }
            // Engine output names the sites being visited (in connection errors); keep them out of the log.
            let shown = Log.redactingHosts(line)
            Log.write(tag, shown)
            if ready(line) {
                sawListening = true
                // Errors before the engine was ready (such as a DNS setup warning) don't explain a later exit.
                lastError = ""
            }
            if line.hasPrefix("note: run with") { continue }
            let message = Self.strip(shown)
            if panicMessageNext {
                panicMessageNext = false
                lastError = message
            } else if line.contains("panicked at ") && line.hasSuffix(":") {
                panicMessageNext = true
                continue
            } else if line.hasPrefix("ERROR") || line.contains("panicked") || line.lowercased().contains("error") {
                lastError = message
            }
            last = message
        }
    }

    var listening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sawListening
    }

    var summary: String {
        lock.lock()
        defer { lock.unlock() }
        let s = lastError.isEmpty ? last : lastError
        return s.count > 120 ? String(s.prefix(117)) + "…" : s
    }

    /// Drops the level and time prefixes (sslocal's "ERROR ", Xray's "2026/01/02 03:04:05.000000 [Error] ")
    /// and Rust's panic boilerplate.
    private static func strip(_ line: String) -> String {
        var s = line
        if let r = s.range(of: #"^\d{4}/\d{2}/\d{2} [\d:.]+ (\[\w+\] )?"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        for level in ["TRACE ", "DEBUG ", "INFO ", "WARN ", "ERROR "] where s.hasPrefix(level) {
            s = String(s.dropFirst(level.count)).trimmingCharacters(in: .whitespaces)
        }
        if let r = s.range(of: "panicked at ") {
            // thread 'main' panicked at src/…: message
            let after = s[r.upperBound...]
            if let colon = after.range(of: ": ") { s = String(after[colon.upperBound...]) }
        }
        return s
    }
}

enum AppFolders {
    /// ~/Library/Application Support/Contrail
    static let support: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contrail")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}
