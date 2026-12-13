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
            let markers = markerPlan(size: size, stride: 128 * 1024)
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
                let sampler = ResidentSizeSampler()
                defer { _ = sampler.stop() }
                try await client.upload(localURL: local, to: remoteChild(dir, "big"))
                let back = dir.appendingPathComponent("back.bin")
                try await client.download(remotePath: remoteChild(dir, "big"), to: back)
                let growth = sampler.stop()
                #expect(try fileSize(of: back) == size)
                try checkMarkers(at: back, markers: markers)
                #expect(try filesAreEqual(local, back))
                recordPerf("fiveGiB_residentGrowthMiB=\(growth / 1024 / 1024)")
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
            let markers = markerPlan(size: size, stride: 32 * 1024)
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
                #expect(try filesAreEqual(local, back))
                let uploadMBps = Double(size) / 1_000_000 / uploadElapsed.seconds
                let downloadMBps = Double(size) / 1_000_000 / downloadElapsed.seconds
                recordPerf("upload_1GiB_MBps=\(uploadMBps)")
                recordPerf("download_1GiB_MBps=\(downloadMBps)")
                // A floor far below what the pipeline reaches. It catches a
                // transfer that waits for every reply, not a busy machine.
                #expect(uploadMBps > 10)
                #expect(downloadMBps > 10)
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

/// An 8 byte marker at every multiple of stride that holds its own offset, so
/// a chunk written at the wrong place shows up as a marker at the wrong
/// offset. The last 8 bytes carry a marker as well.
private func markerPlan(size: UInt64, stride: UInt64) -> [Marker] {
    var offsets = Array(Swift.stride(from: UInt64(0), to: size, by: Int(stride)))
    if size > 16 {
        offsets.append(size - 8)
    }
    return offsets.map { offset in
        Marker(offset: offset, bytes: (0..<8).map { UInt8(truncatingIfNeeded: (offset >> UInt64(8 * (7 - $0))) &+ 0x5A) })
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

/// Compares every byte, so zero-filled stretches between the markers are
/// checked too.
private func filesAreEqual(_ first: URL, _ second: URL) throws -> Bool {
    let one = try FileHandle(forReadingFrom: first)
    let two = try FileHandle(forReadingFrom: second)
    defer {
        try? one.close()
        try? two.close()
    }
    while true {
        let left = try one.read(upToCount: 4 * 1024 * 1024) ?? Data()
        let right = try two.read(upToCount: 4 * 1024 * 1024) ?? Data()
        if left != right {
            return false
        }
        if left.isEmpty {
            return true
        }
    }
}

private func fileSize(of url: URL) throws -> UInt64 {
    let values = try FileManager.default.attributesOfItem(atPath: url.path)
    return (values[.size] as? NSNumber)?.uint64Value ?? 0
}

/// Samples the resident size of this process while a transfer runs and
/// reports the largest increase over the size at the start. The sftp-server
/// child is not included.
private final class ResidentSizeSampler: @unchecked Sendable {
    private let lock = NSLock()
    private let baseline = ResidentSizeSampler.residentSize()
    private var highest: UInt64 = 0
    private var running = true

    init() {
        highest = baseline
        let sampler = self
        let worker = Thread {
            while sampler.isRunning {
                sampler.record(ResidentSizeSampler.residentSize())
                usleep(5_000)
            }
        }
        worker.start()
    }

    private var isRunning: Bool {
        lock.withLock { running }
    }

    private func record(_ value: UInt64) {
        lock.withLock { highest = max(highest, value) }
    }

    func stop() -> UInt64 {
        record(ResidentSizeSampler.residentSize())
        lock.withLock { running = false }
        return lock.withLock { highest > baseline ? highest - baseline : 0 }
    }

    static func residentSize() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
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
