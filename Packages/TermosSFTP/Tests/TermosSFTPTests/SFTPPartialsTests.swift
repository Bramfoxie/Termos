import Foundation
import Testing

@testable import TermosSFTP

private struct Partial {
    let target: SFTPPartialTarget
    let name: Data
    let record: Data
    var recordName: Data { ResumeKey.recordName(for: name) }

    init(_ fileName: String = "big.bin", identity: String = "me@host:22", path: String = "/r/big.bin") throws {
        let key = ResumeKey(identity: identity, path: Data(path.utf8), size: 9, modified: 1)
        target = SFTPPartialTarget(name: Data(fileName.utf8), remotePath: "/r/big.bin")
        name = key.stagingName(for: Data(fileName.utf8))
        record = try key.record()
    }

    var nameText: String { String(decoding: name, as: UTF8.self) }
    var recordText: String { String(decoding: recordName, as: UTF8.self) }
}

/// Partials that must survive a removal for "me@host:22" and "/r/big.bin".
private func foreignPartials() throws -> [(name: String, recordName: String, record: Data)] {
    let own = try Partial()
    let otherIdentity = try Partial(identity: "you@host:22")
    let otherPath = try Partial(path: "/r/other.bin")
    let renamed = ".big.bin.\(String(repeating: "0", count: 32)).sftp-resume"
    return [
        (otherIdentity.nameText, otherIdentity.recordText, otherIdentity.record),
        (otherPath.nameText, otherPath.recordText, otherPath.record),
        (renamed, renamed + ".meta", own.record),
    ]
}

@Suite(.timeLimit(.minutes(1))) struct SFTPPartialsTests {
    @Test(arguments: ["a", "big.bin", String(repeating: "é", count: 80)])
    func recordNamesFollowTheStagingName(_ fileName: String) throws {
        let partial = try Partial(fileName)
        #expect(ResumeKey.isRecordName(partial.recordName, of: partial.target.name))
        #expect(ResumeKey.stagingName(ofRecord: partial.recordName) == partial.name)
        #expect(!ResumeKey.isRecordName(partial.name, of: partial.target.name))
        #expect(!ResumeKey.isRecordName(partial.recordName, of: Data("other".utf8)))
    }

    @Test func onlyMatchingLocalPartialsAreRemoved() async throws {
        try await withTemporaryDirectory("partials") { directory in
            let own = try Partial()
            try Data("half".utf8).write(to: directory.appendingPathComponent(own.nameText))
            try own.record.write(to: directory.appendingPathComponent(own.recordText))
            var kept: [String] = []
            for foreign in try foreignPartials() {
                try Data("half".utf8).write(to: directory.appendingPathComponent(foreign.name))
                try foreign.record.write(to: directory.appendingPathComponent(foreign.recordName))
                kept += [foreign.name, foreign.recordName]
            }

            #expect(SFTPClient.removePartialDownloads(of: own.target, in: directory.path, resumeIdentity: "me@host:22"))
            #expect(try localNames(directory) == kept.sorted())
        }
    }

    @Test func aLinkInPlaceOfALocalRecordIsNotFollowed() async throws {
        try await withTemporaryDirectory("partials-link") { directory in
            let own = try Partial()
            let elsewhere = directory.appendingPathComponent("elsewhere")
            try own.record.write(to: elsewhere)
            try Data("half".utf8).write(to: directory.appendingPathComponent(own.nameText))
            try FileManager.default.createSymbolicLink(
                at: directory.appendingPathComponent(own.recordText), withDestinationURL: elsewhere)

            #expect(SFTPClient.removePartialDownloads(of: own.target, in: directory.path, resumeIdentity: "me@host:22"))
            #expect(try localNames(directory).count == 3)
        }
    }

    @Test func aMissingLocalDirectoryCountsAsRemoved() throws {
        let own = try Partial()
        #expect(SFTPClient.removePartialDownloads(of: own.target, in: "/nonexistent-partials", resumeIdentity: "x"))
    }

    @Test func onlyMatchingRemotePartialsAreRemoved() async throws {
        let server = MemoryServer()
        let own = try Partial()
        let foreign = try foreignPartials()
        server.configure {
            $0.nodes["/r"] = MemoryServer.Entry(kind: .directory, mode: 0o755)
            $0.maxReadChunk = 16
            $0.setFile("/r/" + own.nameText, Data("half".utf8))
            $0.setFile("/r/" + own.recordText, own.record)
            for partial in foreign {
                $0.setFile("/r/" + partial.name, Data("half".utf8))
                $0.setFile("/r/" + partial.recordName, partial.record)
            }
        }
        try await withTransfer(server) { client, server, _ in
            let left = await client.removePartialUploads(of: [own.target], in: "/r", resumeIdentity: "me@host:22")
            #expect(left.isEmpty)
            #expect(server.entry("/r/" + own.nameText) == nil)
            #expect(server.entry("/r/" + own.recordText) == nil)
            for partial in foreign {
                #expect(server.entry("/r/" + partial.name) != nil)
                #expect(server.entry("/r/" + partial.recordName) != nil)
            }
            #expect(server.openHandleCount == 0)
        }
    }

    @Test func aPartialThatStaysIsReported() async throws {
        let server = MemoryServer()
        let own = try Partial()
        server.configure {
            $0.nodes["/r"] = MemoryServer.Entry(kind: .directory, mode: 0o755)
            $0.setFile("/r/" + own.nameText, Data("half".utf8))
            $0.setFile("/r/" + own.recordText, own.record)
            $0.intercept = { request, server in
                guard request.type == SFTPPacketType.remove.rawValue else { return .handle }
                return .reply([server.statusPacket(request.id, .permissionDenied)])
            }
        }
        try await withTransfer(server) { client, _, _ in
            let left = await client.removePartialUploads(of: [own.target], in: "/r", resumeIdentity: "me@host:22")
            #expect(left == [own.target])
            let missing = await client.removePartialUploads(of: [own.target], in: "/gone", resumeIdentity: "me@host:22")
            #expect(missing.isEmpty)
        }
    }
}
