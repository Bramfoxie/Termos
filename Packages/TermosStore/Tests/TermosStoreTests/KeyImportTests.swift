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

private func writeHelperScript(_ body: String, directory: URL, name: String) throws -> URL {
    let url = directory.appendingPathComponent(name, isDirectory: false)
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

private func stagingEntryCount() -> Int {
    let parent = FileManager.default.temporaryDirectory
        .appendingPathComponent("termos-keyimport", isDirectory: true)
    return (try? FileManager.default.contentsOfDirectory(
        at: parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?.count ?? 0
}

@Suite("Key import", .serialized)
struct KeyImportTests {
    @Test func importsGeneratedKeys() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ed = try await KeyImport.importKey(at: directory.appendingPathComponent("k_ed"))
        #expect(ed.keyType == "ED25519")
        #expect(ed.fingerprint.hasPrefix("SHA256:"))
        #expect(!ed.isEncrypted)
        let ecdsa = try await KeyImport.importKey(at: directory.appendingPathComponent("k_ecdsa"))
        #expect(ecdsa.keyType == "ECDSA")
        #expect(!ecdsa.isEncrypted)
        let rsa = try await KeyImport.importKey(at: directory.appendingPathComponent("k_rsa"))
        #expect(rsa.keyType == "RSA")
        #expect(!rsa.isEncrypted)
        let pemRSA = try await KeyImport.importKey(at: directory.appendingPathComponent("k_pem_rsa"))
        #expect(pemRSA.keyType == "RSA")
        #expect(!pemRSA.isEncrypted)
        let pemEC = try await KeyImport.importKey(at: directory.appendingPathComponent("k_pem_ec"))
        #expect(pemEC.keyType == "ECDSA")
        #expect(!pemEC.isEncrypted)
        let pkcs8 = try await KeyImport.importKey(at: directory.appendingPathComponent("k_pkcs8"))
        #expect(pkcs8.keyType == "RSA")
        #expect(!pkcs8.isEncrypted)
    }

    @Test func detectsEncryptedKeys() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let encrypted = try await KeyImport.importKey(at: directory.appendingPathComponent("k_enc"))
        #expect(encrypted.isEncrypted)
        #expect(encrypted.keyType == "ED25519")
        #expect(encrypted.fingerprint.hasPrefix("SHA256:"))
    }

    @Test func rejectsNonKeyFiles() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: StoreError.notPrivateKey) {
            try await KeyImport.importKey(at: directory.appendingPathComponent("k_garbage"))
        }
        await #expect(throws: StoreError.notPrivateKey) {
            try await KeyImport.importKey(at: directory.appendingPathComponent("k_ed.pub"))
        }
        await #expect(throws: StoreError.notPrivateKey) { try await KeyImport.importKey(Data()) }
    }

    @Test func rejectsOversizedKeys() async throws {
        await #expect(throws: StoreError.keyTooLarge) {
            try await KeyImport.importKey(Data(count: StoreValidation.maxKeyBytes + 1))
        }
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oversized = directory.appendingPathComponent("k_big")
        try Data(count: StoreValidation.maxKeyBytes + 1).write(to: oversized)
        await #expect(throws: StoreError.keyTooLarge) {
            try await KeyImport.importKey(at: oversized)
        }
    }

    @Test func rejectsMultipleRecords() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try Data(contentsOf: directory.appendingPathComponent("k_ed"))
        let second = try Data(contentsOf: directory.appendingPathComponent("k_rsa"))
        await #expect(throws: StoreError.notPrivateKey) {
            try await KeyImport.importKey(first + second)
        }
    }

    @Test func rejectsSymlinks() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("k_link")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: directory.appendingPathComponent("k_ed"))
        await #expect(throws: StoreError.notPrivateKey) {
            try await KeyImport.importKey(at: link)
        }
    }

    @Test func keyImportTimesOut() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hang = try writeHelperScript("#!/bin/sh\nsleep 30\n", directory: directory, name: "hang.sh")
        KeyImport.sshKeygenOverride = hang.path
        defer { KeyImport.sshKeygenOverride = nil }
        let key = try Data(contentsOf: directory.appendingPathComponent("k_ed"))
        let before = stagingEntryCount()
        await #expect(throws: StoreError.keyImportTimeout) {
            try await KeyImport.importKey(key, timeout: 2)
        }
        #expect(stagingEntryCount() == before)
    }

    @Test func keyImportCleansUpOnCancel() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hang = try writeHelperScript("#!/bin/sh\nsleep 30\n", directory: directory, name: "hang.sh")
        KeyImport.sshKeygenOverride = hang.path
        defer { KeyImport.sshKeygenOverride = nil }
        let key = try Data(contentsOf: directory.appendingPathComponent("k_ed"))
        let before = stagingEntryCount()
        let task = Task { try await KeyImport.importKey(key, timeout: 30) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(stagingEntryCount() == before)
    }

    @Test func keyImportStagesPrivateFiles() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = directory.appendingPathComponent("perms.txt")
        let inspector = """
            #!/bin/sh
            key=""
            prev=""
            for a in "$@"; do
                if [ "$prev" = "-f" ]; then key="$a"; fi
                prev="$a"
            done
            printf '256 SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA key (ED25519)\\n'
            { stat -f %Lp "$key"; stat -f %Lp "$(dirname "$key")"; } > "$TERMOS_KEYIMPORT_PERM_OUT"
            exit 0

            """
        let script = try writeHelperScript(inspector, directory: directory, name: "inspect.sh")
        setenv("TERMOS_KEYIMPORT_PERM_OUT", probe.path, 1)
        defer { unsetenv("TERMOS_KEYIMPORT_PERM_OUT") }
        KeyImport.sshKeygenOverride = script.path
        defer { KeyImport.sshKeygenOverride = nil }
        let key = try Data(contentsOf: directory.appendingPathComponent("k_ed"))
        let imported = try await KeyImport.importKey(key, timeout: 10)
        #expect(imported.keyType == "ED25519")
        let modes = try String(contentsOf: probe, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(modes == ["600", "700"])
    }

    @Test func importedInputBindsMetadataToBytes() async throws {
        let directory = try generateKeys()
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = try String(
            contentsOf: directory.appendingPathComponent("k_ed"), encoding: .utf8)
        let input = try await SecretInput.importedPrivateKey(text)
        guard case .privateKey(let value, let info) = input else {
            Issue.record("Expected a private key input")
            return
        }
        #expect(value == text)
        let direct = try await KeyImport.importKey(Data(text.utf8))
        #expect(info == direct)
        await #expect(throws: StoreError.notPrivateKey) {
            try await SecretInput.importedPrivateKey("nope")
        }
    }
}
