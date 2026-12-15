import Darwin
import TermosRouteCore

/// Serves the protocol on a descriptor pair until the other side goes away, then withdraws
/// every route. It stops on end of input, a read or write error, input that is not a protocol
/// line, the exit of `parent`, and SIGTERM, SIGINT or SIGHUP.
public enum HelperRunLoop {
    public enum Ending: Equatable, Sendable {
        case endOfInput
        case badInput
        case ioError
        case parentExited
        case signal(Int32)
    }

    public static func run(input: Int32, output: Int32, helper: RouteHelper, parent: pid_t?) -> Ending {
        let ending = serve(input: input, output: output, helper: helper, parent: parent)
        helper.withdrawAll()
        return ending
    }

    private static func serve(input: Int32, output: Int32, helper: RouteHelper, parent: pid_t?) -> Ending {
        let signals = [SIGTERM, SIGINT, SIGHUP]
        // kqueue still reports signals that are ignored, and ignoring them keeps the default
        // action from ending the process before the routes are withdrawn.
        for number in signals { signal(number, SIG_IGN) }
        signal(SIGPIPE, SIG_IGN)

        let queue = kqueue()
        guard queue >= 0 else { return .ioError }
        defer { close(queue) }
        var changes = [kevent(ident: UInt(input), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)]
        for number in signals {
            changes.append(kevent(ident: UInt(number), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil))
        }
        if let parent {
            changes.append(kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD), fflags: NOTE_EXIT, data: 0, udata: nil))
        }
        for var change in changes {
            if kevent(queue, &change, 1, nil, 0, nil) < 0 {
                // The parent may have exited before it could be watched.
                return change.filter == Int16(EVFILT_PROC) ? .parentExited : .ioError
            }
        }
        if let parent, getppid() != parent { return .parentExited }

        guard write(line: HelperResponse.hello(version: HelperProtocol.version, pid: getpid()).line, to: output) else { return .ioError }

        var buffer = LineBuffer()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while true {
            var event = kevent()
            let count = kevent(queue, nil, 0, &event, 1, nil)
            if count < 0 {
                if errno == EINTR { continue }
                return .ioError
            }
            guard count == 1 else { continue }
            switch Int32(event.filter) {
            case EVFILT_SIGNAL:
                return .signal(Int32(event.ident))
            case EVFILT_PROC:
                return .parentExited
            case EVFILT_READ:
                let length = read(input, &bytes, bytes.count)
                if length < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return .ioError
                }
                if length == 0 { return .endOfInput }
                guard case .success(let lines) = buffer.append(bytes[0..<length]) else { return .badInput }
                for line in lines {
                    for response in helper.handle(line: line) {
                        guard write(line: response.line, to: output) else { return .ioError }
                    }
                }
            default:
                continue
            }
        }
    }

    private static func write(line: String, to output: Int32) -> Bool {
        var data = Array((line + "\n").utf8)
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeMutableBytes { raw in
                Darwin.write(output, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }
}
