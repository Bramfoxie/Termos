import Foundation
import Testing

@testable import TermosSFTP

@Suite struct SFTPPacketTests {
    @Test func requestPacketRoundTrip() throws {
        let packet = try SFTPProtocol.requestPacket(type: .read, id: 42) { writer in
            writer.writeHandle(SFTPHandle(bytes: Data([9, 9, 9])))
            writer.writeUInt64(1024)
            writer.writeUInt32(100)
        }
        var parser = SFTPPacketParser()
        parser.append(packet)
        let parsed = try parser.nextPacket()
        #expect(parsed?.type == SFTPPacketType.read.rawValue)
        var reader = SFTPReader(parsed!.payload)
        #expect(try reader.readUInt32() == 42)
        #expect(try reader.readStringBytes() == Data([9, 9, 9]))
        #expect(try reader.readUInt64() == 1024)
        #expect(try reader.readUInt32() == 100)
        #expect(reader.isAtEnd)
    }

    @Test func truncatedPacketWaitsForMoreBytes() throws {
        let packet = try SFTPProtocol.requestPacket(type: .stat, id: 7) { writer in
            writer.writeString("/tmp")
        }
        var parser = SFTPPacketParser()
        parser.append(packet.prefix(3))
        #expect(try parser.nextPacket() == nil)
        parser.append(packet.dropFirst(3))
        let parsed = try parser.nextPacket()
        #expect(parsed?.type == SFTPPacketType.stat.rawValue)
        #expect(try parser.nextPacket() == nil)
    }

