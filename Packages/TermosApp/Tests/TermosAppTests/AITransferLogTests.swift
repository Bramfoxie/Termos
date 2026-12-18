import Foundation
import TermosAI
import Testing

@testable import TermosApp

@MainActor
@Suite("AI transfers that never start", .removesDefaultsSuites, .serialized)
struct AITransferLogTests {
    private func logged(
        _ rig: AIRig, _ action: AIActivityEntry.Action, _ path: String, _ failure: AIServiceFailure
    ) async -> Bool {
        await eventually {
            rig.center.activity.entries.contains {
                $0.action == action && $0.result == .failed(failure) && $0.detail.contains(path) && $0.hostLabel == "web"
            }
        }
    }

    @Test func transfersOnALostConnectionAreLogged() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web")
        let session = try await rig.connect(host)
        rig.transport.connections.get().last?.drop()
        #expect(await eventually { rig.center.sessions.session(session)?.hasEnded == true })
        let uploaded = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/tmp/up.txt", "content": "x",
        ])
        let downloaded = try await rig.client.call("ssh_download", [
            "session_id": session.uuidString, "remote_path": "/tmp/down.txt",
        ])
        #expect(uploaded.isError && downloaded.isError)
        #expect(await logged(rig, .upload, "/tmp/up.txt", .unreachable))
        #expect(await logged(rig, .download, "/tmp/down.txt", .unreachable))
        #expect(rig.center.sessions.session(session)?.transcript.map(\.text) == ["/tmp/up.txt", "/tmp/down.txt"])
        await rig.stop()
    }

    @Test func transfersOnAStoppedSessionAreLoggedUnderItsHost() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web")
        let session = try await rig.connect(host)
        rig.center.sessions.stop(session)
        let uploaded = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/tmp/up.txt", "content": "x",
        ])
        #expect(uploaded.isError)
        #expect(await logged(rig, .upload, "/tmp/up.txt", .unavailable))
        await rig.stop()
    }

    @Test func transfersRefusedAfterATakeoverAreLogged() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web")
        let session = try await rig.connect(host)
        rig.center.sessions.takeOver(session)
        let downloaded = try await rig.client.call("ssh_download", [
            "session_id": session.uuidString, "remote_path": "/tmp/down.txt",
        ])
        #expect(downloaded.isError)
        #expect(await logged(rig, .download, "/tmp/down.txt", .unavailable))
        await rig.stop()
    }

    @Test func transfersWithAnUnusableLocalFileAreLogged() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web")
        let session = try await rig.connect(host)
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let uploaded = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/tmp/up.txt",
            "local_path": directory.appendingPathComponent("missing.txt").path,
        ])
        let downloaded = try await rig.client.call("ssh_download", [
            "session_id": session.uuidString, "remote_path": "/tmp/down.txt",
            "local_path": directory.appendingPathComponent("no-such-folder/down.txt").path,
        ])
        #expect(uploaded.isError && downloaded.isError)
        #expect(await logged(rig, .upload, "missing.txt", .localIO))
        #expect(await logged(rig, .download, "/tmp/down.txt", .localIO))
        await rig.stop()
    }
}
