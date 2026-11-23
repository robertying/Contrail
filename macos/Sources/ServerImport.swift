import Foundation

/// Adds the servers in ss:// and vless:// links to a list, saving their secrets to the Keychain.
/// Shared by Import from Clipboard and `Contrail import`.
enum ServerImport {
    struct Result {
        var added: [UUID] = []
        var duplicates = 0
        var unsupportedPlugins: Set<String> = []
        var unsupportedMethods: Set<String> = []
        var unsupportedVLESS: Set<String> = []
        var invalid = 0
    }

    static func run(_ text: String, into servers: inout [Server]) -> Result {
        var result = Result()
        let (found, skipped) = ServerLink.parseAll(text)
        for f in skipped {
            switch f {
            case .invalid: result.invalid += 1
            case .unsupportedPlugin(let p): result.unsupportedPlugins.insert(p)
            case .unsupportedMethod(let m): result.unsupportedMethods.insert(m)
            case .unsupportedVLESS(let v): result.unsupportedVLESS.insert(v)
            }
        }
        for item in found {
            if servers.contains(where: {
                $0.sameEndpoint(as: item.server) && (Keychain.password(for: $0.id) ?? "") == item.password
            }) {
                result.duplicates += 1
                continue
            }
            servers.append(item.server)
            Keychain.setPassword(item.password, for: item.server.id, label: "Contrail (\(item.server.displayName))")
            result.added.append(item.server.id)
        }
        if !result.added.isEmpty { Log.write("app", "imported \(result.added.count) server(s)") }
        return result
    }
}
