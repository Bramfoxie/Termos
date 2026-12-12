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
        let short = Data(digest.prefix(12)).base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        let directory = (stateDirectory as NSString).appendingPathComponent("c-\(short)")
        let sockets = directory
        return SSHConnectionPaths(
            directory: directory,
            socketDirectory: sockets,
            controlSocket: (sockets as NSString).appendingPathComponent("m"),
            configFile: (directory as NSString).appendingPathComponent("cfg"),
            slaveConfigFile: (directory as NSString).appendingPathComponent("scfg"),
            askpassSocket: (sockets as NSString).appendingPathComponent("a"),
            knownHosts: (stateDirectory as NSString).appendingPathComponent("kh"),
            globalKnownHosts: (stateDirectory as NSString).appendingPathComponent("gh"))
    }

    func agentSocket(tag: String) -> String {
        socketDirectory + "/g-" + tag
    }
}
