import Foundation
import TermosCore

/// Numeric status carried by an SSH_FXP_STATUS reply.
public enum SFTPStatus: Sendable, Hashable {
    case ok
    case endOfFile
    case noSuchFile
    case permissionDenied
    case failure
    case badMessage
    case noConnection
    case connectionLost
    case operationUnsupported
    case unknown(UInt32)

    public init(rawValue: UInt32) {
        switch rawValue {
        case 0: self = .ok
        case 1: self = .endOfFile
        case 2: self = .noSuchFile
        case 3: self = .permissionDenied
        case 4: self = .failure
        case 5: self = .badMessage
        case 6: self = .noConnection
        case 7: self = .connectionLost
        case 8: self = .operationUnsupported
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: UInt32 {
        switch self {
        case .ok: return 0
        case .endOfFile: return 1
        case .noSuchFile: return 2
        case .permissionDenied: return 3
        case .failure: return 4
        case .badMessage: return 5
        case .noConnection: return 6
        case .connectionLost: return 7
        case .operationUnsupported: return 8
        case .unknown(let value): return value
        }
    }
}

public enum SFTPError: Error, Sendable, Equatable {
    case serverStatus(code: SFTPStatus, message: String)
    case badMessage
    case unexpectedResponse
    case packetTooLarge(length: UInt32)
    case connectionLost
    case closed
    case unsupportedExtension(String)
    case unsupportedServerVersion(UInt32)
    case pathEscapesBase(path: String)
    case directoryTooDeep(path: String)
    case typeMismatch(path: String)
    case unexpectedEndOfFile
    case requestTooLarge(length: Int)
    case notStarted
    case localFailure(path: String, code: Int32)
    case timedOut
    case conflict(path: String)
    case unsupportedFileType(path: String)
    case nameCollision(path: String)
    case symlinkLoop(path: String)
    case malformedEntry(name: String)
    case replacementRecoveryRequired(backup: SFTPPath)
    /// The caller cancelled a request that changes the server after it was
    /// written, or while it was being written. The server may have run it.
    case cancelledAfterSend
    /// A listing returned more entries than the limit, or kept returning
    /// batches without entries, so the server may never end it.
    case directoryTooLarge(path: String)
    /// The file ended with another size than the one announced. For an
    /// upload the path is the remote file.
    case sizeMismatch(path: String, expected: UInt64, actual: UInt64)
    /// Resume needs options.resumeIdentity, a string naming the server and
    /// account the source belongs to.
    case resumeIdentityRequired
    /// Another transfer holds the partial file this one would continue.
    case partialInUse(path: String)

    /// Text supplied by the server, present only for serverStatus.
    public var serverMessage: String? {
        switch self {
        case .serverStatus(_, let message): return message
        default: return nil
        }
    }
}

extension SFTPError: DomainError {
    public var code: String {
        switch self {
        case .serverStatus(let status, _):
            return "sftp.\(status.codeSuffix)"
        case .badMessage: return "sftp.badMessage"
        case .unexpectedResponse: return "sftp.unexpectedResponse"
        case .packetTooLarge: return "sftp.packetTooLarge"
        case .connectionLost: return "sftp.connectionLost"
        case .closed: return "sftp.closed"
        case .unsupportedExtension: return "sftp.unsupportedExtension"
        case .unsupportedServerVersion: return "sftp.unsupportedServerVersion"
        case .pathEscapesBase: return "sftp.pathEscapesBase"
        case .directoryTooDeep: return "sftp.directoryTooDeep"
        case .typeMismatch: return "sftp.typeMismatch"
        case .unexpectedEndOfFile: return "sftp.unexpectedEndOfFile"
        case .requestTooLarge: return "sftp.requestTooLarge"
        case .notStarted: return "sftp.notStarted"
        case .localFailure: return "sftp.localFailure"
        case .timedOut: return "sftp.timedOut"
        case .conflict: return "sftp.conflict"
        case .unsupportedFileType: return "sftp.unsupportedFileType"
        case .nameCollision: return "sftp.nameCollision"
        case .symlinkLoop: return "sftp.symlinkLoop"
        case .replacementRecoveryRequired: return "sftp.replacementRecoveryRequired"
        case .malformedEntry: return "sftp.malformedEntry"
        case .cancelledAfterSend: return "sftp.cancelledAfterSend"
        case .directoryTooLarge: return "sftp.directoryTooLarge"
        case .sizeMismatch: return "sftp.sizeMismatch"
        case .resumeIdentityRequired: return "sftp.resumeIdentityRequired"
        case .partialInUse: return "sftp.partialInUse"
        }
    }

    public var messageKey: String {
        switch self {
        case .serverStatus(let status, _):
            return "sftp.error.\(status.codeSuffix)"
        case .badMessage: return "sftp.error.badMessage"
        case .unexpectedResponse: return "sftp.error.unexpectedResponse"
        case .packetTooLarge: return "sftp.error.packetTooLarge"
        case .connectionLost: return "sftp.error.connectionLost"
        case .closed: return "sftp.error.closed"
        case .unsupportedExtension: return "sftp.error.unsupportedExtension"
        case .unsupportedServerVersion: return "sftp.error.unsupportedServerVersion"
        case .pathEscapesBase: return "sftp.error.pathEscapesBase"
        case .directoryTooDeep: return "sftp.error.directoryTooDeep"
        case .typeMismatch: return "sftp.error.typeMismatch"
        case .unexpectedEndOfFile: return "sftp.error.unexpectedEndOfFile"
        case .requestTooLarge: return "sftp.error.requestTooLarge"
        case .notStarted: return "sftp.error.notStarted"
        case .localFailure: return "sftp.error.localFailure"
        case .timedOut: return "sftp.error.timedOut"
        case .conflict: return "sftp.error.conflict"
        case .unsupportedFileType: return "sftp.error.unsupportedFileType"
        case .nameCollision: return "sftp.error.nameCollision"
        case .symlinkLoop: return "sftp.error.symlinkLoop"
        case .replacementRecoveryRequired: return "sftp.error.replacementRecoveryRequired"
        case .malformedEntry: return "sftp.error.malformedEntry"
        case .cancelledAfterSend: return "sftp.error.cancelledAfterSend"
        case .directoryTooLarge: return "sftp.error.directoryTooLarge"
        case .sizeMismatch: return "sftp.error.sizeMismatch"
        case .resumeIdentityRequired: return "sftp.error.resumeIdentityRequired"
        case .partialInUse: return "sftp.error.partialInUse"
        }
    }
}

extension SFTPStatus {
    var codeSuffix: String {
        switch self {
        case .ok: return "ok"
        case .endOfFile: return "endOfFile"
        case .noSuchFile: return "noSuchFile"
        case .permissionDenied: return "permissionDenied"
        case .failure: return "failure"
        case .badMessage: return "badMessage"
        case .noConnection: return "noConnection"
        case .connectionLost: return "connectionLost"
        case .operationUnsupported: return "operationUnsupported"
        case .unknown: return "unknownStatus"
        }
    }
}