    @Test func zeroLengthPacketIsRejected() {
        var parser = SFTPPacketParser()
        parser.append(Data([0, 0, 0, 0, 1]))
        #expect(throws: SFTPError.badMessage) {
            try parser.nextPacket()
        }
    }

    @Test func oversizedLengthIsRejectedBeforeAllocating() {
        var parser = SFTPPacketParser()
        let tooBig = SFTPProtocol.maximumPacketLength + 1
        parser.append(
            Data([
                UInt8((tooBig >> 24) & 0xff), UInt8((tooBig >> 16) & 0xff),
                UInt8((tooBig >> 8) & 0xff), UInt8(tooBig & 0xff), 103,
            ])
        )
        do {
            _ = try parser.nextPacket()
            Issue.record("Expected packetTooLarge")
        } catch SFTPError.packetTooLarge(let length) {
            #expect(length == tooBig)
        } catch {
            Issue.record("Wrong error: \(error)")
        }
    }

    @Test func unknownResponseTypeIsRejected() {
        #expect(throws: SFTPError.unexpectedResponse) {
            try SFTPProtocol.decodeResponse(type: 250, payload: Data([0, 0, 0, 1]))
        }
    }

    @Test func truncatedResponseIsRejected() throws {
        var writer = SFTPWriter()
        writer.writeUInt32(3)
        writer.writeUInt32(0)
        let partial = Data(writer.data.prefix(6))
        #expect(throws: SFTPError.badMessage) {
            try SFTPProtocol.decodeResponse(
                type: SFTPPacketType.status.rawValue, payload: partial
            )
        }
    }

    @Test func attributesRoundTrip() throws {
        let original = SFTPAttributes(
            size: 5 * 1024 * 1024 * 1024,
            userID: 501,
            groupID: 20,
            permissions: 0o100644,
            accessedAt: 1_700_000_000,
            modifiedAt: 1_700_000_100,
            extended: [SFTPExtendedAttribute(name: "k", value: "v")]
        )
        var writer = SFTPWriter()
        writer.writeAttributes(original)
        var reader = SFTPReader(writer.data)
        #expect(try reader.readAttributes() == original)
    }

    @Test func attributesWithUnknownFlagsAreRejected() {
        var writer = SFTPWriter()
        writer.writeUInt32(0x10)
        writer.writeUInt32(1)
        var reader = SFTPReader(writer.data)
        #expect(throws: SFTPError.badMessage) {
            try reader.readAttributes()
        }
    }

    @Test func versionExchangeParsesExtensions() throws {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.version.rawValue)
        writer.writeUInt32(3)
        writer.writeString("posix-rename@openssh.com")
        writer.writeString("1")
        writer.writeString("statvfs@openssh.com")
        writer.writeString("2")
        var parser = SFTPPacketParser()
        parser.append(Data([0, 0, 0, UInt8(writer.data.count)]) + writer.data)
        let parsed = try parser.nextPacket()
        #expect(parsed?.type == SFTPPacketType.version.rawValue)
        let (version, extensions) = try SFTPProtocol.parseVersion(parsed!.payload)
        #expect(version == 3)
        #expect(extensions["posix-rename@openssh.com"] == "1")
        #expect(extensions["statvfs@openssh.com"] == "2")
    }

    @Test func initializePacketShape() throws {
        let packet = SFTPProtocol.initializePacket()
        var parser = SFTPPacketParser()
        parser.append(packet)
        let parsed = try parser.nextPacket()
        #expect(parsed?.type == SFTPPacketType.initialize.rawValue)
        var reader = SFTPReader(parsed!.payload)
        #expect(try reader.readUInt32() == 3)
        #expect(reader.isAtEnd)
    }

    @Test func nameResponseDecodesEntries() throws {
        var writer = SFTPWriter()
        writer.writeUInt32(9)
        writer.writeUInt32(1)
        writer.writeString("file.txt")
        writer.writeString("-rw-r--r-- 1 user group 12 Jan 1 file.txt")
        writer.writeAttributes(SFTPAttributes(size: 12, permissions: 0o100644))
        let response = try SFTPProtocol.decodeResponse(
            type: SFTPPacketType.name.rawValue, payload: writer.data
        )
        guard case .name(let id, let entries) = response else {
            Issue.record("Wrong response variant")
            return
        }
        #expect(id == 9)
        #expect(entries.count == 1)
        #expect(entries[0].filename == "file.txt")
        #expect(entries[0].attributes.size == 12)
    }

    @Test func statvfsReplyDecodes() throws {
        var writer = SFTPWriter()
        for value: UInt64 in [4096, 4096, 100, 90, 80, 70, 60, 50, 1234, 0, 255] {
            writer.writeUInt64(value)
        }
        let info = try SFTPProtocol.decodeStatVFS(writer.data)
        #expect(info.blockSize == 4096)
        #expect(info.blocks == 100)
        #expect(info.maxNameLength == 255)
    }

    @Test func nonUTF8NameSurvivesDecodeAndEncode() throws {
        let raw = Data([0x63, 0x61, 0x66, 0xE9])
        var writer = SFTPWriter()
        writer.writeUInt32(1)
        writer.writeUInt32(1)
        writer.writeBytes(raw)
        writer.writeString("longname")
        writer.writeAttributes(SFTPAttributes())
        let response = try SFTPProtocol.decodeResponse(
            type: SFTPPacketType.name.rawValue, payload: writer.data
        )
        guard case .name(_, let entries) = response else {
            Issue.record("Wrong response variant")
            return
        }
        #expect(entries[0].name.bytes == raw)
        #expect(entries[0].name.isValidUTF8 == false)
        var request = SFTPWriter()
        request.writePath(entries[0].name)
        var reader = SFTPReader(request.data)
        #expect(try reader.readStringBytes() == raw)
    }

    @Test func anEntryWithUnknownAttributeFlagsIsNamedInTheError() throws {
        var writer = SFTPWriter()
        writer.writeUInt32(1)
        writer.writeUInt32(2)
        writer.writeString("fine")
        writer.writeString("fine")
        writer.writeAttributes(SFTPAttributes())
        writer.writeString("weird")
        writer.writeString("weird")
        writer.writeUInt32(0x40)
        #expect(throws: SFTPError.malformedEntry(name: "weird")) {
            _ = try SFTPProtocol.decodeResponse(type: SFTPPacketType.name.rawValue, payload: writer.data)
        }
    }

    @Test func statusWithoutMessageOrLanguageTagDecodes() throws {
        var writer = SFTPWriter()
        writer.writeUInt32(5)
        writer.writeUInt32(2)
        let bare = try SFTPProtocol.decodeResponse(
            type: SFTPPacketType.status.rawValue, payload: writer.data
        )
        guard case .status(let id, let code, let message) = bare else {
            Issue.record("Wrong response variant")
            return
        }
        #expect(id == 5)
        #expect(code == .noSuchFile)
        #expect(message.isEmpty)
        writer.writeString("gone")
        let noTag = try SFTPProtocol.decodeResponse(
            type: SFTPPacketType.status.rawValue, payload: writer.data
        )
        guard case .status(_, _, let text) = noTag else {
            Issue.record("Wrong response variant")
            return
        }
        #expect(text == "gone")
    }

    @Test func oversizedRequestIsRejectedBeforeFraming() {
        #expect(throws: SFTPError.requestTooLarge(length: 1 + 4 + 4 + 300_000)) {
            try SFTPProtocol.requestPacket(type: .stat, id: 1) {
                $0.writeBytes(Data(count: 300_000))
            }
        }
    }

    @Test func pathAppendingAndComponents() {
        let base = SFTPPath("/a/b")
        #expect(base.appending("c").string == "/a/b/c")
        #expect(SFTPPath("/").appending("c").string == "/c")
        #expect(base.lastComponent.string == "b")
        #expect(base.parent.string == "/a")
        #expect(SFTPPath("/x").parent.string == "/")
        #expect(SFTPPath("x").parent.string == ".")
        for bad in ["", ".", "..", "a/b", "a\0b"] {
            #expect(SFTPPath(bad).isSingleComponent == false)
        }
        #expect(SFTPPath("ok name").isSingleComponent)
    }
}
