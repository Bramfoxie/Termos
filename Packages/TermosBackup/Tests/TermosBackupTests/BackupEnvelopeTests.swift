import CryptoKit
import Foundation
import Testing
@testable import TermosBackup

@Test
func authenticatesEnvelopeAndDetectsDamage() throws {
    let plaintext = Data("round-trip fixture".utf8)
    let password = "s\u{00e9}cret\u{0000}text"
    let sealed = try BackupEnvelope.seal(plaintext, password: password)
    let opened = try BackupEnvelope.open(sealed, password: password)
    #expect(opened.version == 2)
    #expect(opened.plaintext == plaintext)
    #expect(try BackupEnvelope.open(BackupEnvelope.seal(plaintext, password: password, version: 1), password: password).version == 1)
    #expect(try BackupEnvelope.seal(plaintext, password: password) != sealed)
    #expect(throws: BackupError.authenticationFailed) { try BackupEnvelope.open(sealed, password: "incorrect") }
    #expect(throws: BackupError.damagedFile) { try BackupEnvelope.open(sealed.dropLast(), password: password) }

    for index in [25, BackupEnvelope.headerSize, sealed.count - 1] {
        var flipped = sealed
        flipped[index] ^= 1
        #expect(throws: BackupError.damagedFile) { try BackupEnvelope.open(flipped, password: password) }
    }

    var forged = sealed
    forged[41] ^= 1
    forged.removeLast(SHA256.byteCount)
    forged.append(contentsOf: SHA256.hash(data: forged))
    #expect(throws: BackupError.authenticationFailed) { try BackupEnvelope.open(forged, password: password) }

    var future = sealed
    future[9] = 3
    #expect(throws: BackupError.unsupportedVersion(3)) { try BackupEnvelope.open(future, password: password) }

    var oversized = sealed
    oversized[16] = .max
    #expect(throws: BackupError.sizeLimit) { try BackupEnvelope.open(oversized, password: password) }
    let oversizedData = Data(count: BackupService.maximumFileSize + 1)
    #expect(throws: BackupError.sizeLimit) { try BackupEnvelope.open(oversizedData, password: password) }
}
