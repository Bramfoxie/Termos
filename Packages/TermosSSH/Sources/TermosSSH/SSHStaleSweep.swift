import Foundation

enum SSHStaleSweep {
    static func sweep(stateDirectory: String, configuration: OpenSSHConfiguration) async {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(atPath: stateDirectory) else {
            return
        }
        let live = OpenSSHConnection.liveDirectories()
        for entry in entries where entry.hasPrefix("c-") {
            let directory = (stateDirectory as NSString).appendingPathComponent(entry)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: directory, isDirectory: &isDirectory),
                isDirectory.boolValue
            else {
                continue
            }
            if live.contains(directory) {
                continue
            }
            await reclaimConnection(directory: directory, stateDirectory: stateDirectory)
        }
        await sweepOrphanSockets(stateDirectory: stateDirectory, live: live)
    }

    private static func connectionID(directory: String) -> String? {
        let name = (directory as NSString).lastPathComponent
        guard name.hasPrefix("c-") else { return nil }
        return String(name.dropFirst(2))
    }

    private static func reclaimConnection(directory: String, stateDirectory: String) async {
        guard let id = connectionID(directory: directory) else { return }
        let socketDirectory = (stateDirectory as NSString).appendingPathComponent("s")
        let environment = SSHCommandBuilder.baseEnvironment(home: stateDirectory, sshDirectory: "/usr/bin")
        var pids: [(pid: pid_t, fragment: String)] = []
        if let pid = readPid(at: (directory as NSString).appendingPathComponent("master.pid")) {
            pids.append((pid, "cm-\(id)"))
        }
        if let sockets = try? FileManager.default.contentsOfDirectory(atPath: socketDirectory) {
            for socket in sockets where socket.hasPrefix("ag-\(id)-") && socket.hasSuffix(".pid") {
                if let pid = readPid(
                    at: (socketDirectory as NSString).appendingPathComponent(socket))
                {
                    pids.append((pid, String(socket.dropLast(4))))
                }
            }
        }
        for (pid, fragment) in pids {
            await terminateIfOurs(pid: pid, fragment: fragment, environment: environment)
        }
        let manager = FileManager.default
        for name in ["cm-\(id)", "ap-\(id)"] {
            try? manager.removeItem(
                atPath: (socketDirectory as NSString).appendingPathComponent(name))
        }
        if let sockets = try? manager.contentsOfDirectory(atPath: socketDirectory) {
            for socket in sockets
            where socket.hasPrefix("cm-\(id).") || socket.hasPrefix("ap-\(id).")
                || socket.hasPrefix("ag-\(id)-")
            {
                try? manager.removeItem(
                    atPath: (socketDirectory as NSString).appendingPathComponent(socket))
            }
        }
        try? manager.removeItem(atPath: directory)
    }

    private static func sweepOrphanSockets(stateDirectory: String, live: Set<String>) async {
        let socketDirectory = (stateDirectory as NSString).appendingPathComponent("s")
        guard
            let sockets = try? FileManager.default.contentsOfDirectory(atPath: socketDirectory)
        else {
            return
        }
        for socket in sockets {
            if socket.hasSuffix(".pid") { continue }
            let ownerID: String?
            if socket.hasPrefix("cm-") || socket.hasPrefix("ap-") {
                ownerID = String(socket.dropFirst(3).prefix(6))
            } else if socket.hasPrefix("ag-") {
                ownerID = String(socket.dropFirst(3).prefix(6))
            } else {
                continue
            }
            guard let id = ownerID else { continue }
            let owner = (stateDirectory as NSString).appendingPathComponent("c-\(id)")
            if FileManager.default.fileExists(atPath: owner) || live.contains(owner) {
                continue
            }
            let path = (socketDirectory as NSString).appendingPathComponent(socket)
            if isUnboundSocket(path: path) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    private static func readPid(at path: String) -> pid_t? {
        guard
            let text = try? String(contentsOfFile: path, encoding: .utf8),
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            pid > 0
        else {
            return nil
        }
        return pid
    }

    private static func terminateIfOurs(pid: pid_t, fragment: String, environment: [String: String]) async {
        guard let command = await commandLine(of: pid, environment: environment),
            command.contains(fragment)
        else {
            return
        }
        Darwin.kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if Darwin.kill(pid, 0) != 0 { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if Darwin.kill(pid, 0) == 0,
            await commandLine(of: pid, environment: environment)?.contains(fragment) == true
        {
            Darwin.kill(pid, SIGKILL)
        }
    }

    private static func commandLine(of pid: pid_t, environment: [String: String]) async -> String? {
        let result = try? await ProcessRunner.run(
            path: "/bin/ps",
            arguments: ["/bin/ps", "-o", "command=", "-p", String(pid)],
            environment: environment,
            timeout: 5)
        guard let result, result.exitCode == 0 else { return nil }
        let text = (String(data: result.stdout, encoding: .utf8) ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func isUnboundSocket(path: String) -> Bool {
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else {
            return false
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        let copied: Int = path.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                strncpy(dst, src, cap - 1)
                return 0
            }
        }
        _ = copied
        let addrLen = socklen_t(
            MemoryLayout<sa_family_t>.size + path.utf8.count + 1)
        let bound: Int32 = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, addrLen)
            }
        }
        return bound == 0
    }
}
