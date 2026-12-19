import Foundation
import TermosBackup
import Testing

@testable import TermosApp

@MainActor
@Suite("Backup flow", .removesDefaultsSuites)
struct BackupFlowTests {
    @Test func exportNeedsMatchingPasswordsAndOwnerAuthorizationForSecrets() async throws {
        let fake = FakeBackupOperations()
        let auth = FakeAuthenticator(failing: .failed)
        let flow = BackupFlow(operations: fake.operations, settings: AppSettings(defaults: makeDefaults()), authenticator: auth)

        flow.beginExport()
        #expect(!flow.includeSecrets)
        flow.password = "fixture"
        flow.confirmation = "different"
        flow.export(authenticationReason: "Owner authentication")
        #expect(flow.failure == .passwordMismatch)
        #expect(fake.exports.isEmpty)

        flow.confirmation = "fixture"
        flow.includeSecrets = true
        flow.export(authenticationReason: "Owner authentication")
        #expect(await eventually { flow.failure == .ownerAuthentication(.failed) })
        #expect(auth.requests == 1)
        #expect(fake.exports.isEmpty)
        #expect(flow.password.isEmpty && flow.confirmation.isEmpty)

        auth.fail(with: nil)
        flow.password = "fixture"
        flow.confirmation = "fixture"
        flow.export(authenticationReason: "Owner authentication")
        #expect(await eventually { flow.stage == .savePanel })
        #expect(auth.requests == 2)
        #expect(fake.exports == [true])
        flow.finishSavePanel(fake.url)
        #expect(await eventually { flow.stage == .exported })
        #expect(fake.saved == fake.file)

        flow.beginExport()
        flow.password = "fixture"
        flow.confirmation = "fixture"
        flow.export(authenticationReason: "Owner authentication")
        #expect(await eventually { flow.stage == .savePanel })
        #expect(fake.exports == [true, false])
        #expect(auth.requests == 2)
        flow.finishSavePanel(nil)
        #expect(flow.stage == .idle)
    }

    @Test(arguments: BackupApplyMode.allCases)
    func retriesPasswordWithoutReselectingAndUsesTheChosenMode(mode: BackupApplyMode) async throws {
        let fake = FakeBackupOperations()
        let settings = AppSettings(defaults: makeDefaults())
        settings.aiEnabled = true
        let flow = BackupFlow(operations: fake.operations, settings: settings, authenticator: FakeAuthenticator())
        try await open(flow, fake: fake)
        flow.password = "wrong"
        flow.unlock()
        #expect(await eventually { flow.failure == .backup(.authenticationFailed) })
        #expect(flow.stage == .unlock)
        #expect(flow.password.isEmpty)
        #expect(fake.reads == 1)

        flow.password = "fixture"
        flow.unlock()
        #expect(await eventually { flow.stage == .preview })
        #expect(flow.mode == .addMissing)
        #expect(flow.preview?.replacesSettings == false)
        #expect(fake.commits.isEmpty)
        #expect(flow.preview?.existingRecords == [fake.existing])
        flow.mode = mode
        #expect(flow.preview?.replacesSettings == (mode == .replaceMatching))
        flow.apply()
        #expect(await eventually { flow.stage == .restored })
        #expect(fake.reads == 1)
        #expect(fake.commits == [mode])
        #expect(settings.aiEnabled)
        #expect(settings.fontFamily == (mode == .replaceMatching ? "Menlo" : "SF Mono"))
        #expect(flow.result?.recordsWithoutSecrets == [fake.new])
        #expect(flow.review == nil)
        flow.close()
        #expect(flow.result == nil)
    }

    @Test func stalePreviewRequiresAnotherDecryptionBeforeApply() async throws {
        let fake = FakeBackupOperations()
        let flow = BackupFlow(operations: fake.operations, settings: AppSettings(defaults: makeDefaults()), authenticator: FakeAuthenticator())
        try await open(flow, fake: fake)
        flow.password = "fixture"
        flow.unlock()
        #expect(await eventually { flow.stage == .preview })
        fake.applyFailure = .stalePreview
        flow.apply()
        #expect(await eventually { flow.stage == .unlock })
        #expect(flow.failure == .backup(.stalePreview))
        #expect(flow.review == nil)
        #expect(flow.password.isEmpty)
        #expect(fake.commits.isEmpty)

        fake.applyFailure = nil
        flow.password = "fixture"
        flow.unlock()
        #expect(await eventually { flow.stage == .preview })
        #expect(fake.inspections == 2)
        #expect(fake.reads == 1)
    }

    @Test func failedApplyKeepsThePreviewAndDoesNotChangeRecordsOrPreferences() async throws {
        let fake = FakeBackupOperations()
        let settings = AppSettings(defaults: makeDefaults())
        let flow = BackupFlow(operations: fake.operations, settings: settings, authenticator: FakeAuthenticator())
        let before = fake.records
        let preferences = settings.backupSettings
        try await open(flow, fake: fake)
        flow.password = "fixture"
        flow.unlock()
        #expect(await eventually { flow.stage == .preview })
        flow.mode = .replaceMatching
        fake.applyFailure = .secretStoreUnavailable
        flow.apply()
        #expect(await eventually { flow.failure == .backup(.secretStoreUnavailable) })
        #expect(flow.stage == .preview)
        #expect(flow.review != nil)
        #expect(fake.records == before)
        #expect(settings.backupSettings == preferences)
        flow.close()
        #expect(flow.review == nil)
    }

