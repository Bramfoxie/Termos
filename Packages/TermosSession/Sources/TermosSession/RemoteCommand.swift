import Foundation
import TermosSSH

/// Why a supervised command did not give an exit status.
public enum CommandFailure: Error, Sendable, Equatable {
    /// The host could not start /bin/sh, or PowerShell on Windows. The command did not run and
    /// no secret was sent.
    case shellUnavailable
    /// A sudo password was given for a Windows host, which has no sudo that reads one. Nothing
    /// ran and no secret was sent.
    case sudoUnsupported
    /// The command was cancelled, but the server did not confirm that its processes ended.
    /// They may still run.
    case stopUnconfirmed
}

/// How one supervised command reaches its host: the line the login shell runs, the wrapper's
/// stdin, the stop of a cancelled command and the decoding of its output.
enum RemoteInvocation: Sendable {
    case posix(script: String)
    case windows(input: String, host: WindowsHost)

    static func posix(_ script: String) -> RemoteInvocation { .posix(script: script) }

    static func windows(_ command: String, host: WindowsHost) -> RemoteInvocation {
        .windows(input: WindowsCommandScript.input(command, host: host), host: host)
    }

    var execLine: String {
        switch self {
        case .posix: RemoteCommandScript.execLine
        case .windows: WindowsCommandScript.execLine
        }
    }

    var input: String {
        switch self {
        case .posix(let script): script
        case .windows(let input, _): input
        }
    }

    /// How long a cancellation waits for the wrapper's process report. PowerShell can take
    /// seconds to start on a busy host.
    var startLimit: Duration {
        switch self {
        case .posix: .seconds(2)
        case .windows: .seconds(10)
        }
    }

    /// A wrapper that reports the command's exit status at the end of stderr.
    func exitTrailer() -> WindowsExitTrailer? {
        switch self {
        case .posix: nil
        case .windows: WindowsExitTrailer()
        }
    }

    func decoder() -> RemoteOutputDecoder {
        switch self {
        case .posix: RemoteOutputDecoder(windows: nil)
        case .windows(_, let host): RemoteOutputDecoder(windows: WindowsOutputDecoder(codePage: host.oemCodePage))
        }
    }

    func stop(_ process: RemoteProcess, on connection: any SSHConnection) async -> RemoteStopResult {
        switch self {
        case .posix: await RemoteCommandScript.stop(process, on: connection)
        case .windows: await WindowsCommandScript.stop(process, on: connection)
        }
    }
}

/// Passes POSIX output through and decodes Windows output to UTF-8.
struct RemoteOutputDecoder {
    var windows: WindowsOutputDecoder?

    mutating func feed(_ chunk: Data) -> Data {
        guard var decoder = windows else { return chunk }
        defer { windows = decoder }
        return decoder.feed(chunk)
    }

    mutating func finish() -> Data {
        windows?.finish() ?? Data()
    }
}

/// The remote process group of a supervised command, as its wrapper reported it.
struct RemoteProcess: Sendable, Equatable {
    var pid: Int
    /// False when the wrapper did not lead its own process group, so only `pid` can be signalled.
    var leadsGroup: Bool
}

enum RemoteStopResult: Sendable, Equatable {
    case stopped
    /// Stderr ended or went on without a report, so the wrapper and the command did not start.
    case notStarted
    case unconfirmed
}

/// Shell text of supervised commands.
///
/// The login shell only ever runs `execLine`, which reads the same in sh, bash, zsh, csh, tcsh
/// and fish. /bin/sh then reads the script from stdin, so the login shell never parses the
/// command, its quoting or a secret. The script first reports its process ID on stderr; a
/// cancelled command is stopped by signalling that process group from a second exec, because
/// closing a channel without a pty sends the remote process no signal.
public enum RemoteCommandScript {
    public static let execLine = "exec /bin/sh -s"

    /// The default sudo validation. It reads the password from its stdin.
    public static let sudoValidation = "command sudo -S -p '' -v"

    static let markerPrefix = Array("\u{1}termos-pgid ".utf8)

    /// sshd starts each session in its own session and process group, led by the login shell,
    /// which `exec` turns into /bin/sh. The check guards against a server that does not.
    private static let marker = """
        if kill -0 -$$ 2>/dev/null; then g=1; else g=0; fi
        printf '\\001termos-pgid %s %s\\n' "$$" "$g" >&2

        """

    /// Runs `command` with the login shell and no input, as sshd would.
    static func plain(_ command: String) -> String {
        group(marker + "\"${SHELL:-/bin/sh}\" -c \(quote(command)) </dev/null\n")
    }

    /// Reads one password line, gives it to `validate`, and evaluates `command` with no input
    /// only if validation succeeds. The password is a shell variable that is never exported.
    /// The command runs in this shell, because sudo can tie its cached credentials to the
    /// parent process ID when there is no terminal.
    static func primed(_ command: String, validate: String = sudoValidation) -> String {
        group(marker + """
            IFS= read -r p || exit 1
            printf '%s\\n' "$p" | \(validate) || { s=$?; unset p; exit $s; }
            unset p
            eval \(quote(command)) </dev/null

            """)
    }

    /// The shell reads the script from the same stdin as the password, line by line. As one
    /// compound command the script is parsed in full before it runs, so `read` gets the
    /// password and not the next line of the script, and the trailing exit keeps anything
    /// after the script from being parsed as code.
    private static func group(_ body: String) -> String {
        "{\n" + body + "exit $?\n}\n"
    }

