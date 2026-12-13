import Foundation
import TermosAI
import TermosSession
import TermosSSH
import TermosStore
import Testing

@testable import TermosApp

/// Agent authority over routes: jump hosts, endpoint edits, forward starts and output redaction.
@MainActor
@Suite("AI routes", .removesDefaultsSuites, .serialized)
struct AIRouteTests {
    @Test func hiddenJumpHostBlocksAgentConnections() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1", password: "bastion-secret", visible: false)
        let target = try await rig.host("internal", hostname: "10.0.0.2")
        try await rig.edit(target) { $0.jumpHostID = bastion.id }

        let result = try await rig.client.call("ssh_connect", ["host_id": target.id.uuidString])

        #expect(result.isError)
        #expect(rig.transport.deliveries.get().isEmpty)
        #expect(rig.center.sessions.sessions.isEmpty)
        await rig.stop()
    }

    @Test func hidingAJumpHostEndsAgentSessionsThroughIt() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1")
        let target = try await rig.host("internal", hostname: "10.0.0.2")
        try await rig.edit(target) { $0.jumpHostID = bastion.id }
        let session = try await rig.connect(target)

        try await rig.edit(bastion) { $0.aiVisible = false }

        #expect(await eventually { rig.center.sessions.session(session) == nil })
        #expect(try await rig.run(session, "true").isError)
        await rig.stop()
    }

    @Test func endpointEditRevokesTheSessionAndItsApprovals() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", hostname: "10.0.0.5", confirmation: .alwaysConfirm)
        rig.transport.trust("10.0.0.9")
        let session = try await rig.connect(host)
        let first = try await rig.run(session, "rm -rf /srv/cache")
        let approval = try #require(first.string("approval_id"))
        let id = try #require(UUID(uuidString: approval))
        try #require(await eventually { rig.approvals.card(id) != nil })

        try await rig.edit(host) { $0.hostname = "10.0.0.9" }

        #expect(await eventually { rig.center.sessions.session(session) == nil })
        #expect(rig.approvals.card(id) == nil)
        #expect(try await rig.run(session, "rm -rf /srv/cache", approval: approval).isError)
        #expect(rig.transport.connections.get().allSatisfy { $0.streams.get().isEmpty })
        await rig.stop()
    }

    @Test func secretSplitAcrossStdoutWithStderrBetweenIsRedacted() async throws {
        let rig = try await AIRig.make()
        rig.transport.execHandler.set { _ in
            FakeExecStream(sequence: [(true, "pw=hun"), (false, "warning\n"), (true, "ter2\n")])
        }
        let host = try await rig.host("web")
        let session = try await rig.connect(host)

        let result = try await rig.run(session, "cat config")

        let output = result.string("output") ?? ""
        #expect(!output.contains("hun") || !output.contains("ter2"))
        #expect(output.contains("warning"))
        await rig.stop()
    }
}
