import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPOperationTests {
    @Test func limitsAreDecoded() async throws {
        try await withMemoryClient { client, _ in
            let limits = try await client.limits()
            #expect(
                limits
                    == SFTPLimits(
                        maximumPacketLength: 262_144, maximumReadLength: 65_536,
                        maximumWriteLength: 65_536, maximumOpenHandles: 1024
                    )
            )
        }
    }

    @Test func extensionsFailWithoutServerSupport() async throws {
        let server = MemoryServer()
        server.configure { $0.extensions = [:] }
        try await withMemoryClient(server) { client, _ in
            await expectError(.unsupportedExtension("limits@openssh.com")) { _ = try await client.limits() }
            await expectError(.unsupportedExtension("expand-path@openssh.com")) {
                _ = try await client.expandPath("~")
            }
            await expectError(.unsupportedExtension("hardlink@openssh.com")) {
                try await client.hardlink(at: "/b", to: "/a")
            }
            await expectError(.unsupportedExtension("copy-data")) {
                let handle = SFTPHandle(bytes: Data([1]))
                try await client.copyData(from: handle, offset: 0, length: 0, to: handle, at: 0)
            }
        }
    }

    @Test func expandPathResolvesTheTilde() async throws {
        try await withMemoryClient { client, _ in
            let expanded = try await client.expandPath("~/docs")
            #expect(expanded == "/home/user/docs")
        }
    }

    @Test func hardlinkSharesTheFile() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/a", Data("abc".utf8)) }
        try await withMemoryClient(server) { client, server in
            try await client.hardlink(at: "/b", to: "/a")
            #expect(server.fileData("/b") == Data("abc".utf8))
            await expectServerStatus(.failure) { try await client.hardlink(at: "/b", to: "/a") }
        }
    }

    @Test func copyDataCopiesInsideTheServer() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/src", Data("0123456789".utf8)) }
        try await withMemoryClient(server) { client, server in
            let source = try await client.open("/src", flags: [.read])
            let target = try await client.open("/dst", flags: [.write, .create])
            try await client.copyData(from: source, offset: 2, length: 5, to: target, at: 1)
            try await client.closeHandle(source)
            try await client.closeHandle(target)
            #expect(server.fileData("/dst") == Data([0] + Array("23456".utf8)))
        }
    }

    @Test func extendedRequestReturnsTheReply() async throws {
        try await withMemoryClient { client, _ in
            let reply = try await client.extendedRequest("limits@openssh.com")
            #expect(reply.count == 32)
            let ok = try await client.extendedRequest("fsync@openssh.com", payload: Data([0, 0, 0, 1, 1]))
            #expect(ok.isEmpty)
            await expectServerStatus(.operationUnsupported) {
                _ = try await client.extendedRequest("unknown@example.com")
            }
        }
    }

    @Test func existsDistinguishesMissingFromFailing() async throws {
        let server = MemoryServer()
        server.configure {
            $0.setFile("/a", Data())
            $0.setSymlink("/dangling", target: "/nowhere")
        }
        try await withMemoryClient(server) { client, server in
            let present = try await client.exists("/a")
            let missing = try await client.exists("/b")
            let dangling = try await client.exists("/dangling")
            #expect(present)
            #expect(!missing)
            #expect(dangling)
            server.configure {
                $0.intercept = { request, server in
                    guard request.type == SFTPPacketType.lstat.rawValue else {
                        return .handle
                    }
                    return .reply([server.statusPacket(request.id, .permissionDenied)])
                }
            }
            await expectServerStatus(.permissionDenied) { _ = try await client.exists("/a") }
        }
    }

    @Test func permissionsAndOwnerAreSet() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/a", Data()) }
        try await withMemoryClient(server) { client, server in
            try await client.setPermissions("/a", to: 0o100640)
            #expect(server.nodes["/a"]?.mode == 0o640)
        }
    }

    @Test func ownerIsSentAsUserAndGroupIDs() async throws {
        let server = MemoryServer()
        server.configure { $0.setFile("/a", Data()) }
        try await withMemoryClient(server) { client, server in
            try await client.setOwner("/a", user: 501, group: 20)
            let body = server.lastBody(ofType: SFTPPacketType.setstat.rawValue)
            var reader = SFTPReader(body ?? Data())
            _ = try reader.readPath()
            let attributes = try reader.readAttributes()
            #expect(attributes.userID == 501)
            #expect(attributes.groupID == 20)
            #expect(attributes.permissions == nil)
        }
    }

    @Test func symlinkSendsTheTargetFirst() async throws {
        try await withMemoryClient { client, server in
            try await client.symlink(at: "/link", to: "target")
            let target = try await client.readlink("/link")
            #expect(target == "target")
        }
    }
}

func expectServerStatus(_ expected: SFTPStatus, of body: @Sendable () async throws -> Void) async {
    do {
        try await body()
        Issue.record("Expected status \(expected)")
    } catch SFTPError.serverStatus(let code, _) {
        #expect(code == expected)
    } catch {
        Issue.record("Wrong error: \(error)")
    }
}
