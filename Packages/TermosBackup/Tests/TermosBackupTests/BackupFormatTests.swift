import Foundation
import TermosStore
import Testing
@testable import TermosBackup

/// The JSON of `payload` as a file of format 2 wrote it: no accent setting.
private func format2JSON(_ payload: BackupPayload) throws -> Data {
    var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
    var settings = try #require(object["settings"] as? [String: Any])
    settings.removeValue(forKey: "accent")
    object["settings"] = settings
    object["format"] = 2
    return try JSONSerialization.data(withJSONObject: object)
}

@StoreActor
@Test
func aFormat2FileRestoresWithTheDefaultAccent() async throws {
    let source = try LibraryFixture(populate: true)
    let archive = try source.library.snapshot()
    let payload = BackupPayload(archive: archive, secrets: ArchiveSecrets(), hostKeys: [], settings: changedSettings)
    let file = try BackupEnvelope.seal(format2JSON(payload), password: "safe", version: 2)

    let destination = try LibraryFixture()
    let inspection = try await destination.service.inspect(file, password: "safe")
    #expect(inspection.preview(for: .replaceMatching).problems.isEmpty)
    let result = try destination.service.apply(inspection, mode: .replaceMatching)
    var expected = changedSettings
    expected.accent = BackupSettings.defaultAccent
    #expect(result.settings == expected)
    #expect(try destination.library.snapshot().ordered.hosts.map(\.id) == archive.ordered.hosts.map(\.id))
}

@Test
func aPayloadMustMatchTheFormatOfItsEnvelope() throws {
    let payload = BackupPayload(archive: LibraryArchive(), secrets: ArchiveSecrets(), hostKeys: [], settings: .init())
    let current = try JSONEncoder().encode(payload)
    #expect(throws: BackupError.invalidContents) { try BackupPayload.decode(current, envelopeVersion: 2) }
    #expect(throws: BackupError.invalidContents) { try BackupPayload.decode(format2JSON(payload), envelopeVersion: 3) }
    #expect(try BackupPayload.decode(current, envelopeVersion: 3).format == 3)
    #expect(try BackupPayload.decode(format2JSON(payload), envelopeVersion: 2).settings.accent == "violet")
}

@StoreActor
@Test
func folderRecordsCarryTheirSymbol() async throws {
    let source = try LibraryFixture(populate: true)
    let folders = try source.library.snapshot().folders
    #expect(!folders.isEmpty)
    let file = try await source.service.export(password: "safe", settings: .init())
    let inspection = try await LibraryFixture().service.inspect(file, password: "safe")
    let records = inspection.preview(for: .addMissing).newRecords
    for folder in folders {
        #expect(records.first { $0.id == folder.id }?.folderSymbol == folder.symbol)
    }
    #expect(records.filter { $0.kind != .folder }.allSatisfy { $0.folderSymbol == nil })
}

@Test
func theAccentMustBeALowercaseName() {
    var settings = BackupSettings()
    #expect(settings.accent == "violet")
    for valid in ["teal", "sky-blue", "accent2"] {
        settings.accent = valid
        #expect(settings.isValid, "\(valid)")
    }
    for invalid in ["", "Teal", "teal blue", String(repeating: "a", count: 65), "\u{0442}"] {
        settings.accent = invalid
        #expect(!settings.isValid, "\(invalid)")
    }
}
