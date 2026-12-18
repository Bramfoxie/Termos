import Foundation
import TermosSSH
import TermosStore

public struct BackupEndpoint: Codable, Sendable, Hashable {
    public let hostname: String
    public let port: Int

    public init(hostname: String, port: Int) {
        self.hostname = hostname
        self.port = port
    }

    init(_ host: HostSnapshot) {
        self.init(hostname: host.hostname, port: host.port)
    }
}

public struct BackupHostKey: Codable, Sendable, Equatable {
    public let endpoint: BackupEndpoint
    public let algorithm: String
    public let blob: Data

    public init(endpoint: BackupEndpoint, algorithm: String, blob: Data) {
        self.endpoint = endpoint
        self.algorithm = algorithm
        self.blob = blob
    }

    var isValid: Bool {
        KnownHostsFile.isKey(algorithm: algorithm, key: blob)
    }
}

@StoreActor
public protocol BackupHostKeyStore: Sendable {
    /// Resolves cleartext and hashed SSH pins against the requested endpoints.
    func keys(for endpoints: Set<BackupEndpoint>) throws -> [BackupHostKey]

    /// Holds the trust store write lock through commit. Applies pins by endpoint and algorithm,
    /// leaving existing matches in add-only mode. Rolls back the pins if commit throws.
    /// All fallible work other than rollback must finish before calling commit.
    func restore(_ keys: [BackupHostKey], mode: BackupApplyMode, commit: () throws -> Void) throws
}
