import Foundation
import Testing

@testable import TermosSFTP

final class FakeSFTPChannel: SFTPChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var inbound = Data()
    private var parked: [CheckedContinuation<Data?, Error>] = []
    private var closed = false
    private var readError: (any Error)?
    private var maxChunk = Int.max
    private var parser = SFTPPacketParser()
    private(set) var writeCount = 0
    let server: FakeSFTPServer

    init(server: FakeSFTPServer) {
        self.server = server
    }

    func setMaxReadChunk(_ count: Int) {
        lock.withLock { maxChunk = max(1, count) }
    }

    func failReads(with error: (any Error)?) {
        let waiting: [CheckedContinuation<Data?, Error>] = lock.withLock {
            readError = error
            let waiting = parked
            parked.removeAll()
            return waiting
        }
        for continuation in waiting {
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume(returning: nil)
            }
        }
    }

    func read() async throws -> Data? {
        let decision: Decision = lock.withLock {
            if !inbound.isEmpty {
                return .data(takeChunkLocked())
            }
            if closed {
                return .end
            }
            if let readError {
                return .failure(readError)
            }
            return .park
        }
        switch decision {
        case .data(let data):
            return data
        case .end:
            return nil
        case .failure(let error):
            throw error
        case .park:
            return try await withCheckedThrowingContinuation { continuation in
                let action: Decision = lock.withLock {
                    if !inbound.isEmpty {
                        return .data(takeChunkLocked())
                    }
                    if closed {
                        return .end
                    }
                    if let readError {
                        return .failure(readError)
                    }
                    parked.append(continuation)
                    return .park
                }
                switch action {
                case .data(let data):
                    continuation.resume(returning: data)
                case .end:
                    continuation.resume(returning: nil)
                case .failure(let error):
                    continuation.resume(throwing: error)
                case .park:
                    break
                }
            }
        }
    }

    func write(_ data: Data) async throws {
        let outcome: (closed: Bool, resumes: [CheckedContinuation<Data?, Error>]) =
            lock.withLock {
                if closed {
                    return (true, [])
                }
                writeCount += 1
                parser.append(data)
                while let packet = try? parser.nextPacket() {
                    for reply in server.replies(type: packet.type, payload: packet.payload) {
                        inbound.append(reply)
                    }
                }
                var resumes: [CheckedContinuation<Data?, Error>] = []
                while let first = parked.first, !inbound.isEmpty {
                    parked.removeFirst()
                    resumes.append(first)
                }
                return (false, resumes)
            }
        if outcome.closed {
            throw SFTPError.closed
        }
        for continuation in outcome.resumes {
            let chunk = lock.withLock { takeChunkLocked() }
            continuation.resume(returning: chunk)
        }
    }

    func close() async {
        let waiting: [CheckedContinuation<Data?, Error>] = lock.withLock {
            closed = true
            let waiting = parked
            parked.removeAll()
            return waiting
        }
        for continuation in waiting {
            continuation.resume(returning: nil)
        }
    }

    private func takeChunkLocked() -> Data {
        let count = min(maxChunk, inbound.count)
        var chunk = Data()
        chunk.reserveCapacity(count)
        chunk.append(contentsOf: inbound.prefix(count))
        if count == inbound.count {
            inbound = Data()
        } else {
            var rest = Data()
            rest.reserveCapacity(inbound.count - count)
            rest.append(contentsOf: inbound.dropFirst(count))
            inbound = rest
        }
        return chunk
    }

    private enum Decision {
        case data(Data)
        case end
        case failure(any Error)
        case park
    }
}

final class FakeSFTPServer: @unchecked Sendable {
    enum ReplyCorruption {
        case wrongID
        case unknownType
    }

    struct Behavior {
        var content = Data()
        var extensions: [String: String] = [
            "posix-rename@openssh.com": "1",
            "statvfs@openssh.com": "2",
            "fsync@openssh.com": "1",
        ]
        var maxReadChunk: Int?
        var hangReads = false
        var hangAll = false
        var corruptNext: ReplyCorruption?
        var reverseBatches = 0
        var directoryEntries: [String]?
    }

    private var behavior = Behavior()
    private let lock = NSLock()
    private var handles: [UInt32: String] = [:]
    private var nextHandle: UInt32 = 1
    private var openCount = 0
    private var readCount = 0
    private var openHandles = Set<UInt32>()
    private var closedHandles = Set<UInt32>()
    private var receivedWrites: [(offset: UInt64, bytes: Data)] = []
    private var sawClassicRename = false
    private var sawPosixRename = false
    private var sawStatvfs = false
    private var sawFsync = false
    private var reverseBuffer: [Data] = []
    private var servedDirectories = Set<UInt32>()

