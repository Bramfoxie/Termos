import Foundation

/// Reads the debug log of a shell's ssh client to tell why the shell ended.
///
/// The client exits with 255 both when the remote shell ran `exit 255` and when the shell
/// ended without a status. Its debug output names which one happened.
enum ShellEndLog {
    private static let exitMarker = "Received exit status from master "
    private static let terminatedMarker = "Control master terminated unexpectedly"

    /// `status` is the exit status of the ssh process, `log` the text of its debug log.
    static func classify(status: Int32, log: String?) -> SSHShellEnd {
        guard status == 255 else { return status < 0 ? .status(status) : .exited(status) }
        guard let log else { return .status(status) }
        if log.contains(terminatedMarker) { return .terminated }
        if let range = log.range(of: exitMarker, options: .backwards) {
            let digits = log[range.upperBound...].prefix { $0.isNumber }
            if let reported = Int32(digits) { return .exited(reported) }
        }
        return .status(status)
    }
}
