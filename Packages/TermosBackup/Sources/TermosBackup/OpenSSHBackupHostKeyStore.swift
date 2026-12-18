import Darwin
import Foundation
import TermosSSH
import TermosStore

public struct OpenSSHBackupHostKeyStore: BackupHostKeyStore {
    private let file: String

    public nonisolated init(stateDirectory: URL) {
        file = stateDirectory.appendingPathComponent("kh").path
    }

    public func keys(for endpoints: Set<BackupEndpoint>) throws -> [BackupHostKey] {
        let names = Dictionary(grouping: endpoints, by: Self.name)
        var keys: [BackupHostKey] = []
        for entry in try read().entries {
            for name in try Self.matching(entry, names) {
                for endpoint in names[name, default: []] {
                    keys.append(BackupHostKey(endpoint: endpoint, algorithm: entry.algorithm, blob: entry.key))
                }
            }
        }
        return keys
    }

    public func restore(_ keys: [BackupHostKey], mode: BackupApplyMode, commit: () throws -> Void) throws {
        let lock: KnownHostsFile.Lock
        do { lock = try KnownHostsFile.Lock(for: file) } catch { throw Self.translate(error) }
        defer { lock.close() }
        do {
            guard try lock.tryAcquire() else { throw BackupError.hostKeyStoreUnavailable }
        } catch let error as KnownHostsFile.Failure {
            throw Self.translate(error)
        }

        let original = try read()
        let incoming = Dictionary(grouping: keys, by: \.algorithm).mapValues { keys in
            Dictionary(grouping: keys, by: { Self.name($0.endpoint) })
        }
        var retained: [String] = []
        var existing: [String: Set<String>] = [:]
        for entry in original.entries {
            let matches = try Self.matching(entry, incoming[entry.algorithm, default: [:]])
            if matches.isEmpty || mode == .addMissing { retained.append(entry.line) }
            for name in matches { existing[entry.algorithm, default: []].insert(name) }
        }
        for key in keys {
            let name = Self.name(key.endpoint)
            guard key.isValid, KnownHostsFile.isHostField(name), !name.hasPrefix("|") else {
                throw BackupError.invalidContents
            }
            if mode == .addMissing, existing[key.algorithm]?.contains(name) == true { continue }
            retained.append("\(name) \(key.algorithm) \(key.blob.base64EncodedString())")
        }
        let updated = retained.joined(separator: "\n") + "\n"
        let bytes = Data(updated.utf8)
        guard bytes.count <= KnownHostsFile.byteLimit else { throw BackupError.sizeLimit }
        guard bytes != original.bytes else { return try commit() }
        try Task.checkCancellation()
        let stage: String
        do { stage = try KnownHostsFile.stage(bytes, for: file) } catch { throw Self.translate(error) }
        var removeStage = true
        defer { if removeStage { unlink(stage) } }
        if original.bytes == nil {
            guard rename(stage, file) == 0 else { throw BackupError.hostKeyStoreUnavailable }
        } else {
            guard renameatx_np(AT_FDCWD, stage, AT_FDCWD, file, UInt32(RENAME_SWAP)) == 0 else {
                throw BackupError.hostKeyStoreUnavailable
            }
        }
        do {
            try commit()
        } catch {
            let status = original.bytes == nil ? unlink(file) : rename(stage, file)
            guard status == 0 else {
                removeStage = false
                throw BackupError.hostKeyRollbackFailed
            }
            throw error
        }
    }

    private func read() throws -> (entries: [KnownHostsFile.Entry], bytes: Data?) {
        do { return try KnownHostsFile.read(file) } catch { throw Self.translate(error) }
    }

    private static func matching<Value>(_ entry: KnownHostsFile.Entry, _ names: [String: Value]) throws -> [String] {
        do { return try KnownHostsFile.names(matching: entry.host, in: names) } catch { throw translate(error) }
    }

    private static func translate(_ failure: KnownHostsFile.Failure) -> BackupError {
        switch failure {
        case .unusable: .hostKeyStoreUnavailable
        case .tooLarge: .sizeLimit
        }
    }

    private static func name(_ endpoint: BackupEndpoint) -> String {
        KnownHostsFile.hostField(name: endpoint.hostname, port: endpoint.port)
    }
}
