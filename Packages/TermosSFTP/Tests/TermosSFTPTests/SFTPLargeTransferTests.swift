import Darwin
import Foundation
import Testing

@testable import TermosSFTP

@Suite(.serialized) struct SFTPLargeTransferTests {
    @Test func sparseFiveGiBRoundTrip() async throws {
        try await withTemporaryDirectory("fivegib") { dir in
            let size: UInt64 = 5 * 1024 * 1024 * 1024
            let local = dir.appendingPathComponent("sparse.bin")
            try createSparseFile(at: local, size: size)
            let markers = markerPlan(size: size)
            try writeMarkers(at: local, markers: markers)
            let channel = try ProcessSFTPChannel(
                executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server")
            )
            let client = SFTPClient(channel: channel)
            try await client.start()
            do {
                let warm = dir.appendingPathComponent("warm.bin")
                try patternData(count: 1024 * 1024).write(to: warm)
                try await client.upload(localURL: warm, to: remoteChild(dir, "warm"))
                try await client.download(
                    remotePath: remoteChild(dir, "warm"),
                    to: dir.appendingPathComponent("warm-back.bin")
                )
                let before = peakRSS()
                try await client.upload(localURL: local, to: remoteChild(dir, "big"))
                let back = dir.appendingPathComponent("back.bin")
                try await client.download(remotePath: remoteChild(dir, "big"), to: back)
                let after = peakRSS()
                #expect(try fileSize(of: back) == size)
                try checkMarkers(at: back, markers: markers)
                let growth = after >= before ? after - before : 0
                recordPerf("fiveGiB_peakGrowthMiB=\(growth / 1024 / 1024)")
                #expect(growth < 64 * 1024 * 1024)
            } catch {
                await client.close()
                await channel.close()
                throw error
            }
            await client.close()
            await channel.close()
        }
    }

    @Test func throughputOneGiBEachWay() async throws {
        try await withTemporaryDirectory("onegib") { dir in
            let size: UInt64 = 1024 * 1024 * 1024
            let local = dir.appendingPathComponent("source.bin")
            try createSparseFile(at: local, size: size)
            let markers = markerPlan(size: size)
            try writeMarkers(at: local, markers: markers)
            let channel = try ProcessSFTPChannel(
                executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server")
            )
            let client = SFTPClient(channel: channel)
            try await client.start()
            do {
                let clock = ContinuousClock()
                let uploadStart = clock.now
                try await client.upload(localURL: local, to: remoteChild(dir, "big"))
                let uploadElapsed = clock.now - uploadStart
                let back = dir.appendingPathComponent("back.bin")
                let downloadStart = clock.now
                try await client.download(remotePath: remoteChild(dir, "big"), to: back)
                let downloadElapsed = clock.now - downloadStart
                #expect(try fileSize(of: back) == size)
                try checkMarkers(at: back, markers: markers)
                let uploadMBps = Double(size) / 1_000_000 / uploadElapsed.seconds
                let downloadMBps = Double(size) / 1_000_000 / downloadElapsed.seconds
                recordPerf("upload_1GiB_MBps=\(uploadMBps)")
                recordPerf("download_1GiB_MBps=\(downloadMBps)")
            } catch {
                await client.close()
                await channel.close()
                throw error
            }
            await client.close()
            await channel.close()
        }
    }
}

private struct Marker: Sendable {
    var offset: UInt64
    var bytes: [UInt8]
}

private func markerPlan(size: UInt64) -> [Marker] {
    let tag: [UInt8] = [0x53, 0x46, 0x54, 0x50, 0x21, 0x23, 0x42, 0x5a]
    var offsets = [UInt64(0)]
    for candidate in [UInt64(1) << 30, UInt64(3) << 30] {
        if candidate + 8 <= size {
            offsets.append(candidate)
        }
    }
    if size > 16 {
        offsets.append(size - 8)
    }
    return offsets.map { offset in
        Marker(
            offset: offset,
            bytes: tag.map { $0 &+ UInt8(truncatingIfNeeded: offset) }
        )
    }
}

private func createSparseFile(at url: URL, size: UInt64) throws {
    let fd = url.path.withCString { Darwin.open($0, O_RDWR | O_CREAT | O_TRUNC, 0o644) }
    guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
    }
    defer { _ = Darwin.close(fd) }
    guard ftruncate(fd, off_t(size)) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
    }
}

private func writeMarkers(at url: URL, markers: [Marker]) throws {
    let fd = url.path.withCString { Darwin.open($0, O_WRONLY) }
    guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
    }
    defer { _ = Darwin.close(fd) }
    for marker in markers {
        let written = marker.bytes.withUnsafeBytes {
            pwrite(fd, $0.baseAddress!, $0.count, off_t(marker.offset))
        }
        guard written == marker.bytes.count else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
        }
    }
}

private func checkMarkers(at url: URL, markers: [Marker]) throws {
    let fd = url.path.withCString { Darwin.open($0, O_RDONLY) }
    guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
    }
    defer { _ = Darwin.close(fd) }
    for marker in markers {
        var buffer = [UInt8](repeating: 0, count: marker.bytes.count)
        let got = buffer.withUnsafeMutableBytes {
            pread(fd, $0.baseAddress!, $0.count, off_t(marker.offset))
        }
        guard got == marker.bytes.count, Array(buffer) == marker.bytes else {
            Issue.record("Marker mismatch at offset \(marker.offset)")
            return
        }
    }
}

private func fileSize(of url: URL) throws -> UInt64 {
    let values = try FileManager.default.attributesOfItem(atPath: url.path)
    return (values[.size] as? NSNumber)?.uint64Value ?? 0
}

private func peakRSS() -> UInt64 {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else {
        return 0
    }
    return UInt64(max(usage.ru_maxrss, 0))
}

private func recordPerf(_ line: String) {
    print("SFTP_PERF \(line)")
    if let path = ProcessInfo.processInfo.environment["SFTP_PERF_OUTPUT"] {
        let entry = line + "\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data(entry.utf8))
        }
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
