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
guard let token = environment["TERMOS_ASKPASS_TOKEN"], !token.isEmpty else {
    fail("termos-askpass: TERMOS_ASKPASS_TOKEN is not set")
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
            let count = Darwin.write(fd, raw.baseAddress! + off, data.count - off)
            if count <= 0 {
                if errno == EINTR { continue }
                Darwin.close(fd)
                fail("termos-askpass: write failed")
            }
            off += count
        }
    }
}

func readByte() -> UInt8? {
    var byte: UInt8 = 0
    while true {
        let count = Darwin.read(fd, &byte, 1)
        if count < 0 {
            if errno == EINTR { continue }
            return nil
        }
        if count == 0 { return nil }
        return byte
    }
}

func readResponseLine(limit: Int = 1024) -> String? {
    var line = Data()
    line.reserveCapacity(64)
    while line.count < limit {
        guard let byte = readByte() else { return nil }
        if byte == 0x0A { break }
        line.append(byte)
    }
    if line.last == 0x0D { line.removeLast() }
    return String(data: line, encoding: .utf8)
}

func readExactly(_ count: Int) -> Data? {
    var out = Data()
    out.reserveCapacity(count)
    var remaining = count
    while remaining > 0 {
        var byte: UInt8 = 0
        let count = Darwin.read(fd, &byte, 1)
        if count < 0 {
            if errno == EINTR { continue }
            return nil
        }
        if count == 0 { return nil }
        out.append(byte)
        remaining -= 1
    }
    return out
}

let promptBytes = Data(prompt.utf8)
var request = Data()
request.append(Data("v1\n".utf8))
request.append(Data("\(token)\n".utf8))
request.append(Data("\(kind)\n".utf8))
request.append(Data("\(promptBytes.count)\n".utf8))
request.append(promptBytes)
writeAll(request)

guard let header = readResponseLine() else {
    Darwin.close(fd)
    fail("termos-askpass: no reply")
}
if header == "ERR" {
    Darwin.close(fd)
    Darwin.exit(1)
}
guard let length = Int(header), length >= 0, length <= 1_000_000,
    let answer = readExactly(length)
else {
    Darwin.close(fd)
    fail("termos-askpass: bad reply")
}
Darwin.close(fd)
if answer.isEmpty {
    Darwin.exit(1)
}
answer.withUnsafeBytes {
    _ = Darwin.write(STDOUT_FILENO, $0.baseAddress!, answer.count)
}
Darwin.exit(0)
