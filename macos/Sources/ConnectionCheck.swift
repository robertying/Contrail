import Foundation

/// Checks that traffic actually gets through the server: fetches https://www.google.com/generate_204
/// (an empty page with status 204) through Contrail's local port. That address goes through the server
/// in every routing mode (it's never on a China list and always on the GFW List), and HTTPS makes it
/// an end-to-end check, not just the first hop.
enum ConnectionCheck {
    static let url = URL(string: "https://www.google.com/generate_204")!

    /// The round trip in milliseconds, or nil if the server can't be reached. Tries twice, so one
    /// dropped connection doesn't count as a failure.
    static func run(port: Int) async -> Int? {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = localProxy(port: port)
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for attempt in 1...2 {
            if Task.isCancelled { return nil }
            let start = Date()
            do {
                let (_, response) = try await session.data(
                    for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
                if (response as? HTTPURLResponse)?.statusCode == 204 {
                    return max(1, Int(Date().timeIntervalSince(start) * 1000))
                }
            } catch {
                if attempt == 2 { Log.write("check", "connection check failed: \(error.localizedDescription)") }
            }
        }
        return nil
    }
}

/// URLSession proxy settings that send HTTP and HTTPS requests through Contrail's local port.
func localProxy(port: Int) -> [AnyHashable: Any] {
    [
        kCFNetworkProxiesHTTPEnable as String: true,
        kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
        kCFNetworkProxiesHTTPPort as String: port,
        kCFNetworkProxiesHTTPSEnable as String: true,
        kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
        kCFNetworkProxiesHTTPSPort as String: port,
    ]
}
