import Foundation

enum SFTPPacketType: UInt8, Sendable {
    case initialize = 1
    case version = 2
    case open = 3
    case close = 4
    case read = 5
    case write = 6
    case lstat = 7
    case fstat = 8
    case setstat = 9
    case fsetstat = 10
    case opendir = 11
    case readdir = 12
    case remove = 13
    case mkdir = 14
    case rmdir = 15
    case realpath = 16
    case stat = 17
    case rename = 18
    case readlink = 19
    case symlink = 20
    case status = 101
    case handle = 102
    case data = 103
    case name = 104
    case attrs = 105
    case extended = 200
    case extendedReply = 201

    /// Requests that can change something on the server. An extended
    /// request counts unless its caller knows better.
    var changesTheServer: Bool {
        switch self {
        case .write, .remove, .mkdir, .rmdir, .rename, .symlink, .setstat, .fsetstat, .extended:
            return true
        default:
            return false
        }
    }
}

struct SFTPReader {
    private let data: Data
    private let base: Data.Index
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.base = data.startIndex
        self.offset = 0
    }

    var isAtEnd: Bool {
        offset >= data.count
    }

    var remaining: Int {
        data.count - offset
    }

    mutating func readByte() throws -> UInt8 {
        guard remaining >= 1 else {
            throw SFTPError.badMessage
        }
        let value = data[base + offset]
        offset += 1
        return value
    }

    mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else {
            throw SFTPError.badMessage
        }
        let i = base + offset
        let value = (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
        offset += 4
        return value
    }

    mutating func readUInt64() throws -> UInt64 {
        let high = UInt64(try readUInt32())
        let low = UInt64(try readUInt32())
        return (high << 32) | low
    }

    mutating func readBytes(count: Int) throws -> Data {
        guard count >= 0, remaining >= count else {
            throw SFTPError.badMessage
        }
        let range = (base + offset)..<(base + offset + count)
        offset += count
        return Data(data[range])
    }

    mutating func readStringBytes() throws -> Data {
        let count = try readUInt32()
        guard count <= UInt32(remaining) else {
            throw SFTPError.badMessage
        }
        return try readBytes(count: Int(count))
    }

    // Text for messages and extension names. Invalid UTF-8 is replaced, so
    // names that address files go through readPath.
    mutating func readString() throws -> String {
        String(decoding: try readStringBytes(), as: UTF8.self)
    }

    mutating func readPath() throws -> SFTPPath {
        SFTPPath(bytes: try readStringBytes())
    }

    mutating func readAttributes() throws -> SFTPAttributes {
        let flags = try readUInt32()
        let known: UInt32 = 0x1 | 0x2 | 0x4 | 0x8 | 0x8000_0000
        guard flags & ~known == 0 else {
            throw SFTPError.badMessage
        }
        var attributes = SFTPAttributes()
        if flags & 0x1 != 0 {
            attributes.size = try readUInt64()
        }
        if flags & 0x2 != 0 {
            attributes.userID = try readUInt32()
            attributes.groupID = try readUInt32()
        }
        if flags & 0x4 != 0 {
            attributes.permissions = try readUInt32()
        }
        if flags & 0x8 != 0 {
            attributes.accessedAt = try readUInt32()
            attributes.modifiedAt = try readUInt32()
        }
        if flags & 0x8000_0000 != 0 {
            let count = try readUInt32()
            guard count <= 256 else {
                throw SFTPError.badMessage
            }
            var extended: [SFTPExtendedAttribute] = []
            extended.reserveCapacity(Int(count))
            for _ in 0..<count {
                extended.append(
                    SFTPExtendedAttribute(name: try readString(), value: try readString())
                )
            }
            attributes.extended = extended
        }
        return attributes
    }
}

struct SFTPWriter {
    var data = Data()
    /// Set when a field is larger than a request can be. The field is not
    /// copied, so a huge caller value is never duplicated before the request
    /// is refused.
    private(set) var oversizedLength: Int?

    private mutating func rejects(_ count: Int) -> Bool {
        guard count > SFTPProtocol.maximumRequestLength else {
            return false
        }
        oversizedLength = max(oversizedLength ?? 0, count)
        return true
    }

