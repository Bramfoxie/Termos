import Foundation

// Blocking reads and writes run on a private queue so cooperative threads
// never block on pipe IO. The wrapper owns a dup'd descriptor, so the
// lifetime of the original file handles does not matter.
final class BackgroundFileIO: @unchecked Sendable {
    private let queue: DispatchQueue
    private let fd: Int32
    private var closed = false

    init(label: String, fileDescriptor: Int32) throws {
        let owned = Darwin.dup(fileDescriptor)
        guard owned >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
        }
        self.queue = DispatchQueue(label: label, qos: .utility)
        self.fd = owned
    }

    func read(upToCount count: Int) async throws -> Data? {
        try await hop {
            if self.closed {
                throw SFTPError.closed
            }
            return try rawRead(fd: self.fd, count: count)
        }
    }

    func write(_ data: Data) async throws {
        try await hop {
            if self.closed {
                throw SFTPError.closed
            }
            try rawWrite(fd: self.fd, data: data)
        }
    }

    func close() {
        queue.sync {
            if !self.closed {
                self.closed = true
                _ = Darwin.close(self.fd)
            }
        }
    }

    private func hop<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

func rawRead(fd: Int32, count: Int) throws -> Data? {
    var buffer = [UInt8](repeating: 0, count: min(max(count, 1), 256 * 1024))
    while true {
        let readCount = Darwin.read(fd, &buffer, buffer.count)
        if readCount < 0 {
            if errno == EINTR {
                continue
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
        }
        if readCount == 0 {
            return nil
        }
        return Data(buffer.prefix(readCount))
    }
}

func rawWrite(fd: Int32, data: Data) throws {
    try data.withUnsafeBytes { pointer in
        var written = 0
        while written < data.count {
            let result = Darwin.write(
                fd, pointer.baseAddress!.advanced(by: written), data.count - written
            )
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
            }
            written += result
        }
    }
}
