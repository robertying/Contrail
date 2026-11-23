import Foundation

/// Appends to ~/Library/Logs/Contrail/contrail.log, including the engine's own output.
enum Log {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Contrail")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("contrail.log")
    }()
    private static let lock = NSLock()
    // Only touched while holding `lock`.
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var written = 0
    private static let format: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static let hostPattern = try! NSRegularExpression(
        pattern:
            #"(?<![\w.-])(?:(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}|\d{1,3}(?:\.\d{1,3}){3}|\[[0-9a-f]*:[0-9a-f:]*\])(?::\d{1,5})?(?![\w.-])"#,
        options: [.caseInsensitive])

    /// The line with domain names and IP addresses (except local ones) replaced by "…".
    static func redactingHosts(_ line: String) -> String {
        let ns = line as NSString
        var result = ""
        var last = 0
        for m in hostPattern.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            let host = ns.substring(with: m.range)
            if host.hasPrefix("127.") || host.hasPrefix("0.0.0.0") || host.hasPrefix("localhost")
                || host.hasPrefix("[::1]")
            {
                continue
            }
            result += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + "…"
            last = m.range.location + m.range.length
        }
        return result + ns.substring(from: last)
    }

    static func write(_ module: String, _ message: String) {
        lock.lock()
        defer { lock.unlock() }
        if handle == nil { open() }
        let line = Data("\(format.string(from: Date())) [\(module)] \(message)\n".utf8)
        handle?.write(line)
        written += line.count
        // Keeps one previous log once the current one passes 1 MB.
        if written > 1_000_000 {
            try? handle?.close()
            handle = nil
            let old = url.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
    }

    private static func open() {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }
}