    func updateBehavior(_ mutate: (inout Behavior) -> Void) {
        lock.lock()
        mutate(&behavior)
        lock.unlock()
    }

    func snapshot() -> (
        openCount: Int, readCount: Int, openHandles: Set<UInt32>,
        closedHandles: Set<UInt32>, writes: [(offset: UInt64, bytes: Data)],
        sawClassicRename: Bool, sawPosixRename: Bool, sawStatvfs: Bool, sawFsync: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (
            openCount, readCount, openHandles, closedHandles, receivedWrites,
            sawClassicRename, sawPosixRename, sawStatvfs, sawFsync
        )
    }

    func replies(type: UInt8, payload: Data) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        var out = computeReplies(type: type, payload: payload)
        if type != SFTPPacketType.initialize.rawValue, let corruption = behavior.corruptNext {
            var reader = SFTPReader(payload)
            if let id = try? reader.readUInt32(), let first = out.first {
                behavior.corruptNext = nil
                switch corruption {
                case .wrongID:
                    out = [patchReplyID(first, id: id &+ 1000)] + out
                case .unknownType:
                    out = [unknownReply(id: id)] + out
                }
            }
        }
        return out
    }

    private func computeReplies(type: UInt8, payload: Data) -> [Data] {
        if type == SFTPPacketType.initialize.rawValue {
            var writer = SFTPWriter()
            writer.writeByte(SFTPPacketType.version.rawValue)
            writer.writeUInt32(3)
            for (name, value) in behavior.extensions {
                writer.writeString(name)
                writer.writeString(value)
            }
            return [frame(writer.data)]
        }
        var reader = SFTPReader(payload)
        guard let id = try? reader.readUInt32() else {
            return []
        }
        if behavior.hangAll {
            return []
        }
        switch type {
        case SFTPPacketType.open.rawValue:
            guard let path = try? reader.readString() else {
                return [status(id: id, code: .badMessage)]
            }
            openCount += 1
            let handle = nextHandle
            nextHandle += 1
            handles[handle] = path
            openHandles.insert(handle)
            return [handleReply(id: id, handle: handle)]
        case SFTPPacketType.close.rawValue:
            if let handle = try? readHandle(&reader) {
                openHandles.remove(handle)
                closedHandles.insert(handle)
            }
            return [status(id: id, code: .ok)]
        case SFTPPacketType.read.rawValue:
            if behavior.hangReads {
                return []
            }
            readCount += 1
            guard let handle = try? readHandle(&reader),
                let offset = try? reader.readUInt64(),
                let length = try? reader.readUInt32(),
                handles[handle] != nil
            else {
                return [status(id: id, code: .badMessage)]
            }
            let content = behavior.content
            let start = min(offset, UInt64(content.count))
            let end = min(start + UInt64(length), UInt64(content.count))
            var slice = content[Int(start)..<Int(end)]
            if let cap = behavior.maxReadChunk, slice.count > cap {
                slice = slice.prefix(cap)
            }
            let reply = dataReply(id: id, bytes: Data(slice))
            if behavior.reverseBatches > 0 {
                reverseBuffer.append(reply)
                if reverseBuffer.count >= behavior.reverseBatches {
                    let reversed = reverseBuffer.reversed()
                    reverseBuffer.removeAll()
                    return Array(reversed)
                }
                return []
            }
            return [reply]
        case SFTPPacketType.write.rawValue:
            guard let handle = try? readHandle(&reader),
                let offset = try? reader.readUInt64(),
                let bytes = try? reader.readStringBytes(),
                handles[handle] != nil
            else {
                return [status(id: id, code: .badMessage)]
            }
            receivedWrites.append((offset: offset, bytes: bytes))
            let need = offset + UInt64(bytes.count)
            if need > UInt64(behavior.content.count) {
                behavior.content.append(
                    contentsOf: repeatElement(0, count: Int(need) - behavior.content.count)
                )
            }
            behavior.content.replaceSubrange(
                Int(offset)..<Int(offset) + bytes.count, with: bytes
            )
            return [status(id: id, code: .ok)]
        case SFTPPacketType.stat.rawValue, SFTPPacketType.lstat.rawValue:
            return [attrsReply(id: id, size: UInt64(behavior.content.count))]
        case SFTPPacketType.rename.rawValue:
            sawClassicRename = true
            return [status(id: id, code: .ok)]
        case SFTPPacketType.opendir.rawValue:
            let handle = nextHandle
            nextHandle += 1
            handles[handle] = "/fake"
            openHandles.insert(handle)
            return [handleReply(id: id, handle: handle)]
        case SFTPPacketType.readdir.rawValue:
            guard let handle = try? readHandle(&reader) else {
                return [status(id: id, code: .badMessage)]
            }
            if let entries = behavior.directoryEntries, !servedDirectories.contains(handle) {
                servedDirectories.insert(handle)
                return [nameReply(id: id, names: entries)]
            }
            return [status(id: id, code: .endOfFile)]
        case SFTPPacketType.realpath.rawValue:
            guard let path = try? reader.readString() else {
                return [status(id: id, code: .badMessage)]
            }
            return [nameReply(id: id, names: [path])]
        case SFTPPacketType.setstat.rawValue, SFTPPacketType.fsetstat.rawValue,
            SFTPPacketType.mkdir.rawValue, SFTPPacketType.rmdir.rawValue,
            SFTPPacketType.remove.rawValue, SFTPPacketType.readlink.rawValue,
            SFTPPacketType.symlink.rawValue:
            return [status(id: id, code: .ok)]
        case SFTPPacketType.extended.rawValue:
            guard let name = try? reader.readString() else {
                return [status(id: id, code: .badMessage)]
            }
            switch name {
            case "posix-rename@openssh.com":
                sawPosixRename = true
                return [status(id: id, code: .ok)]
            case "statvfs@openssh.com":
                sawStatvfs = true
                return [statvfsReply(id: id)]
            case "fsync@openssh.com":
                sawFsync = true
                return [status(id: id, code: .ok)]
            default:
                return [status(id: id, code: .operationUnsupported)]
            }
        default:
            return [status(id: id, code: .operationUnsupported)]
        }
    }

    private func frame(_ body: Data) -> Data {
        var packet = Data()
        let length = UInt32(body.count)
        packet.append(UInt8((length >> 24) & 0xff))
        packet.append(UInt8((length >> 16) & 0xff))
        packet.append(UInt8((length >> 8) & 0xff))
        packet.append(UInt8(length & 0xff))
        packet.append(body)
        return packet
    }

    private func status(id: UInt32, code: SFTPStatus) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.status.rawValue)
        writer.writeUInt32(id)
        writer.writeUInt32(code.rawValue)
        writer.writeString(code == .ok ? "Success" : "Failure")
        writer.writeString("")
        return frame(writer.data)
    }

    private func handleReply(id: UInt32, handle: UInt32) -> Data {
        var bytes = Data(count: 4)
        bytes[0] = UInt8((handle >> 24) & 0xff)
        bytes[1] = UInt8((handle >> 16) & 0xff)
        bytes[2] = UInt8((handle >> 8) & 0xff)
        bytes[3] = UInt8(handle & 0xff)
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.handle.rawValue)
        writer.writeUInt32(id)
        writer.writeBytes(bytes)
        return frame(writer.data)
    }

    private func dataReply(id: UInt32, bytes: Data) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.data.rawValue)
        writer.writeUInt32(id)
        writer.writeBytes(bytes)
        return frame(writer.data)
    }

    private func attrsReply(id: UInt32, size: UInt64) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.attrs.rawValue)
        writer.writeUInt32(id)
        writer.writeAttributes(SFTPAttributes(size: size, permissions: 0o100644))
        return frame(writer.data)
    }

    private func nameReply(id: UInt32, names: [String]) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.name.rawValue)
        writer.writeUInt32(id)
        writer.writeUInt32(UInt32(names.count))
        for name in names {
            writer.writeString(name)
            writer.writeString(name)
            writer.writeAttributes(SFTPAttributes())
        }
        return frame(writer.data)
    }

    private func statvfsReply(id: UInt32) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.extendedReply.rawValue)
        writer.writeUInt32(id)
        for value: UInt64 in [4096, 4096, 1000, 900, 800, 700, 600, 500, 42, 0, 255] {
            writer.writeUInt64(value)
        }
        return frame(writer.data)
    }

    private func unknownReply(id: UInt32) -> Data {
        var body = Data([250])
        var writer = SFTPWriter()
        writer.writeUInt32(id)
        writer.writeString("junk")
        body.append(writer.data)
        return frame(body)
    }

    private func patchReplyID(_ packet: Data, id: UInt32) -> Data {
        var patched = packet
        patched[5] = UInt8((id >> 24) & 0xff)
        patched[6] = UInt8((id >> 16) & 0xff)
        patched[7] = UInt8((id >> 8) & 0xff)
        patched[8] = UInt8(id & 0xff)
        return patched
    }

    private func readHandle(_ reader: inout SFTPReader) throws -> UInt32 {
        let bytes = try reader.readStringBytes()
        guard bytes.count == 4 else {
            throw SFTPError.badMessage
        }
        return (UInt32(bytes[bytes.startIndex]) << 24)
            | (UInt32(bytes[bytes.startIndex + 1]) << 16)
            | (UInt32(bytes[bytes.startIndex + 2]) << 8)
            | UInt32(bytes[bytes.startIndex + 3])
    }
}
