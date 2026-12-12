import CryptoKit
import Foundation

struct SSHConnectionPaths: Sendable {
    var directory: String
    var controlSocket: String
    var configFile: String
    var askpassSocket: String
    var knownHosts: String
    var globalKnownHosts: String

    static func make(
        stateDirectory: String,
        endpoint: SSHEndpoint,
        id: String = UUID().uuidString
    ) -> SSHConnectionPaths {
        let digest = SHA256.hash(
            data: Data("\(endpoint.host):\(endpoint.port):\(endpoint.username):\(id)".utf8))
        let name = "c-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let directory = (stateDirectory as NSString).appendingPathComponent(name)
        return SSHConnectionPaths(
            directory: directory,
            controlSocket: (directory as NSString).appendingPathComponent("cm"),
            configFile: (directory as NSString).appendingPathComponent("cfg"),
            askpassSocket: (directory as NSString).appendingPathComponent("ap.sock"),
            knownHosts: (stateDirectory as NSString).appendingPathComponent("known_hosts"),
            globalKnownHosts: (stateDirectory as NSString).appendingPathComponent("global_hosts"))
    }

    func agentSocket(index: Int) -> String {
        (directory as NSString).appendingPathComponent("agent-\(index).sock")
    }
}
