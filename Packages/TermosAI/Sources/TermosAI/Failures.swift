import Foundation

/// Failure categories an adapter can report. No case carries text, so an adapter cannot pass
/// a remote error string, a command line or a secret through it.
public enum AIServiceFailure: Error, Sendable, Equatable {
    case unavailable
    case authenticationFailed
    case hostKeyRejected
    case unreachable
    case timedOut
    case cancelled
    /// The user cancelled a transfer in the app.
    case cancelledByUser
    case remoteRejected
    case limitExceeded
    case localIO
    /// The host runs Windows, where the saved password cannot be given to sudo.
    case sudoUnsupported

    /// Fixed text shown to the AI client.
    var message: String {
        switch self {
        case .unavailable: return "The operation is not available."
        case .authenticationFailed: return "Authentication failed."
        case .hostKeyRejected: return "The host key was not accepted."
        case .unreachable: return "The host could not be reached."
        case .timedOut: return "The operation timed out."
        case .cancelled: return "The operation was cancelled."
        case .cancelledByUser: return "The user cancelled the transfer in the app."
        case .remoteRejected: return "The remote host refused the operation."
        case .limitExceeded: return "The size limit was exceeded."
        case .localIO: return "A local file operation failed."
        case .sudoUnsupported:
            return "This host runs Windows, where the saved password cannot be given to sudo. Nothing was run. Run the command without sudo."
        }
    }

    var wireName: String {
        switch self {
        case .unavailable: return "unavailable"
        case .authenticationFailed: return "authentication_failed"
        case .hostKeyRejected: return "host_key_rejected"
        case .unreachable: return "unreachable"
        case .timedOut: return "timed_out"
        case .cancelled: return "cancelled"
        case .cancelledByUser: return "cancelled_by_user"
        case .remoteRejected: return "remote_rejected"
        case .limitExceeded: return "limit_exceeded"
        case .localIO: return "local_io"
        case .sudoUnsupported: return "sudo_unsupported"
        }
    }
}

/// Pull side of a transfer. The package owns the source and decides what it reads from.
public protocol AIByteSource: Sendable {
    /// Returns at most `maxLength` bytes, or empty data at the end of the content.
    func read(maxLength: Int) async throws(AIServiceFailure) -> Data
}

/// Push side of a transfer. The package owns the sink and enforces its limits.
public protocol AIByteSink: Sendable {
    /// Largest number of bytes the sink accepts, or nil when unbounded. An adapter should compare
    /// it with the remote size before it starts reading.
    var maximumByteCount: Int64? { get }

    /// Throws `AIServiceFailure.limitExceeded` once the limit would be passed. The sink stays
    /// failed afterwards, whatever the adapter reports.
    func write(_ chunk: Data) async throws(AIServiceFailure)
}