    @Test func cancellationDiscardsALateDecryptionResult() async throws {
        let fake = FakeBackupOperations()
        fake.pauseInspection = true
        let flow = BackupFlow(operations: fake.operations, settings: AppSettings(defaults: makeDefaults()), authenticator: FakeAuthenticator())
        try await open(flow, fake: fake)
        flow.password = "fixture"
        flow.unlock()
        try #require(await eventually { fake.inspectionGate != nil })
        flow.close()
        fake.inspectionGate?.resume()
        #expect(await eventually { fake.finishedInspection })
        #expect(flow.stage == .idle)
        #expect(flow.review == nil)
        #expect(flow.fileName == nil)
        #expect(flow.password.isEmpty)
        #expect(fake.commits.isEmpty)
    }

    @Test func mappingCoversEveryStoredPreferenceInBothDirections() {
        let source = AppSettings(defaults: makeDefaults())
        source.language = .russian
        source.accent = .orange
        source.disconnectOnLock = true
        source.defaultPalette = .day
        source.fontFamily = "Menlo"
        source.fontSize = 17
        source.cursorBlink = false
        source.clipboardWritePolicy = .deny
        source.confirmPaste = false
        source.scrollbackLines = 45_000
        source.restoreForwardsAtLaunch = false
        source.aiEnabled = true
        source.aiPort = 50_000
        source.aiConfirmation = .autoRun
        source.aiCloseBehavior = .disconnect
        source.aiShowsTabs = false
        source.homeLayout = .list
        source.hostSort = .lastConnected

        let backup = source.backupSettings
        let stored = Mirror(reflecting: source).children.compactMap(\.label)
            .filter { $0 != "defaults" && $0 != "_$observationRegistrar" && $0 != "$observationRegistrar" }
            .map { key in
                let field = key.hasPrefix("_") ? String(key.dropFirst()) : key
                return field.hasSuffix("Storage") ? String(field.dropLast("Storage".count)) : field
            }
        let portable = Mirror(reflecting: backup).children.compactMap(\.label)
        #expect(Set(stored) == Set(portable))

        let defaults = Mirror(reflecting: BackupSettings()).children.map { String(reflecting: $0.value) }
        let actual = Mirror(reflecting: backup).children.map { String(reflecting: $0.value) }
        #expect(zip(actual, defaults).allSatisfy { $0 != $1 })

        let destination = AppSettings(defaults: makeDefaults())
        destination.restoreBackupSettings(backup)
        #expect(!destination.aiEnabled)
        var expected = backup
        expected.aiEnabled = false
        #expect(destination.backupSettings == expected)
    }

    private func open(_ flow: BackupFlow, fake: FakeBackupOperations) async throws {
        flow.beginImport()
        flow.finishOpenPanel(fake.url)
        try #require(await eventually { flow.stage == .unlock })
    }
}

@MainActor
private final class FakeBackupOperations {
    let url = URL(fileURLWithPath: "/fixture.termosbackup")
    let file = Data([1, 2, 3])
    let new = BackupRecord(kind: .key, id: UUID(), name: "New key")
    let existing = BackupRecord(kind: .host, id: UUID(), name: "Existing host")
    var exports: [Bool] = []
    var saved: Data?
    var reads = 0
    var inspections = 0
    var commits: [BackupApplyMode] = []
    var records: [BackupRecord] = []
    var pauseInspection = false
    var inspectionGate: CheckedContinuation<Void, Never>?
    var finishedInspection = false
    var applyFailure: BackupError?

    var operations: BackupOperations {
        BackupOperations(
            export: { _, _, options in
                self.exports.append(options.includeSecrets)
                return self.file
            },
            inspect: { data, password in
                #expect(data == self.file)
                self.inspections += 1
                if self.pauseInspection { await withCheckedContinuation { self.inspectionGate = $0 } }
                guard password == "fixture" else { throw BackupError.authenticationFailed }
                self.finishedInspection = true
                return BackupReview(addMissing: self.preview(false), replaceMatching: self.preview(true)) { mode in
                    if let failure = self.applyFailure { throw failure }
                    self.commits.append(mode)
                    self.records.append(self.new)
                    var settings = BackupSettings()
                    settings.fontFamily = "Menlo"
                    return BackupApplyResult(
                        restored: self.records, recordsWithoutSecrets: [self.new],
                        settings: mode == .replaceMatching ? settings : nil
                    )
                }
            },
            read: { url in
                #expect(url == self.url)
                self.reads += 1
                return self.file
            },
            write: { data, url in
                #expect(url == self.url)
                self.saved = data
            }
        )
    }

    private func preview(_ replacing: Bool) -> BackupPreview {
        BackupPreview(
            newRecords: [new], existingRecords: [existing], recordsWithoutSecrets: [new],
            problems: [], replacesSettings: replacing
        )
    }
}
