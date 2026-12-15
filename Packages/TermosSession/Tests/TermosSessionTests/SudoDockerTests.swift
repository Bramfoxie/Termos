import Foundation
import TermosSSH
import Testing
@testable import TermosSession

/// Runs against the containers of Tests/Fixtures/sudo, started by Tests/run-docker-sudo.sh,
/// which also sets TERMOS_DOCKER_TESTS=1.
@MainActor
@Suite("Docker sudo servers", .serialized, .timeLimit(.minutes(5)), .enabled(if: DockerEnvironment.enabled, "run Tests/run-docker-sudo.sh"))
struct SudoDockerTests {
    let docker = DockerTests()

    /// A session logged in as `user` on `server`, with its output drained.
    struct Live {
        let rig: DockerTests.Rig
        let session: Session
        let reader: Task<Void, Never>
        let finished: FinishedTabs
    }

    @MainActor final class FinishedTabs {
        var ids: [UUID] = []
    }

    func open(_ server: String, user: String = "tester") async throws -> Live {
        let endpoint = try DockerEnvironment.endpoint(server, user: user)
        let rig = try docker.rig(
            routes: [.host(Fixture.hostID): DockerTests.route(endpoint)],
            credentials: [endpoint: [.password("fixture-pass")]])
        let finished = FinishedTabs()
        rig.engine.onSessionFinished = { finished.ids.append($0.id) }
        let session = rig.engine.open(.host(Fixture.hostID))
        #expect(await docker.connect(session, DockerTests.trustAll) == .connected)
        let reader = Task { while (try? await session.io.read()) != nil {} }
        return Live(rig: rig, session: session, reader: reader, finished: finished)
    }

    func close(_ live: Live) async {
        live.reader.cancel()
        await docker.finish(live.rig)
    }

    func type(_ text: String, into live: Live) async throws {
        try await live.session.io.write(Data(text.utf8))
    }

    @Test("Logout, exit and Ctrl+D close the tab whatever the last command returned", arguments: [
        ["false", "logout"], ["exit 3"], ["exit 255"], ["(exit 255)", "logout"], ["false", "\u{04}"],
    ], ["debian", "ubuntu"])
    func userEndedShellClosesTheTab(lines: [String], server: String) async throws {
        let live = try await open(server)
        try await Task.sleep(for: .milliseconds(800))
        for line in lines {
            try await type(line == "\u{04}" ? line : line + "\n", into: live)
            try await Task.sleep(for: .milliseconds(400))
        }
        #expect(await eventually(timeout: .seconds(15)) { live.finished.ids == [live.session.id] })
        await close(live)
    }

    @Test("A shell the server killed keeps its card")
    func killedShellKeepsTheCard() async throws {
        let live = try await open("debian")
        try await Task.sleep(for: .milliseconds(800))
        try await type("kill -9 $$\n", into: live)
        #expect(await eventually(timeout: .seconds(15)) { live.session.state == .disconnected(.exited(status: 255)) })
        #expect(live.finished.ids.isEmpty)
        await close(live)
    }

    @Test("An account without a shell keeps its card with the server's text")
    func missingShellKeepsTheCard() async throws {
        let live = try await open("debian", user: "nologin")
        #expect(await eventually(timeout: .seconds(15)) { if case .disconnected(.exited) = live.session.state { true } else { false } })
        #expect(live.finished.ids.isEmpty)
        await close(live)
    }

    @Test("A killed server reconnects instead of closing the tab")
    func killedServerIsALoss() async throws {
        let live = try await open("victim")
        try await Task.sleep(for: .milliseconds(800))
        try await type("false\n", into: live)
        try DockerEnvironment.fixture("kill", "victim")
        #expect(await eventually(timeout: .seconds(30)) {
            if case .reconnecting = live.session.state { true } else { false }
        })
        #expect(live.finished.ids.isEmpty)
        await close(live)
    }
}
