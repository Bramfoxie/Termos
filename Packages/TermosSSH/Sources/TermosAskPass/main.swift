import Foundation

func fail(_ message: String) -> Never {
    let data = Data((message + "\n").utf8)
    data.withUnsafeBytes {
        _ = Darwin.write(STDERR_FILENO, $0.baseAddress!, data.count)
    }
    Darwin.exit(2)
}

let args = CommandLine.arguments
if args.count >= 4, ["--supervise", "--supervise-io"].contains(args[1]),
    let owner = Int32(args[2])
{
    supervise(Array(args.dropFirst(3)), owner: owner, attached: args[1] == "--supervise-io")
}
if args.count == 5, args[1] == "--candidate", let path = getenv("TERMOS_CANDIDATE") {
    if args[2] == "HOSTNAME" {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { exit(1) }
        let bytes = Data((args[3] + " " + args[4]).utf8)
        guard bytes.withUnsafeBytes({ write(fd, $0.baseAddress, bytes.count) }) == bytes.count else {
            exit(1)
        }
        close(fd)
    }
    exit(0)
}

let environment = ProcessInfo.processInfo.environment
guard let socketPath = environment["TERMOS_ASKPASS_SOCK"], !socketPath.isEmpty else {
    fail("termos-askpass: TERMOS_ASKPASS_SOCK is not set")
}
guard let token = environment["TERMOS_ASKPASS_TOKEN"], !token.isEmpty else {
    fail("termos-askpass: TERMOS_ASKPASS_TOKEN is not set")
}
let parent = (socketPath as NSString).deletingLastPathComponent
var directory = stat()
var socketInfo = stat()
guard socketPath.utf8.count < 104,
    lstat(parent.isEmpty ? "." : parent, &directory) == 0,
    directory.st_mode & S_IFMT == S_IFDIR, directory.st_mode & 0o7777 == 0o700,
    directory.st_uid == geteuid(), lstat(socketPath, &socketInfo) == 0,
    socketInfo.st_mode & S_IFMT == S_IFSOCK, socketInfo.st_mode & 0o777 == 0o600,
    socketInfo.st_uid == geteuid(),
    let owner = environment["TERMOS_LISTENER"].flatMap(Int32.init)
else { exit(2) }
alarm(5)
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

var uid = uid_t.max
var gid = gid_t.max
var pid: pid_t = 0
var pidLength = socklen_t(MemoryLayout<pid_t>.size)
var enabled: Int32 = 1
guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
    getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLength) == 0, pid == owner,
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4) == 0
else { exit(2) }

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
alarm(min(86405, max(1, environment["TERMOS_REPLY_TIMEOUT"].flatMap(UInt32.init) ?? 310)))

guard let header = readResponseLine() else {
    Darwin.close(fd)
    fail("termos-askpass: no reply")
}
if header == "ERR" {
    Darwin.close(fd)
    Darwin.exit(1)
}
guard let length = Int(header), (0...1023).contains(length),
    let answer = readExactly(length)
else {
    Darwin.close(fd)
    fail("termos-askpass: bad reply")
}
Darwin.close(fd)
let written = answer.withUnsafeBytes { bytes in
    Darwin.write(STDOUT_FILENO, bytes.baseAddress, bytes.count)
}
Darwin.exit(written == answer.count ? 0 : 1)
