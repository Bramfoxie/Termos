import Foundation

enum SSHDebugLog {
    static func log(_ message: String, tag: String) {
        guard
            let directory = ProcessInfo.processInfo.environment["TERMOS_SSH_DEBUG_LOG"],
            !directory.isEmpty
        else {
            return
        }
        let path = (directory as NSString).appendingPathComponent("ssh-debug.log")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withTime, .withFractionalSeconds]
        let line = "[\(tag)][\(formatter.string(from: Date()))] \(message)\n"
        if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
