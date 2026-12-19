import Foundation
import TermosStore
import Testing
@testable import TermosBackup

/// The JSON of `payload` as a file of format 2 wrote it: no accent setting, no sections.
private func format2JSON(_ payload: BackupPayload) throws -> Data {
    var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
    var settings = try #require(object["settings"] as? [String: Any])
    settings.removeValue(forKey: "accent")
    object["settings"] = settings
    var archive = try #require(object["archive"] as? [String: Any])
    let folders = try #require(archive["folders"] as? [[String: Any]])
    archive["folders"] = folders.map { $0.filter { $0.key != "sections" } }
    let hosts = try #require(archive["hosts"] as? [[String: Any]])
    archive["hosts"] = hosts.map { $0.filter { $0.key != "sectionID" && $0.key != "sectionTitle" } }
    object["archive"] = archive
    object["format"] = 2
    return try JSONSerialization.data(withJSONObject: object)
}

private func seal(_ archive: LibraryArchive) throws -> Data {
    let payload = BackupPayload(archive: archive, secrets: ArchiveSecrets(), hostKeys: [], settings: .init())
    return try BackupEnvelope.seal(JSONEncoder().encode(payload), password: "safe")
}

private func replacing<T: Codable>(_ value: T, _ fields: [String: Any]) throws -> T {
    var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    for (key, field) in fields { object[key] = field }
    return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
}

@StoreActor
@Test
func aFormat2FileRestoresWithoutSections() async throws {
    let source = try LibraryFixture(populate: true)
    let archive = try source.library.snapshot()
    #expect(archive.folders.contains { !$0.sections.isEmpty })
    #expect(archive.hosts.contains { $0.sectionID != nil })
    let payload = BackupPayload(archive: archive, secrets: ArchiveSecrets(), hostKeys: [], settings: .init())
    let file = try BackupEnvelope.seal(format2JSON(payload), password: "safe", version: 2)

    let destination = try LibraryFixture()
    let inspection = try await destination.service.inspect(file, password: "safe")
    _ = try destination.service.apply(inspection, mode: .replaceMatching)
    let restored = try destination.library.snapshot()
    #expect(restored.folders.count == archive.folders.count)
    #expect(restored.folders.allSatisfy { $0.sections.isEmpty })
    #expect(restored.hosts.count == archive.hosts.count)
    #expect(restored.hosts.allSatisfy { $0.sectionID == nil })
}

@StoreActor
@Test
func sectionsMustBeValidAndBelongToTheFolderOfTheirHosts() async throws {
    let source = try LibraryFixture(populate: true)
    let archive = try source.library.snapshot()
    let servers = try #require(archive.folders.first { $0.kind == .hosts })
    let tunnels = try #require(archive.folders.first { $0.kind == .forwards })
    let main = try #require(archive.hosts.first { $0.sectionID != nil })
    let empty = try LibraryFixture()

    var foreign = archive
    foreign.hosts = try archive.hosts.map { $0.id == main.id ? try replacing($0, ["sectionID": UUID().uuidString]) : $0 }
    var unfoldered = archive
    unfoldered.hosts = try archive.hosts.map { $0.id == main.id ? try replacing($0, ["folderID": NSNull()]) : $0 }
    var forwardSections = archive
    forwardSections.folders = try archive.folders.map {
        $0.id == tunnels.id ? try replacing($0, ["sections": [["id": UUID().uuidString, "title": "X", "sortIndex": 0, "isCollapsed": false, "createdAt": 0]]]) : $0
    }
    var untitled = archive
    untitled.folders = try archive.folders.map {
        $0.id == servers.id ? try replacing($0, ["sections": [["id": UUID().uuidString, "title": " ", "sortIndex": 0, "isCollapsed": false, "createdAt": 0]]]) : $0
    }
    var duplicated = archive
    let shared = UUID().uuidString
    duplicated.folders.append(FolderSnapshot(id: UUID(), name: "Twin", symbol: "folder", kind: .hosts, sortIndex: 0, createdAt: .now))
    duplicated.folders = try duplicated.folders.map {
        $0.kind == .hosts ? try replacing($0, ["sections": [["id": shared, "title": "Same", "sortIndex": 0, "isCollapsed": false, "createdAt": 0]]]) : $0
    }
    duplicated.hosts = try archive.hosts.map { $0.id == main.id ? try replacing($0, ["sectionID": shared]) : $0 }

    let cases: [(LibraryArchive, BackupProblem)] = [
        (foreign, .invalidRecord(.host, main.id, .unknownSection)),
        (unfoldered, .invalidRecord(.host, main.id, .unknownSection)),
        (forwardSections, .invalidRecord(.folder, tunnels.id, .folderKindMismatch)),
        (untitled, .invalidRecord(.folder, servers.id, .emptyLabel)),
    ]
    for (candidate, problem) in cases {
        let inspection = try await empty.service.inspect(seal(candidate), password: "safe")
        #expect(inspection.preview(for: .replaceMatching).problems.contains(problem), "\(problem)")
    }
    let twins = try await empty.service.inspect(seal(duplicated), password: "safe")
    #expect(twins.preview(for: .replaceMatching).problems.contains { if case .duplicateRecord(.folder, _) = $0 { true } else { false } })
}

@StoreActor
@Test
func aNewHostAddedToAnExistingFolderWithOtherSectionsGetsNoSection() async throws {
    let source = try LibraryFixture(populate: true)
    let archive = try source.library.snapshot()
    let servers = try #require(archive.folders.first { $0.kind == .hosts })
    let main = try #require(archive.hosts.first { $0.sectionID != nil })
    let destination = try LibraryFixture()
    let folders = LiveFolderRepository(container: destination.container)
    _ = try folders.create(NewFolder(id: servers.id, name: "Local servers", kind: .hosts))
    let local = try folders.createSection(in: servers.id, title: "Local")

    let file = try await source.service.export(password: "safe", settings: .init())
    let inspection = try await destination.service.inspect(file, password: "safe")
    #expect(inspection.preview(for: .addMissing).problems.isEmpty)
    _ = try destination.service.apply(inspection, mode: .addMissing)
    let after = try destination.library.snapshot()
    #expect(after.folders.first { $0.id == servers.id }?.sections == [local])
    #expect(after.hosts.first { $0.id == main.id }?.folderID == servers.id)
    #expect(after.hosts.first { $0.id == main.id }?.sectionID == nil)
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
