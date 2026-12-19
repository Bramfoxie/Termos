import Foundation
import TermosCore
import TermosSFTP
import TermosSSH

public enum TransferDirection: String, Sendable, Equatable, Codable {
    case upload
    case download
}

/// What a transfer does when its target already exists.
public enum TransferConflictPolicy: String, Sendable, Equatable, CaseIterable, Codable {
    /// Shows a `TransferConflict` and waits for the user.
    case ask
    /// Replaces the target once the new content is complete. A directory is merged.
    case overwrite
    case skip
    /// Leaves a target of the same size alone as already complete and replaces one of
    /// another size. Interrupted copies always continue from their partial file.
    case resume
    /// Writes to a free numbered name such as "report 2.pdf".
    case keepBoth
}

/// The user's answer to a conflict, or a fixed policy applied to it.
public enum TransferConflictResolution: String, Sendable, Equatable, CaseIterable, Codable {
    case overwrite
    case skip
    case resume
    case keepBoth

    var policy: TransferConflictPolicy {
        switch self {
        case .overwrite: .overwrite
        case .skip: .skip
        case .resume: .resume
        case .keepBoth: .keepBoth
        }
    }
}

extension TransferConflictPolicy {
    var resolution: TransferConflictResolution? {
        switch self {
        case .ask: nil
        case .overwrite: .overwrite
        case .skip: .skip
        case .resume: .resume
        case .keepBoth: .keepBoth
        }
    }
}

/// Size and time of one side of a conflict.
public struct TransferFileInfo: Sendable, Equatable {
    public var size: UInt64?
    public var modified: Date?
    public var isDirectory: Bool

    public init(size: UInt64?, modified: Date?, isDirectory: Bool) {
        self.size = size
        self.modified = modified
        self.isDirectory = isDirectory
    }
}

/// A target that exists already, waiting for the user's answer.
public struct TransferConflict: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let itemID: UUID
    public let direction: TransferDirection
    /// The target's name.
    public let name: String
    /// The directory that holds the target, for display.
    public let location: String
    public let existing: TransferFileInfo
    public let incoming: TransferFileInfo
    /// False when one side is a directory and the other is not, so only skip and keep
    /// both are possible.
    public let canReplace: Bool
    /// Other items of the same batch that are still running, so "apply to all" matters.
    public let othersInBatch: Int
}

/// Why a transfer stopped. Each case has a localization key.
public enum TransferFailure: Error, Sendable, Equatable {
    /// The SSH connection could not be made.
    case connection(SessionFailure)
    /// The server refused to start its SFTP subsystem.
    case sftpUnavailable
    /// The whole item failed with this error.
    case sftp(SFTPError)
    /// Some files of a directory failed. `first` is the first failure and `path` its file.
    case entries(failed: Int, first: SFTPError, path: String)
    /// Reconnection stopped after the last allowed attempt.
    case reconnectGaveUp(SFTPError)
    /// The host's route changed after the item was queued. A new transfer is needed.
    case routeChanged
    /// A tracked transfer that whoever ran it could not complete.
    case stopped(TransferStopReason)

    /// The SFTP error behind the failure, if one.
    public var sftpError: SFTPError? {
        switch self {
        case .sftp(let error), .reconnectGaveUp(let error): error
        case .entries(_, let first, _): first
        case .connection, .sftpUnavailable, .routeChanged, .stopped: nil
        }
    }
}

extension TransferFailure: DomainError {
    public var code: String {
        switch self {
        case .connection(let failure): failure.code
        case .sftpUnavailable: "transfer.sftpUnavailable"
        case .sftp(let error): error.code
        case .entries: "transfer.entries"
        case .reconnectGaveUp: "transfer.reconnectGaveUp"
        case .routeChanged: "transfer.routeChanged"
        case .stopped: "transfer.stopped"
        }
    }

    public var messageKey: String {
        switch self {
        case .connection(let failure): failure.messageKey
        case .sftpUnavailable: "transfer.error.sftpUnavailable"
        case .sftp(let error): error.messageKey
        case .entries: "transfer.error.entries"
        case .reconnectGaveUp: "transfer.error.reconnectGaveUp"
        case .routeChanged: "transfer.error.routeChanged"
        case .stopped(let reason): reason.messageKey
        }
    }
}

/// Why a tracked transfer ended early, apart from an SFTP error or a lost connection.
public enum TransferStopReason: Sendable, Equatable {
    /// The settings or the route of the host changed, or the session was taken over.
    case accessChanged
    case sessionEnded
    case localFile
    case tooLarge
    /// A replacement was interrupted. The previous file may be kept under `backupName`.
    case replacementInterrupted(backupName: String)

