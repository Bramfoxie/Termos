import Foundation

/// Builds flood fixtures under a scratch directory.
enum Workloads {
    static func directory() -> URL {
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Fixtures-bench")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func ptyBytes(at url: URL) -> UInt64? {
        do {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var total: UInt64 = 0
            while let data = try input.read(upToCount: 65536), !data.isEmpty {
                total += UInt64(data.count + data.count(where: { $0 == 10 }))
            }
            return total
        } catch {
            return nil
        }
    }

    static func asciiLog(targetBytes: Int) -> URL {
        writeFile(name: "ascii-\(targetBytes).log", targetBytes: targetBytes) { i in
            let methods = ["GET", "POST", "PUT", "DELETE"]
            let paths = ["/api/v2/search", "/api/v1/hosts", "/ssh/connect", "/healthz"]
            let method = methods[i % methods.count]
            let path = paths[(i / methods.count) % paths.count]
            let status = (i % 37 == 0) ? 500 : 200
            return "2026-12-12T04:\(String(format: "%02d", (i / 3600) % 60)):\(String(format: "%02d", (i / 60) % 60)).000Z INFO worker-\(String(format: "%02d", i % 16)) request id=\(String(format: "%08x", i & 0xFF_FF_FF_FF)) method=\(method) path=\(path)?q=terminal status=\(status) latency=\(i % 120)ms\n"
        }
    }

    private static func writeFile(name: String, targetBytes: Int, line: (Int) -> String) -> URL {
        let url = directory().appendingPathComponent(name)
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
           size == targetBytes {
            return url
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else { return url }
        defer { try? handle.close() }
        var written = 0
        var i = 0
        var chunk = ""
        chunk.reserveCapacity(1 << 20)
        while written < targetBytes {
            chunk += line(i)
            i += 1
            if chunk.utf8.count >= (1 << 20) {
                let data = Data(chunk.utf8)
                try? handle.write(contentsOf: data)
                written += data.count
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            let data = Data(chunk.utf8)
            try? handle.write(contentsOf: data)
        }
        return url
    }
}
