import Foundation
import Network
import SystemConfiguration

/// Points the HTTP, HTTPS and SOCKS proxy settings of every enabled network service at the local
/// port, using networksetup, and puts each service's own settings back afterwards.
///
/// Before changing a service, its proxy settings and bypass list are saved to a snapshot file, so
/// they can be restored exactly even after a crash. Contrail's local-network entries are added to
/// the service's bypass list rather than replacing it. Only services still pointing at Contrail are
/// restored, so a change made in the meantime is left alone. Work runs on one serial queue, in order.
enum SystemProxy {
    private static let queue = DispatchQueue(label: "io.ruiying.Contrail.systemproxy")
    static let host = "127.0.0.1"
    static let localBypass = [
        "localhost", "127.0.0.1", "::1", "*.local", "169.254/16",
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
    ]
    static var snapshotURL = AppFolders.support.appendingPathComponent("proxy-snapshot.json")
    /// Runs networksetup with the arguments and returns its output (replaceable in tests).
    nonisolated(unsafe) static var networksetup: ([String]) -> String = run

    struct Proxy: Codable, Equatable {
        var enabled: Bool
        var server: String
        var port: Int
    }

    /// One service's settings before Contrail changed them.
    struct Saved: Codable, Equatable {
        var web: Proxy
        var secure: Proxy
        var socks: Proxy
        var bypass: [String]
    }

    struct Snapshot: Codable {
        var port: Int
        var services: [String: Saved] = [:]
    }

    private static let kinds: [(get: String, set: String, state: String, path: WritableKeyPath<Saved, Proxy>)] = [
        ("-getwebproxy", "-setwebproxy", "-setwebproxystate", \.web),
        ("-getsecurewebproxy", "-setsecurewebproxy", "-setsecurewebproxystate", \.secure),
        ("-getsocksfirewallproxy", "-setsocksfirewallproxy", "-setsocksfirewallproxystate", \.socks),
    ]

    static func enable(port: Int) {
        queue.async { apply(port: port) }
    }

    /// After a network change: points services that appeared since at Contrail, leaving the others.
    static func enableOnNewServices(port: Int) {
        queue.async { apply(port: port, onlyNew: true) }
    }

    /// Restores the services that still point at this port, leaving any other proxy setting alone.
    static func disable(port: Int, wait: Bool = false) {
        if wait { queue.sync { restore(port: port) } } else { queue.async { restore(port: port) } }
    }

    /// Whether a snapshot is waiting to be restored (Contrail ended without restoring).
    static var hasSnapshot: Bool { FileManager.default.fileExists(atPath: snapshotURL.path) }

    /// The port a leftover snapshot was taken for (after a crash), if there is one.
    static var snapshotPort: Int? { loadSnapshot()?.port }

    /// Whether the current system proxy is this app's, read without running networksetup.
    static func pointsAt(port: Int) -> Bool {
        guard let p = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
        func on(_ enable: CFString, _ h: CFString, _ pt: CFString) -> Bool {
            (p[enable as String] as? Int) == 1 && (p[h as String] as? String) == host
                && (p[pt as String] as? Int) == port
        }
        return on(kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort)
            || on(kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort)
            || on(kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy, kSCPropNetProxiesSOCKSPort)
    }

    // MARK: - Work on the queue

    /// Points every enabled service at Contrail, saving each one's own settings first. With `onlyNew`
    /// (after a network change), services already handled are left as they are, so changes made to
    /// them in the meantime stay.
    static func apply(port: Int, onlyNew: Bool = false) {
        var snapshot = loadSnapshot() ?? Snapshot(port: port)
        if snapshot.port != port { snapshot = Snapshot(port: port) }
        var changed: [String] = []
        for s in enabledServices() {
            if onlyNew && snapshot.services[s] != nil { continue }
            // Save the service's own settings once; a service already pointing at Contrail (after a
            // crash that lost the snapshot) is saved as having no proxy.
            if snapshot.services[s] == nil {
                var saved = read(s)
                for k in kinds where isOurs(saved[keyPath: k.path], port: port) {
                    saved[keyPath: k.path] = Proxy(enabled: false, server: "", port: 0)
                }
                snapshot.services[s] = saved
                saveSnapshot(snapshot)
            }
            for k in kinds { _ = networksetup([k.set, s, host, "\(port)"]) }
            setBypass(s, merged(snapshot.services[s]!.bypass))
            changed.append(s)
        }
        if !changed.isEmpty {
            Log.write("proxy", "system proxy set to \(host):\(port) on \(changed.joined(separator: ", "))")
        }
    }