    mutating func writeRaw(_ bytes: Data) {
        guard !rejects(bytes.count) else {
            return
        }
        data.append(bytes)
    }

    mutating func writeByte(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeUInt32(_ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    mutating func writeUInt64(_ value: UInt64) {
        writeUInt32(UInt32((value >> 32) & 0xffff_ffff))
        writeUInt32(UInt32(value & 0xffff_ffff))
    }

    mutating func writeBytes(_ bytes: Data) {
        guard !rejects(bytes.count) else {
            return
        }
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func writeString(_ value: String) {
        guard !rejects(value.utf8.count) else {
            return
        }
        writeBytes(Data(value.utf8))
    }

    mutating func writePath(_ path: SFTPPath) {
        writeBytes(path.bytes)
    }

    mutating func writeHandle(_ handle: SFTPHandle) {
        writeBytes(handle.bytes)
    }

    mutating func writeAttributes(_ attributes: SFTPAttributes) {
        var flags: UInt32 = 0
        if attributes.size != nil { flags |= 0x1 }
        if attributes.userID != nil || attributes.groupID != nil { flags |= 0x2 }
        if attributes.permissions != nil { flags |= 0x4 }
        if attributes.accessedAt != nil || attributes.modifiedAt != nil { flags |= 0x8 }
        if !attributes.extended.isEmpty { flags |= 0x8000_0000 }
        writeUInt32(flags)
        if let size = attributes.size {
            writeUInt64(size)
        }
        if attributes.userID != nil || attributes.groupID != nil {
            writeUInt32(attributes.userID ?? 0)
            writeUInt32(attributes.groupID ?? 0)
        }
        if let permissions = attributes.permissions {
            writeUInt32(permissions)
        }
        if attributes.accessedAt != nil || attributes.modifiedAt != nil {
            writeUInt32(attributes.accessedAt ?? 0)
            writeUInt32(attributes.modifiedAt ?? 0)
        }
        if !attributes.extended.isEmpty {
            writeUInt32(UInt32(attributes.extended.count))
            for attribute in attributes.extended {
                writeString(attribute.name)
                writeString(attribute.value)
            }
        }
    }
}

enum SFTPResponse: Sendable {
    case status(id: UInt32, code: SFTPStatus, message: String)
    case handle(id: UInt32, handle: SFTPHandle)
    case data(id: UInt32, bytes: Data)
    case name(id: UInt32, entries: [SFTPEntry])
    case attributes(id: UInt32, attributes: SFTPAttributes)
    case extendedReply(id: UInt32, payload: Data)
}

enum SFTPProtocol {
    static let version: UInt32 = 3

    // The length field counts the type byte plus the payload. Anything above
    // 256 KiB of payload is rejected before allocating.
    static let maximumPacketLength: UInt32 = 262_144 + 16

    // Servers refuse requests above 256 KiB. Checking here also keeps the
    // UInt32 length fields below from overflowing.
    static let maximumRequestLength = 262_144

    // Space left for file data in a write request after the handle, offset
    // and header fields.
    static let maximumWriteLength = maximumRequestLength - 1024

    static func initializePacket() -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.initialize.rawValue)
        writer.writeUInt32(version)
        return frame(writer.data)
    }

    static func requestPacket(
        type: SFTPPacketType,
        id: UInt32,
        fill: (inout SFTPWriter) -> Void
    ) throws -> Data {
        var writer = SFTPWriter()
        writer.writeByte(type.rawValue)
        writer.writeUInt32(id)
        fill(&writer)
        if let oversized = writer.oversizedLength {
            throw SFTPError.requestTooLarge(length: oversized)
        }
        guard writer.data.count <= maximumRequestLength else {
            throw SFTPError.requestTooLarge(length: writer.data.count)
        }
        return frame(writer.data)
    }

    static func parseVersion(_ payload: Data) throws -> (UInt32, [String: String]) {
        var reader = SFTPReader(payload)
        let version = try reader.readUInt32()
        var extensions: [String: String] = [:]
        while !reader.isAtEnd {
            extensions[try reader.readString()] = try reader.readString()
        }
        return (version, extensions)
    }

    static func decodeResponse(type: UInt8, payload: Data) throws -> SFTPResponse {
        var reader = SFTPReader(payload)
        let id = try reader.readUInt32()
        switch type {
        case SFTPPacketType.status.rawValue:
            let code = SFTPStatus(rawValue: try reader.readUInt32())
            // Some servers omit the message and the language tag.
            let message = reader.isAtEnd ? "" : try reader.readString()
            if !reader.isAtEnd {
                _ = try reader.readString()
            }
            return .status(id: id, code: code, message: message)
        case SFTPPacketType.handle.rawValue:
            return .handle(id: id, handle: SFTPHandle(bytes: try reader.readStringBytes()))
        case SFTPPacketType.data.rawValue:
            return .data(id: id, bytes: try reader.readStringBytes())
        case SFTPPacketType.name.rawValue:
            let count = try reader.readUInt32()
            guard count <= 65_536 else {
                throw SFTPError.badMessage
            }
            var entries: [SFTPEntry] = []
            entries.reserveCapacity(Int(min(count, 256)))
            for _ in 0..<count {
                let name = try reader.readPath()
                let longname = try reader.readString()
                let attributes: SFTPAttributes
                do {
                    attributes = try reader.readAttributes()
                } catch SFTPError.badMessage {
                    throw SFTPError.malformedEntry(name: name.string)
                }
                entries.append(SFTPEntry(name: name, longname: longname, attributes: attributes))
            }
            return .name(id: id, entries: entries)
        case SFTPPacketType.attrs.rawValue:
            return .attributes(id: id, attributes: try reader.readAttributes())
        case SFTPPacketType.extendedReply.rawValue:
            return .extendedReply(id: id, payload: try reader.readBytes(count: reader.remaining))
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    static func decodeStatVFS(_ payload: Data) throws -> SFTPStatVFS {
        var reader = SFTPReader(payload)
        let values = try (0..<11).map { _ in try reader.readUInt64() }
        guard reader.isAtEnd else {
            throw SFTPError.badMessage
        }
        return SFTPStatVFS(
            blockSize: values[0],
            fragmentSize: values[1],
            blocks: values[2],
            blocksFree: values[3],
            blocksAvailable: values[4],
            files: values[5],
            filesFree: values[6],
            filesAvailable: values[7],
            fileSystemID: values[8],
            mountFlags: values[9],
            maxNameLength: values[10]
        )
    }

    private static func frame(_ body: Data) -> Data {
        var packet = Data()
        packet.reserveCapacity(body.count + 4)
        let length = UInt32(body.count)
        packet.append(UInt8((length >> 24) & 0xff))
        packet.append(UInt8((length >> 16) & 0xff))
        packet.append(UInt8((length >> 8) & 0xff))
        packet.append(UInt8(length & 0xff))
        packet.append(body)
        return packet
    }
}

struct SFTPPacketParser {
    private var buffer = Data()
    private var consumed = 0

    mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    mutating func nextPacket() throws -> (type: UInt8, payload: Data)? {
        guard buffer.count - consumed >= 4 else {
            return nil
        }
        let base = buffer.startIndex + consumed
        let length = (UInt32(buffer[base]) << 24)
            | (UInt32(buffer[base + 1]) << 16)
            | (UInt32(buffer[base + 2]) << 8)
            | UInt32(buffer[base + 3])
        guard length >= 1 else {
            throw SFTPError.badMessage
        }
        guard length <= SFTPProtocol.maximumPacketLength else {
            throw SFTPError.packetTooLarge(length: length)
        }
        let total = 4 + Int(length)
        guard buffer.count - consumed >= total else {
            return nil
        }
        let type = buffer[base + 4]
        let payload = Data(buffer[(base + 5)..<(base + total)])
        consumed += total
        if consumed == buffer.count {
            buffer = Data()
            consumed = 0
        } else if consumed > 1024 * 1024 {
            // Copy the tail: removeFirst only moves startIndex and keeps
            // every byte received so far alive.
            var fresh = Data()
            fresh.reserveCapacity(buffer.count - consumed)
            fresh.append(contentsOf: buffer[(buffer.startIndex + consumed)..<buffer.endIndex])
            buffer = fresh
            consumed = 0
        }
        return (type, payload)
    }
}