    /// Ends the process group with TERM, then KILL after about three seconds. Exits 0 only when
    /// the group is gone.
    static func stop(_ process: RemoteProcess) -> String {
        let target = process.leadsGroup ? "-\(process.pid)" : "\(process.pid)"
        return """
            t=\(target)
            kill -TERM $t 2>/dev/null || exit 0
            n=0
            while kill -0 $t 2>/dev/null; do
              n=$((n+1))
              [ $n -eq 15 ] && kill -KILL $t 2>/dev/null
              [ $n -gt 25 ] && exit 1
              sleep 0.2 2>/dev/null || sleep 1
            done
            \(process.leadsGroup ? "exit 0" : "exit 2")

            """
    }

    static func stop(_ process: RemoteProcess, on connection: any SSHConnection) async -> RemoteStopResult {
        do {
            let result = try await connection.exec(execLine, stdin: Data(stop(process).utf8), timeout: 15)
            return result.exitStatus == 0 ? .stopped : .unconfirmed
        } catch {
            return .unconfirmed
        }
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Takes the wrapper's report off the start of stderr and passes everything else on.
/// Finds the process report in the first bytes of stderr. Output before it, such as text a
/// login shell's startup file printed, is passed on.
struct RemoteMarkerParser {
    /// Stderr held back while looking for the report; beyond this the wrapper counts as absent.
    static let limit = 16 * 1024
    private var buffer: [UInt8] = []
    private(set) var isDone = false

    /// Returns the bytes to pass on and, once decided, the reported process (nil when stderr
    /// has no report).
    mutating func feed(_ chunk: Data) -> (output: Data, decided: RemoteProcess??) {
        guard !isDone else { return (chunk, nil) }
        buffer.append(contentsOf: chunk)
        let prefix = RemoteCommandScript.markerPrefix
        guard let start = Self.find(prefix, in: buffer) else {
            return buffer.count > Self.limit ? finish(found: nil, report: buffer.endIndex..<buffer.endIndex) : (Data(), nil)
        }
        guard let newline = buffer[start...].firstIndex(of: 0x0A) else {
            return buffer.count > Self.limit ? finish(found: nil, report: buffer.endIndex..<buffer.endIndex) : (Data(), nil)
        }
        let fields = String(decoding: buffer[(start + prefix.count)..<newline], as: UTF8.self).split(separator: " ")
        guard fields.count == 2, let pid = Int(fields[0]), pid > 1, fields[1] == "0" || fields[1] == "1" else {
            return finish(found: nil, report: buffer.endIndex..<buffer.endIndex)
        }
        return finish(found: RemoteProcess(pid: pid, leadsGroup: fields[1] == "1"), report: start..<(newline + 1))
    }

    /// The bytes held back when stderr ended before a decision.
    mutating func end() -> Data {
        guard !isDone else { return Data() }
        isDone = true
        return Data(buffer)
    }

    private mutating func finish(found: RemoteProcess?, report: Range<Int>) -> (output: Data, decided: RemoteProcess??) {
        isDone = true
        var rest = buffer
        rest.removeSubrange(report)
        buffer = []
        return (Data(rest), .some(found))
    }

    private static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard haystack.count >= needle.count else { return nil }
        return (0...(haystack.count - needle.count)).first { haystack[$0..<($0 + needle.count)].elementsEqual(needle) }
    }
}

/// The shared state of one supervised command: its reported process and the stop a
/// cancellation started.
final class RemoteRun: @unchecked Sendable {
    private let lock = NSLock()
    private var decided = false
    private var process: RemoteProcess?
    private var waiters: [CheckedContinuation<RemoteProcess?, Never>] = []
    private var stopTask: Task<RemoteStopResult, Never>?
    private var trailerStatus: Int32?

    /// True once a stop was requested: later output is dropped.
    var isStopping: Bool { lock.withLock { stopTask != nil } }
    var stop: Task<RemoteStopResult, Never>? { lock.withLock { stopTask } }
    var reported: RemoteProcess? { lock.withLock { process } }
    /// The exit status the wrapper reported on stderr, which wins over the channel's status.
    var reportedExit: Int32? {
        get { lock.withLock { trailerStatus } }
        set { lock.withLock { trailerStatus = newValue } }
    }

    func decide(_ found: RemoteProcess?) {
        let pending: [CheckedContinuation<RemoteProcess?, Never>] = lock.withLock {
            guard !decided else { return [] }
            decided = true
            process = found
            defer { waiters = [] }
            return waiters
        }
        for waiter in pending { waiter.resume(returning: found) }
    }

    /// Waits until stderr showed whether the wrapper started.
    func started() async -> RemoteProcess? {
        await withCheckedContinuation { continuation in
            let ready: RemoteProcess?? = lock.withLock {
                if decided { return .some(process) }
                waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// The decision, waiting at most `limit` for it; nil when there was none by then.
    func started(within limit: Duration) async -> RemoteProcess?? {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            let state: (Bool, RemoteProcess?) = lock.withLock { (decided, process) }
            if state.0 { return .some(state.1) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return lock.withLock { decided ? .some(process) : nil }
    }

    func requestStop(_ body: @escaping @Sendable () async -> RemoteStopResult) {
        lock.withLock {
            guard stopTask == nil else { return }
            stopTask = Task.detached { await body() }
        }
    }
}
