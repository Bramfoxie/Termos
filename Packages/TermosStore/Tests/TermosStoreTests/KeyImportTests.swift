import Foundation
import Testing

@testable import TermosStore

private func runKeygen(_ arguments: [String], directory: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen", isDirectory: false)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice
    let errPipe = Pipe()
    process.standardError = errPipe
    try process.run()
    process.waitUntilExit()
    let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    #expect(process.terminationStatus == 0, "ssh-keygen \(arguments.joined(separator: " ")) failed: \(stderr)")
}

private func generateKeys() throws -> URL {
    let base = try workspaceTempDirectory()
    let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try runKeygen(["-q", "-t", "ed25519", "-N", "", "-f", "k_ed", "-C", "test"], directory: directory)
    try runKeygen(["-q", "-t", "ecdsa", "-b", "256", "-N", "", "-f", "k_ecdsa", "-C", "test"],
                  directory: directory)
    try runKeygen(["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", "k_rsa", "-C", "test"],
                  directory: directory)
    try runKeygen(["-q", "-t", "rsa", "-b", "2048", "-m", "PEM", "-N", "", "-f", "k_pem_rsa"],
                  directory: directory)
    try runKeygen(["-q", "-t", "ecdsa", "-b", "256", "-m", "PEM", "-N", "", "-f", "k_pem_ec"],
                  directory: directory)
    try runKeygen(["-q", "-t", "rsa", "-b", "2048", "-m", "PKCS8", "-N", "", "-f", "k_pkcs8"],
                  directory: directory)
    try runKeygen(["-q", "-t", "ed25519", "-N", "s3cret", "-f", "k_enc", "-C", "test"],
                  directory: directory)
    try "not a key at all".write(
        to: directory.appendingPathComponent("k_garbage"), atomically: true, encoding: .utf8)
    return directory
}

@Test func importsGeneratedKeys() async throws {
    let directory = try generateKeys()
    defer { try? FileManager.default.removeItem(at: directory) }
    let ed = try KeyImport.importKey(at: directory.appendingPathComponent("k_ed"))
    #expect(ed.keyType == "ED25519")
    #expect(ed.fingerprint.hasPrefix("SHA256:"))
    #expect(!ed.isEncrypted)
    let ecdsa = try KeyImport.importKey(at: directory.appendingPathComponent("k_ecdsa"))
    #expect(ecdsa.keyType == "ECDSA")
    #expect(!ecdsa.isEncrypted)
    let rsa = try KeyImport.importKey(at: directory.appendingPathComponent("k_rsa"))
    #expect(rsa.keyType == "RSA")
    #expect(!rsa.isEncrypted)
    let pemRSA = try KeyImport.importKey(at: directory.appendingPathComponent("k_pem_rsa"))
    #expect(pemRSA.keyType == "RSA")
    #expect(!pemRSA.isEncrypted)
    let pemEC = try KeyImport.importKey(at: directory.appendingPathComponent("k_pem_ec"))
    #expect(pemEC.keyType == "ECDSA")
    #expect(!pemEC.isEncrypted)
    let pkcs8 = try KeyImport.importKey(at: directory.appendingPathComponent("k_pkcs8"))
    #expect(pkcs8.keyType == "RSA")
    #expect(!pkcs8.isEncrypted)
}

@Test func detectsEncryptedKeys() async throws {
    let directory = try generateKeys()
    defer { try? FileManager.default.removeItem(at: directory) }
    let encrypted = try KeyImport.importKey(at: directory.appendingPathComponent("k_enc"))
    #expect(encrypted.isEncrypted)
    #expect(encrypted.keyType == "ED25519")
    #expect(encrypted.fingerprint.hasPrefix("SHA256:"))
}

@Test func rejectsNonKeyFiles() async throws {
    let directory = try generateKeys()
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(throws: StoreError.notPrivateKey) {
        try KeyImport.importKey(at: directory.appendingPathComponent("k_garbage"))
    }
    #expect(throws: StoreError.notPrivateKey) {
        try KeyImport.importKey(at: directory.appendingPathComponent("k_ed.pub"))
    }
    #expect(throws: StoreError.notPrivateKey) { try KeyImport.importKey(Data()) }
}

@Test func rejectsOversizedKeys() async throws {
    #expect(throws: StoreError.keyTooLarge) {
        try KeyImport.importKey(Data(count: StoreValidation.maxKeyBytes + 1))
    }
    let directory = try generateKeys()
    defer { try? FileManager.default.removeItem(at: directory) }
    let oversized = directory.appendingPathComponent("k_big")
    try Data(count: StoreValidation.maxKeyBytes + 1).write(to: oversized)
    #expect(throws: StoreError.keyTooLarge) { try KeyImport.importKey(at: oversized) }
}
