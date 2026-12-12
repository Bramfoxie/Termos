import Foundation
import TermosCore

public struct ImportedKey: Sendable, Equatable {
    public let isEncrypted: Bool
    public let keyType: String
    public let fingerprint: String

    public init(isEncrypted: Bool, keyType: String, fingerprint: String) {
        self.isEncrypted = isEncrypted
        self.keyType = keyType
        self.fingerprint = fingerprint
    }
}

public enum KeyImport {
    public static let sshKeygenPath = "/usr/bin/ssh-keygen"

    public static func importKey(at url: URL) throws -> ImportedKey {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size <= StoreValidation.maxKeyBytes else { throw StoreError.keyTooLarge }
        return try importKey(try Data(contentsOf: url, options: .mappedIfSafe))
    }

    public static func importKey(_ data: Data) throws -> ImportedKey {
        guard data.count <= StoreValidation.maxKeyBytes else { throw StoreError.keyTooLarge }
        guard let text = String(data: data, encoding: .utf8),
              text.contains("PRIVATE KEY") else {
            throw StoreError.notPrivateKey
        }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("termos-keyimport-\(UUID().uuidString)", isDirectory: false)
        FileManager.default.createFile(
            atPath: staging.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        defer { try? FileManager.default.removeItem(at: staging) }
        let fingerprintLine = try fingerprintLine(for: staging)
        let keyType = try keyType(from: fingerprintLine)
        let fingerprint = try fingerprint(from: fingerprintLine)
        let isEncrypted = try detectEncryption(for: staging)
        return ImportedKey(isEncrypted: isEncrypted, keyType: keyType, fingerprint: fingerprint)
    }

    private static func fingerprintLine(for file: URL) throws -> String {
        let output = try runSSHKeygen(arguments: ["-l", "-E", "sha256", "-f", file.path])
        guard output.status == 0,
              let line = output.stdout.split(separator: "\n").map(String.init).last(
                  where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
              ) else {
            throw StoreError.notPrivateKey
        }
        return line
    }

    private static func keyType(from line: String) throws -> String {
        guard let open = line.lastIndex(of: "("),
              let close = line.lastIndex(of: ")"),
              open < close else {
            throw StoreError.notPrivateKey
        }
        let type = String(line[line.index(after: open)..<close])
        guard !type.isEmpty,
              type.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw StoreError.notPrivateKey
        }
        return type
    }

    private static func fingerprint(from line: String) throws -> String {
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 2, tokens[1].hasPrefix("SHA256:") else {
            throw StoreError.notPrivateKey
        }
        return tokens[1]
    }

    private static func detectEncryption(for file: URL) throws -> Bool {
        let output = try runSSHKeygen(arguments: ["-y", "-f", file.path, "-P", ""])
        if output.status == 0 { return false }
        if output.stderr.localizedCaseInsensitiveContains("incorrect passphrase") { return true }
        throw StoreError.keyImportFailed
    }

    private static func runSSHKeygen(arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshKeygenPath, isDirectory: false)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            throw StoreError.keyImportFailed
        }
        process.waitUntilExit()
        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }
}
