import Foundation

func fail(_ message: String) -> Never {
    let data = Data((message + "\n").utf8)
    data.withUnsafeBytes {
        _ = Darwin.write(STDERR_FILENO, $0.baseAddress!, data.count)
    }
    Darwin.exit(2)
}

let environment = ProcessInfo.processInfo.environment
guard let socketPath = environment["TERMOS_ASKPASS_SOCK"], !socketPath.isEmpty else {
    fail("termos-askpass: TERMOS_ASKPASS_SOCK is not set")
}
let kind = environment["SSH_ASKPASS_PROMPT"] ?? ""
let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")

let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { fail("termos-askpass: socket failed") }
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let cap = MemoryLayout.size(ofValue: addr.sun_path)
socketPath.withCString { src in
    withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
        _ = strncpy(dst, src, cap - 1)
    }
}
let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + socketPath.utf8.count + 1)
let connected = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, addrLen)
    }
}
guard connected == 0 else {
    let code = errno
    fail("termos-askpass: connect failed errno=\(code)")
}

func writeAll(_ data: Data) {
    data.withUnsafeBytes { raw in
        var off = 0
        while off < data.count {
            let n = Darwin.write(fd, raw.baseAddress! + off, data.count - off)
            if n < 0 {
                if errno == EINTR { continue }
                Darwin.close(fd)
                fail("termos-askpass: write failed")
            }
            off += n
        }
    }
}
writeAll(Data((kind + "\n" + prompt + "\n.\n").utf8))

var answer = Data()
var byte: UInt8 = 0
while answer.count < 65536 {
    let n = Darwin.read(fd, &byte, 1)
    if n < 0 {
        if errno == EINTR { continue }
        break
    }
    if n == 0 { break }
    if byte == 0x0A { break }
    answer.append(byte)
}
Darwin.close(fd)
if answer.last == 0x0D { answer.removeLast() }
if !answer.isEmpty {
    answer.withUnsafeBytes {
        _ = Darwin.write(STDOUT_FILENO, $0.baseAddress!, answer.count)
    }
}
Darwin.exit(0)
