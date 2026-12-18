import Foundation
import Observation
import TermosBackup
import TermosStore

struct BackupReview {
    let addMissing: BackupPreview
    let replaceMatching: BackupPreview
    let apply: @MainActor (BackupApplyMode) async throws -> BackupApplyResult

    func preview(for mode: BackupApplyMode) -> BackupPreview {
        mode == .addMissing ? addMissing : replaceMatching
    }
}

@MainActor
struct BackupOperations {
    let export: (String, BackupSettings, BackupExportOptions) async throws -> Data
    let inspect: (Data, String) async throws -> BackupReview
    let read: (URL) async throws -> Data
    let write: (Data, URL) async throws -> Void

    static func live(service: BackupService, library: Library) -> BackupOperations {
        BackupOperations(
            export: { try await service.export(password: $0, settings: $1, options: $2) },
            inspect: { data, password in
                let inspection = try await service.inspect(data, password: password)
                return BackupReview(
                    addMissing: inspection.preview(for: .addMissing),
                    replaceMatching: inspection.preview(for: .replaceMatching)
                ) { mode in
                    try await library.restoreBackup { try await service.apply(inspection, mode: mode) }
                }
            },
            read: { try await BackupFiles.read($0) },
            write: { try await BackupFiles.write($0, to: $1) }
        )
    }
}

enum BackupFlowFailure: Error, Equatable {
    case backup(BackupError)
    case passwordMismatch
    case ownerAuthentication(OwnerAuthenticationError)
    case readFile
    case writeFile
    case unexpected
}

@MainActor
@Observable
final class BackupFlow {
    enum Stage: Equatable {
        case idle, exportForm, exporting, savePanel, saving, exported
        case openPanel, reading, unlock, inspecting, preview, applying, restored
    }

    private(set) var stage = Stage.idle
    private(set) var failure: BackupFlowFailure?
    private(set) var fileName: String?
    private(set) var result: BackupApplyResult?
    var password = ""
    var confirmation = ""
    var includeSecrets = false
    var mode = BackupApplyMode.addMissing

    private(set) var review: BackupReview?
    @ObservationIgnored private var encrypted: Data?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let operations: BackupOperations
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let authenticator: any OwnerAuthenticator

    init(operations: BackupOperations, settings: AppSettings, authenticator: any OwnerAuthenticator) {
        self.operations = operations
        self.settings = settings
        self.authenticator = authenticator
    }

    var preview: BackupPreview? { review?.preview(for: mode) }

    var canExport: Bool { !password.isEmpty && !confirmation.isEmpty }
    var canUnlock: Bool { !password.isEmpty }
    var canApply: Bool {
        guard let preview, preview.problems.isEmpty else { return false }
        return !preview.newRecords.isEmpty || mode == .replaceMatching
    }

    func beginExport() {
        close()
        stage = .exportForm
    }

    func export(authenticationReason: String) {
        guard stage == .exportForm, canExport else { return }
        guard password == confirmation else { failure = .passwordMismatch; return }
        let password = self.password
        let options = BackupExportOptions(includeSecrets: includeSecrets)
        let settings = settings.backupSettings
        clearPasswords()
        stage = .exporting
        failure = nil
        task = Task { [weak self, operations, authenticator] in
            do {
                if options.includeSecrets { try await authenticator.authenticate(reason: authenticationReason) }
                try Task.checkCancellation()
                let data = try await operations.export(password, settings, options)
                try Task.checkCancellation()
                self?.encrypted = data
                self?.stage = .savePanel
            } catch {
                guard !Task.isCancelled else { return }
                self?.stage = .exportForm
                if let auth = error as? OwnerAuthenticationError {
                    if auth != .cancelled { self?.failure = .ownerAuthentication(auth) }
                } else {
                    self?.failure = Self.failure(error)
                }
            }
        }
    }

    func finishSavePanel(_ url: URL?) {
        guard stage == .savePanel, let data = encrypted else { return }
        encrypted = nil
        guard let url else { close(); return }
        stage = .saving
        task = Task { [weak self, operations] in
            do {
                try await operations.write(data, url)
                try Task.checkCancellation()
                self?.fileName = url.lastPathComponent
                self?.stage = .exported
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure = .writeFile
                self?.stage = .exportForm
            }
        }
    }

    func beginImport() {
        close()
        stage = .openPanel
    }

    func finishOpenPanel(_ url: URL?) {
        guard stage == .openPanel else { return }
        guard let url else { close(); return }
        stage = .reading
        task = Task { [weak self, operations] in
            do {
                let data = try await operations.read(url)
                try Task.checkCancellation()
                self?.encrypted = data
                self?.fileName = url.lastPathComponent
                self?.stage = .unlock
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure = (error as? BackupError).map(BackupFlowFailure.backup) ?? .readFile
                self?.stage = .idle
            }
        }
    }

    func unlock() {
        guard stage == .unlock, let data = encrypted, canUnlock else { return }
        let password = self.password
        clearPasswords()
        failure = nil
        stage = .inspecting
        task = Task { [weak self, operations] in
            do {
                let review = try await operations.inspect(data, password)
                try Task.checkCancellation()
                self?.review = review
                self?.stage = .preview
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure = Self.failure(error)
                self?.stage = .unlock
            }
        }
    }

    func apply() {
        guard stage == .preview, let review, canApply else { return }
        let mode = self.mode
        let generation = self.generation
        self.review = nil
        stage = .applying
        failure = nil
        task = Task { [weak self, settings] in
            do {
                let result = try await review.apply(mode)
                if mode == .replaceMatching, let backup = result.settings { settings.restoreBackupSettings(backup) }
                guard let self, self.generation == generation else { return }
                self.encrypted = nil
                self.result = result
                self.stage = .restored
            } catch {
                guard let self, self.generation == generation else { return }
                self.failure = Self.failure(error)
                if error as? BackupError == .stalePreview {
                    self.stage = .unlock
                } else {
                    self.review = review
                    self.stage = .preview
                }
            }
        }
    }

    func close() {
        if stage != .applying { task?.cancel() }
        generation = UUID()
        task = nil
        clearPasswords()
        encrypted = nil
        review = nil
        result = nil
        failure = nil
        fileName = nil
        mode = .addMissing
        includeSecrets = false
        stage = .idle
    }

    private func clearPasswords() {
        password = ""
        confirmation = ""
    }

    private static func failure(_ error: any Error) -> BackupFlowFailure {
        (error as? BackupError).map(BackupFlowFailure.backup) ?? .unexpected
    }
}
