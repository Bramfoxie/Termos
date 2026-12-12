import CryptoKit
import Foundation

struct SSHConnectionPaths: Sendable {
    static let maxControlSocketLength = 86

    var directory: String
    var socketDirectory: String
    var controlSocket: String
    var configFile: String
    var slaveConfigFile: String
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
        let short = digest.prefix(3).map { String(format: "%02x", $0) }.joined()
        let directory = (stateDirectory as NSString).appendingPathComponent("c-\(short)")
        let sockets = (stateDirectory as NSString).appendingPathComponent("s")
        return SSHConnectionPaths(
            directory: directory,
            socketDirectory: sockets,
            controlSocket: (sockets as NSString).appendingPathComponent("cm-\(short)"),
            configFile: (directory as NSString).appendingPathComponent("cfg"),
            slaveConfigFile: (directory as NSString).appendingPathComponent("scfg"),
            askpassSocket: (sockets as NSString).appendingPathComponent("ap-\(short)"),
            knownHosts: (stateDirectory as NSString).appendingPathComponent("kh"),
            globalKnownHosts: (stateDirectory as NSString).appendingPathComponent("gh"))
    }

    func agentSocket(index: Int) -> String {
        let short = (controlSocket as NSString).lastPathComponent.dropFirst(3)
        return (socketDirectory as NSString).appendingPathComponent("ag-\(short)-\(index)")
    }
}