    /// Puts back each service's own settings, but only the parts that still point at Contrail (and the
    /// bypass list only if it's still Contrail's), so changes made while Contrail was on stay. Covers
    /// services disabled in the meantime too.
    static func restore(port: Int) {
        let snapshot = loadSnapshot()
        let all = Set(allServices())
        let names = Set(enabledServices()).union((snapshot?.services.keys).map(Array.init) ?? []).intersection(all)
        var restored: [String] = []
        var cleared: [String] = []
        for s in names.sorted() {
            let current = read(s)
            let ours = kinds.filter { isOurs(current[keyPath: $0.path], port: port) }
            if ours.isEmpty { continue }
            if let snapshot, snapshot.port == port, let saved = snapshot.services[s] {
                for k in ours {
                    let p = saved[keyPath: k.path]
                    if !p.server.isEmpty && p.port > 0 {
                        _ = networksetup([k.set, s, p.server, "\(p.port)"])
                        if !p.enabled { _ = networksetup([k.state, s, "off"]) }
                    } else {
                        _ = networksetup([k.state, s, "off"])
                    }
                }
                if current.bypass == merged(saved.bypass) { setBypass(s, saved.bypass) }
                restored.append(s)
            } else {
                // No saved settings for this service: just turn Contrail's proxies off.
                for k in ours { _ = networksetup([k.state, s, "off"]) }
                cleared.append(s)
            }
        }
        try? FileManager.default.removeItem(at: snapshotURL)
        if !restored.isEmpty {
            Log.write("proxy", "system proxy settings restored on \(restored.joined(separator: ", "))")
        }
        if !cleared.isEmpty { Log.write("proxy", "system proxy turned off on \(cleared.joined(separator: ", "))") }
    }

    /// The service's own bypass entries first, then Contrail's local-network entries it lacks.
    static func merged(_ own: [String]) -> [String] {
        own + localBypass.filter { !own.contains($0) }
    }

    // MARK: - networksetup

    private static func read(_ service: String) -> Saved {
        func proxy(_ get: String) -> Proxy {
            var fields: [String: String] = [:]
            for line in networksetup([get, service]).split(separator: "\n") {
                let kv = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2 { fields[kv[0]] = kv[1] }
            }
            return Proxy(
                enabled: fields["Enabled"] == "Yes", server: fields["Server"] ?? "",
                port: Int(fields["Port"] ?? "") ?? 0)
        }
        // One entry per line, or a sentence like "There aren't any bypass domains set on Wi-Fi."
        let bypass = networksetup(["-getproxybypassdomains", service])
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.contains(" ") }
        return Saved(
            web: proxy("-getwebproxy"), secure: proxy("-getsecurewebproxy"),
            socks: proxy("-getsocksfirewallproxy"), bypass: bypass)
    }

    private static func setBypass(_ service: String, _ list: [String]) {
        // "Empty" is networksetup's way to clear the list.
        _ = networksetup(["-setproxybypassdomains", service] + (list.isEmpty ? ["Empty"] : list))
    }

    private static func isOurs(_ p: Proxy, port: Int) -> Bool {
        p.enabled && p.server == host && p.port == port
    }

    /// Network service names, skipping disabled ones (listed with a leading "*").
    private static func enabledServices() -> [String] {
        serviceList().filter { !$0.hasPrefix("*") }
    }

    /// All network service names, disabled ones included (without their "*").
    private static func allServices() -> [String] {
        serviceList().map { $0.hasPrefix("*") ? String($0.dropFirst()) : $0 }
    }

    private static func serviceList() -> [String] {
        networksetup(["-listallnetworkservices"])
            .split(separator: "\n")
            .dropFirst()  // "An asterisk (*) denotes that a network service is disabled."
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func loadSnapshot() -> Snapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    private static func saveSnapshot(_ snapshot: Snapshot) {
        do {
            try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
        } catch {
            Log.write("proxy", "could not save the proxy settings snapshot: \(error.localizedDescription)")
        }
    }

    @discardableResult
    private static func run(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do {
            try p.run()
        } catch {
            Log.write("proxy", "networksetup failed to run: \(error.localizedDescription)")
            return ""
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        if p.terminationStatus != 0 || text.contains("Error") || text.contains("requires admin") {
            Log.write(
                "proxy", "networksetup \(args.first ?? ""): \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return text
    }
}

/// Calls back (on the main queue) when the network changes: an interface comes or goes (a new
/// Ethernet adapter or VPN, so the system proxy can be applied to any new service), the connection
/// drops or returns, or the gateway changes (joining another Wi-Fi network on the same interface).
final class NetworkWatcher {
    private let monitor = NWPathMonitor()
    private var last: [String] = []
    private var pending: DispatchWorkItem?

    init(onChange: @escaping () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            let signature =
                path.availableInterfaces.map(\.name).sorted()
                + ["\(path.status)"] + path.gateways.map { "\($0)" }.sorted()
            DispatchQueue.main.async {
                guard let self, signature != self.last else { return }
                let first = self.last.isEmpty
                self.last = signature
                if first { return }
                self.pending?.cancel()
                let item = DispatchWorkItem(block: onChange)
                self.pending = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: item)
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.ruiying.Contrail.network"))
    }

    deinit { monitor.cancel() }
}