    var messageKey: String {
        switch self {
        case .accessChanged: "transfer.error.accessChanged"
        case .sessionEnded: "transfer.error.sessionEnded"
        case .localFile: "transfer.error.localFile"
        case .tooLarge: "transfer.error.tooLarge"
        case .replacementInterrupted: "transfer.error.replacementInterrupted"
        }
    }
}

/// How a finished item ended.
public struct TransferOutcome: Sendable, Equatable {
    public var transferredFiles: Int
    public var transferredBytes: UInt64
    public var skippedFiles: Int

    public init(transferredFiles: Int = 0, transferredBytes: UInt64 = 0, skippedFiles: Int = 0) {
        self.transferredFiles = transferredFiles
        self.transferredBytes = transferredBytes
        self.skippedFiles = skippedFiles
    }
}

public enum TransferState: Sendable, Equatable {
    case queued
    case connecting(ConnectProgress?)
    /// The connection waits for a host key decision or a secret.
    case waitingForUser(SessionPrompt)
    /// Counting the files and bytes of a directory.
    case preparing
    case running
    /// A target exists and the user decides.
    case conflict(TransferConflict)
    /// The connection was lost; `nextRetry` is nil while the attempt runs.
    case reconnecting(attempt: Int, nextRetry: Date?)
    case paused
    case finished(TransferOutcome)
    case failed(TransferFailure)
    case cancelled

    /// True while the item runs or waits to run.
    public var isActive: Bool {
        switch self {
        case .queued, .connecting, .waitingForUser, .preparing, .running, .conflict, .reconnecting: true
        case .paused, .finished, .failed, .cancelled: false
        }
    }

    /// True once the item ended for good, until it is retried.
    public var isSettled: Bool {
        switch self {
        case .finished, .failed, .cancelled: true
        default: false
        }
    }

    var holdsSlot: Bool { isActive && self != .queued }

    var movesData: Bool {
        switch self {
        case .connecting, .preparing, .running, .reconnecting: true
        case .queued, .waitingForUser, .conflict, .paused, .finished, .failed, .cancelled: false
        }
    }
}

/// Progress of one item: a file or a directory with everything below it.
public struct TransferProgress: Sendable, Equatable {
    public var completedBytes: UInt64 = 0
    /// Nil until the size is known; for a directory, until counting ended.
    public var totalBytes: UInt64?
    public var completedFiles = 0
    public var totalFiles: Int?
    /// The file in progress, relative to the item.
    public var currentFile: String?

    public init(
        completedBytes: UInt64 = 0, totalBytes: UInt64? = nil, completedFiles: Int = 0, totalFiles: Int? = nil,
        currentFile: String? = nil
    ) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.currentFile = currentFile
    }

    /// 0...1, or nil while the total is unknown.
    public var fraction: Double? {
        guard let totalBytes else { return nil }
        guard totalBytes > 0 else { return totalFiles.map { $0 == 0 ? 1 : Double(completedFiles) / Double($0) } ?? 0 }
        return min(1, Double(completedBytes) / Double(totalBytes))
    }
}

/// A remote file or directory chosen for download.
public struct RemoteSource: Sendable, Equatable, Hashable {
    public var path: SFTPPath
    public var isDirectory: Bool
    public var size: UInt64?

    public init(path: SFTPPath, isDirectory: Bool, size: UInt64? = nil) {
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
    }
}

/// One file of a directory that failed or was skipped, for the detail view.
public struct TransferEntryFailure: Sendable, Equatable {
    public var path: String
    public var error: SFTPError
}

extension ReconnectPolicy {
    public static let transfers = ReconnectPolicy(
        base: .seconds(1), cap: .seconds(20), maxAttempts: 10, stablePeriod: .seconds(30), jitter: 0.25)
}

extension SFTPError {
    /// True when the error ends the SFTP channel and the item can continue after a
    /// reconnect.
    var endsConnection: Bool {
        switch self {
        case .connectionLost, .closed, .timedOut, .notStarted: true
        default: false
        }
    }

    /// True when the error ends the item instead of one file of a directory.
    var isFatalForItem: Bool {
        switch self {
        case .connectionLost, .closed, .timedOut, .notStarted, .packetTooLarge, .cancelledAfterSend,
            .replacementRecoveryRequired, .badMessage, .unexpectedResponse:
            true
        default: false
        }
    }
}
