import Darwin
import Foundation
import TermosBackup

enum BackupFiles {
    @concurrent
    static func read(_ url: URL) async throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw BackupFlowFailure.readFile }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw BackupFlowFailure.readFile
        }
        let limit = BackupService.maximumFileSize
        guard info.st_size <= limit else { throw BackupError.sizeLimit }
        var bytes = Data()
        while let chunk = try file.read(upToCount: min(65_536, limit - bytes.count + 1)), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= limit - bytes.count else { throw BackupError.sizeLimit }
            bytes.append(chunk)
        }
        return bytes
    }

    @concurrent
    static func write(_ data: Data, to url: URL) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
    }
}
