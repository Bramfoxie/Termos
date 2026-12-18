import CryptoKit
import Foundation
import TermosStore
import Testing
@testable import TermosBackup

@StoreActor
@Test
func restoresHashedPinsAndRollsBackTheActualTrustFile() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let directory = root.appendingPathComponent(".agents/temp/backup-tests-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("kh")
    let trust = OpenSSHBackupHostKeyStore(stateDirectory: directory)
    let endpoint = BackupEndpoint(hostname: "host.test", port: 2222)
    let unrelated = BackupEndpoint(hostname: "unrelated.test", port: 22)
    let original = samplePin(endpoint: endpoint)
    let other = samplePin(endpoint: unrelated)
    let salt = Data(repeating: 1, count: 20)
    let digest = Data(HMAC<Insecure.SHA1>.authenticationCode(
        for: Data("[host.test]:2222".utf8), using: SymmetricKey(data: salt)
    ))
    let hashed = "|1|\(salt.base64EncodedString())|\(digest.base64EncodedString())"
    let lines = Data("""
        \(hashed) \(original.algorithm) \(original.blob.base64EncodedString())
        unrelated.test \(other.algorithm) \(other.blob.base64EncodedString())

        """.utf8)
    try lines.write(to: file)

    let changed = samplePin(endpoint: endpoint, value: 24)
    #expect(try trust.keys(for: [endpoint]) == [original])
    try trust.restore([changed], mode: .addMissing) {}
    #expect(try Data(contentsOf: file) == lines)
    #expect(throws: LibraryRestoreError.store) {
        try trust.restore([changed], mode: .replaceMatching) {
            #expect(try trust.keys(for: [endpoint]) == [changed])
            throw LibraryRestoreError.store
        }
    }
    #expect(try Data(contentsOf: file) == lines)
    try trust.restore([changed], mode: .replaceMatching) {}
    #expect(try trust.keys(for: [endpoint]) == [changed])
    #expect(try trust.keys(for: [unrelated]) == [other])
}
