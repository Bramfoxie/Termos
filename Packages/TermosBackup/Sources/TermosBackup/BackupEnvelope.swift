import CommonCrypto
import CryptoKit
import Foundation
import Security

enum BackupEnvelope {
    static let maximumPayloadSize = 16 * 1_024 * 1_024
    static let headerSize = 52
    static let overhead = headerSize + 16 + SHA256.byteCount

    private static let magic = Data("TERMOSBK".utf8)
    static let currentVersion: UInt16 = 3
    /// Version 1 files carry the payload of `LegacyBackupPayload`. Versions 2 and 3 carry a
    /// `BackupPayload` whose format equals the envelope version.
    static let supportedVersions: ClosedRange<UInt16> = 1...3
    private static let rounds: UInt32 = 600_000

    static func seal(_ plaintext: Data, password: String, version: UInt16 = currentVersion) throws -> Data {
        guard plaintext.count <= maximumPayloadSize else { throw BackupError.sizeLimit }
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw BackupError.encryptionFailed }
        let nonce = AES.GCM.Nonce()
        var header = magic
        append(version, to: &header)
        header.append(contentsOf: [1, 1])
        append(rounds, to: &header)
        append(UInt64(plaintext.count), to: &header)
        header.append(salt)
        header.append(contentsOf: nonce)

        let key = try derive(password: password, salt: salt, rounds: rounds)
        guard let box = try? AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: header) else {
            throw BackupError.encryptionFailed
        }
        var file = header
        file.append(box.ciphertext)
        file.append(box.tag)
        file.append(contentsOf: SHA256.hash(data: file))
        return file
    }

    static func open(_ file: Data, password: String) throws -> (version: UInt16, plaintext: Data) {
        guard file.count <= maximumPayloadSize + overhead else { throw BackupError.sizeLimit }
        guard file.count >= 10, file.prefix(8) == magic else { throw BackupError.damagedFile }
        let fileVersion = UInt16(integer(file, at: 8, count: 2))
        guard supportedVersions.contains(fileVersion) else { throw BackupError.unsupportedVersion(fileVersion) }
        guard file.count >= overhead else { throw BackupError.damagedFile }
        let length = integer(file, at: 16, count: 8)
        guard length <= maximumPayloadSize else { throw BackupError.sizeLimit }
        guard Int(length) == file.count - overhead else { throw BackupError.damagedFile }
        let body = file.dropLast(SHA256.byteCount)
        guard SHA256.hash(data: body).elementsEqual(file.suffix(SHA256.byteCount)) else {
            throw BackupError.damagedFile
        }
        let iterations = UInt32(integer(file, at: 12, count: 4))
        guard (rounds...3_000_000).contains(iterations),
              file[file.startIndex + 10] == 1, file[file.startIndex + 11] == 1 else {
            throw BackupError.unsupportedEncryption
        }

        let header = file.prefix(headerSize)
        let salt = Data(header.dropFirst(24).prefix(16))
        let key = try derive(password: password, salt: salt, rounds: iterations)
        let encrypted = body.dropFirst(headerSize)
        do {
            let nonce = try AES.GCM.Nonce(data: header.suffix(12))
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: encrypted.dropLast(16), tag: encrypted.suffix(16))
            return (fileVersion, try AES.GCM.open(box, using: key, authenticating: header))
        } catch {
            throw BackupError.authenticationFailed
        }
    }

    private static func derive(password: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        let length = password.utf8.count
        guard (1...1_024).contains(length) else { throw BackupError.invalidPassword }
        var key = Data(count: 32)
        defer { key.resetBytes(in: key.startIndex..<key.endIndex) }
        let status = password.withCString { password in
            salt.withUnsafeBytes { salt in
                key.withUnsafeMutableBytes { key in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2), password, length, salt.bindMemory(to: UInt8.self).baseAddress,
                        salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                        key.bindMemory(to: UInt8.self).baseAddress, key.count
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw BackupError.encryptionFailed }
        return SymmetricKey(data: key)
    }

    private static func integer(_ bytes: Data, at offset: Int, count: Int) -> UInt64 {
        bytes.dropFirst(offset).prefix(count).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to bytes: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
    }
}
