import CryptoKit
import Foundation

/// What decides which traffic goes through the server: sslocal's ACL files (Shadowsocks servers)
/// and Xray's geoip.dat and geosite.dat (VLESS servers). The app bundle carries a copy of each;
/// updates are downloaded to ~/Library/Application Support/Contrail/{acl,geo} and take precedence.
enum RuleLists {
    static let names = ["chinalist", "gfwlist", "lanlist"]
    /// jsDelivr and its Fastly and G-Core mirrors first (they are often reachable where GitHub isn't), then GitHub.
    private static let jsDelivrHosts = ["cdn.jsdelivr.net", "fastly.jsdelivr.net", "gcore.jsdelivr.net"]
    private static let sources =
        jsDelivrHosts.map { "https://\($0)/gh/robertying/shadowsocks-acl@main/" }
        + ["https://raw.githubusercontent.com/robertying/shadowsocks-acl/main/"]
    static let geoNames = ["geoip.dat", "geosite.dat"]
    private static let geoSources =
        jsDelivrHosts.map { "https://\($0)/gh/Loyalsoldier/v2ray-rules-dat@release/" }
        + ["https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/"]
    static let maxAge: TimeInterval = 7 * 24 * 3600

    static let updatedFolder = AppFolders.support.appendingPathComponent("acl")
    private static let bundledFolder = Bundle.main.resourceURL!.appendingPathComponent("acl")
    private static let updatedGeoFolder = AppFolders.support.appendingPathComponent("geo")
    private static let bundledGeoFolder = Bundle.main.resourceURL!.appendingPathComponent("geo")

    /// Xray's asset folder: the downloaded data if both files are there, else the bundled copy.
    static var geoFolder: URL {
        let complete = geoNames.allSatisfy {
            FileManager.default.fileExists(atPath: updatedGeoFolder.appendingPathComponent($0).path)
        }
        return complete ? updatedGeoFolder : bundledGeoFolder
    }

    static func url(for routing: Routing) -> URL {
        let updated = updatedFolder.appendingPathComponent("\(routing.ruleList).acl")
        if FileManager.default.fileExists(atPath: updated.path) { return updated }
        return bundledFolder.appendingPathComponent("\(routing.ruleList).acl")
    }

    static var isStale: Bool {
        guard let updated = Prefs.rulesUpdated else { return true }
        return Date().timeIntervalSince(updated) > maxAge
    }

    struct UpdateResult {
        /// ACL names (e.g. "chinalist") whose content changed.
        var changedLists: Set<String> = []
        var geoChanged = false
        var failed = false
    }

    /// Updates the ACL files and the geo data independently, writing only files whose content changed.
    /// With `proxyPort` (Contrail is running), downloads go through Contrail's own local port first,
    /// then direct.
    static func update(proxyPort: Int?) async -> UpdateResult {
        var routes: [Route] = []
        if let proxyPort { routes.append(Route(name: "through Contrail", session: session(proxyPort: proxyPort))) }
        routes.append(Route(name: "direct", session: session(proxyPort: nil)))
        defer { routes.forEach { $0.session.finishTasksAndInvalidate() } }

        var result = UpdateResult()
        do { result.changedLists = try await updateACLs(routes) } catch { result.failed = true }
        do { result.geoChanged = try await updateGeo(routes) } catch { result.failed = true }
        return result
    }

    private struct Route {
        var name: String
        var session: URLSession
    }

    /// A session through Contrail's HTTP proxy on the local port, or a direct one that ignores the
    /// system proxy settings.
    private static func session(proxyPort: Int?) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = proxyPort.map(localProxy) ?? [:]
        return URLSession(configuration: config)
    }

    /// Tries each route, and each source on it, until `get` succeeds.
    private static func firstSuccess<T>(
        _ file: String, _ routes: [Route], _ bases: [String],
        _ get: (String, URLSession) async throws -> T
    ) async throws -> T {
        var lastError: Error = URLError(.badServerResponse)
        for route in routes {
            for base in bases {
                do {
                    let result = try await get(base, route.session)
                    Log.write("rules", "\(file) from \(URL(string: base)?.host ?? base) (\(route.name))")
                    return result
                } catch {
                    Log.write("rules", "\(file) from \(base) (\(route.name)) failed: \(error.localizedDescription)")
                    lastError = error
                }
            }
        }
        throw lastError
    }

    /// Installs the ACL files only if every one arrived and looks like a rule list.
    private static func updateACLs(_ routes: [Route]) async throws -> Set<String> {
        var downloaded: [String: Data] = [:]
        for name in names {
            let file = "\(name).acl"
            downloaded[name] = try await firstSuccess(file, routes, sources) { base, session in
                let data = try await fetch(base + file, session: session)
                guard valid(data) else { throw URLError(.cannotParseResponse) }
                return data
            }
        }
        try FileManager.default.createDirectory(at: updatedFolder, withIntermediateDirectories: true)
        var changed: Set<String> = []
        for (name, data) in downloaded {
            let current = updatedFolder.appendingPathComponent("\(name).acl")
            let inUse =
                FileManager.default.fileExists(atPath: current.path)
                ? current : bundledFolder.appendingPathComponent("\(name).acl")
            if (try? Data(contentsOf: inUse)) == data { continue }
            try data.write(to: current, options: .atomic)
            changed.insert(name)
        }
        Log.write(
            "rules",
            changed.isEmpty
                ? "ACL rule lists unchanged" : "ACL rule lists updated: \(changed.sorted().joined(separator: ", "))")
        return changed
    }

    /// Installs geoip.dat and geosite.dat only if both match the SHA-256 sums published with them.
    private static func updateGeo(_ routes: [Route]) async throws -> Bool {
        var downloaded: [String: Data] = [:]
        for name in geoNames {
            downloaded[name] = try await firstSuccess(name, routes, geoSources) { base, session in
                let data = try await fetch(base + name, session: session)
                let sums = String(
                    decoding: try await fetch(base + name + ".sha256sum", session: session), as: UTF8.self)
                let want = sums.split(whereSeparator: \.isWhitespace).first.map(String.init)?.lowercased() ?? ""
                let got = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard !want.isEmpty, want == got else { throw URLError(.cannotDecodeContentData) }
                return data
            }
        }
        let inUse = geoFolder
        if downloaded.allSatisfy({ (try? Data(contentsOf: inUse.appendingPathComponent($0.key))) == $0.value }) {
            Log.write("rules", "geoip.dat and geosite.dat unchanged")
            return false
        }
        try FileManager.default.createDirectory(at: updatedGeoFolder, withIntermediateDirectories: true)
        for (name, data) in downloaded {
            try data.write(to: updatedGeoFolder.appendingPathComponent(name), options: .atomic)
        }
        Log.write("rules", "geoip.dat and geosite.dat updated")
        return true
    }

    private static func fetch(_ url: String, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(from: URL(string: url)!)
        guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// An ACL file has at least one section header like "[bypass_list]".
    private static func valid(_ data: Data) -> Bool {
        String(decoding: data, as: UTF8.self).split(separator: "\n").contains { $0.hasPrefix("[") }
    }
}
