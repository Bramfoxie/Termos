import CryptoKit
import Foundation

/// Runtime layout of one connection. Every ssh process runs with `directory`
/// as its working directory and names its sockets and configs relative to it,
/// so the length of the state root never reaches the socket address limit and
/// the root never appears in an ssh option, where `${}` and `%` would expand.
struct SSHConnectionPaths: Sendable {
    static let controlSocketName = "m"
    static let slaveConfigName = "scfg"

    var directory: String
    var knownHosts: String

    var controlSocket: String { path(Self.controlSocketName) }
    var slaveConfigFile: String { path(Self.slaveConfigName) }

    func path(_ name: String) -> String { directory + "/" + name }

    static func agentSocketName(tag: String) -> String { "g-" + tag }

    static func make(
        stateDirectory: String,
        endpoint: SSHEndpoint,
        id: String = UUID().uuidString
    ) -> SSHConnectionPaths {
        let digest = SHA256.hash(
            data: Data("\(endpoint.host):\(endpoint.port):\(endpoint.username):\(id)".utf8))
        let short = Data(digest.prefix(12)).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        return SSHConnectionPaths(
            directory: (stateDirectory as NSString).appendingPathComponent("c-\(short)"),
            knownHosts: (stateDirectory as NSString).appendingPathComponent("kh"))
    }
}
