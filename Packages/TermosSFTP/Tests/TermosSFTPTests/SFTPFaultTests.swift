import Foundation
import Testing

@testable import TermosSFTP

@Suite struct SFTPFaultTests {
    @Test func wrongIDReplyIsIgnored() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior {
            $0.content = patternData(count: 10_000)
            $0.corruptNext = .wrongID
        }
        try await withFakeClient(server: server) { client, _ in
            let attributes = try await client.stat("/remote.bin")
            #expect(attributes.size == 10_000)
        }
    }

    @Test func unknownTypeFailsRequestAndKeepsConnection() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior {
            $0.content = patternData(count: 10)
            $0.corruptNext = .unknownType
        }
        try await withFakeClient(server: server) { client, _ in
            let error = await fault(of: { _ = try await client.stat("/remote.bin") })
            #expect(error == SFTPError.unexpectedResponse)
            let size = try await client.stat("/remote.bin").size
            #expect(size == 10)
        }
    }

    @Test func renameFallsBackWithoutPosixExtension() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior { $0.extensions = [:] }
        try await withFakeClient(server: server) { client, _ in
            try await client.rename("/old", to: "/new")
            let state = server.snapshot()
            #expect(state.sawClassicRename)
            #expect(state.sawPosixRename == false)
        }
    }

    @Test func renameUsesPosixExtensionWhenOffered() async throws {
        let server = FakeSFTPServer()
        try await withFakeClient(server: server) { client, _ in
            try await client.rename("/old", to: "/new")
            #expect(server.snapshot().sawPosixRename)
        }
    }

    @Test func missingExtensionsThrowTypedErrors() async throws {
        let server = FakeSFTPServer()
        server.updateBehavior { $0.extensions = [:] }
        let channel = FakeSFTPChannel(server: server)
        let client = SFTPClient(channel: channel)
        try await client.start()
        defer { await client.close(); await channel.close() }
        await expectError(SFTPError.unsupportedExtension("statvfs@openssh.com")) {
            _ = try await client.statVFS(at: "/")
        }
        await expectError(SFTPError.unsupportedExtension("fsync@openssh.com")) {
            let handle = SFTPHandle(bytes: Data([0]))
            try await client.fsync(handle)
        }
    }

    @Test func statvfsDecodesFakeReply() async throws {
        let server = FakeSFTPServer()
        try await withFakeClient(server: server) { client, _ in
            let info = try await client.statVFS(at: "/")
            #expect(info.blockSize == 4096)
            #expect(info.maxNameLength == 255)
            #expect(server.snapshot().sawStatvfs)
        }
    }

    private func fault(
        of body: @Sendable @escaping () async throws -> Void
    ) async -> SFTPError? {
        do {
            try await body()
            Issue.record("Expected an SFTPError")
            return nil
        } catch let error as SFTPError {
            return error
        } catch {
            Issue.record("Wrong error type: \(error)")
            return nil
        }
    }

    private func expectError(
        _ expected: SFTPError, of body: @Sendable @escaping () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("Expected \(expected)")
        } catch let error as SFTPError {
            #expect(error == expected)
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }

    private func expectCancellation(
        of body: @Sendable @escaping () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("Expected cancellation")
        } catch is CancellationError {
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }
}

func withFakeClient(
    server: FakeSFTPServer,
    perform body: (SFTPClient, URL) async throws -> Void
) async throws {
    try await withTemporaryDirectory("fake") { dir in
        let channel = FakeSFTPChannel(server: server)
        let client = SFTPClient(channel: channel)
        try await client.start()
        do {
            try await body(client, dir)
        } catch {
            await client.close()
            await channel.close()
            throw error
        }
        await client.close()
        await channel.close()
    }
}
