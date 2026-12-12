import Foundation
import Testing

@testable import TermosAI

private func run(_ harness: Harness, _ session: UUID, _ command: String = "env") async throws -> AIToolResult {
    try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": command])
}

@Test func secretsAreRedactedFromOutputOnTheDefaultPath() async throws {
    let harness = Harness.make()
    await harness.app.configure {
        $0.secrets = ["hunter2"]
        $0.runChunks = [Data("password: hun".utf8), Data("ter2 accepted".utf8)]
    }
    let (_, session) = await harness.session(policy: .autoRun)
    let output = try #require(try object(try await run(harness, session))["output"] as? String)
    #expect(output == "password: [redacted] accepted")
}

@Test func theCommandIsPassedUnchanged() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.secrets = ["hunter2"] }
    let (_, session) = await harness.session(policy: .autoRun)
    _ = try await run(harness, session, "sudo apt update")
    #expect(await harness.app.commands(for: session) == ["sudo apt update"])
}

@Test func outputIsLimitedWhileItIsCollected() async throws {
    let harness = Harness.make(configuration: AIToolExecutor.Configuration(maxOutputBytes: 100))
    await harness.app.configure {
        $0.runChunks = Array(repeating: Data(repeating: 0x79, count: 4096), count: 50)
    }
    let (_, session) = await harness.session(policy: .autoRun)
    let fields = try object(try await run(harness, session))
    let output = try #require(fields["output"] as? String)
    #expect(output.utf8.count == 100)
    #expect(output.hasSuffix("[output truncated]"))
    #expect(fields["truncated"] as? Bool == true)
    #expect(fields["omitted_bytes"] as? Int == 50 * 4096 - (100 - AIOutputCollector.marker.utf8.count))
}

@Test func aFailedRunReportsOnlyAFixedMessage() async throws {
    let harness = Harness.make()
    await harness.app.configure {
        $0.runFailure = .timedOut
        $0.secrets = ["hunter2"]
        $0.runChunks = [Data("hunter2".utf8)]
    }
    let (_, session) = await harness.session(policy: .autoRun)
    let result = try await run(harness, session)
    #expect(result.isError)
    #expect(result.text == AIServiceFailure.timedOut.message)
}

@Test func everyFailureCategoryHasFixedText() {
    let all: [AIServiceFailure] = [
        .unavailable, .authenticationFailed, .hostKeyRejected, .unreachable, .timedOut, .cancelled,
        .remoteRejected, .limitExceeded, .localIO,
    ]
    #expect(Set(all.map(\.message)).count == all.count)
    #expect(Set(all.map(\.wireName)).count == all.count)
}

@Test func theConfigurationClampsEveryNumber() {
    let negative = AIToolExecutor.Configuration(maxInlineBytes: -1, maxOutputBytes: -1, approvalTimeout: -5)
    #expect(negative.maxInlineBytes == 1)
    #expect(negative.maxOutputBytes == AIOutputCollector.minimumLimit)
    #expect(negative.approvalTimeout == 1)
    let extreme = AIToolExecutor.Configuration(
        maxInlineBytes: .max, maxOutputBytes: .max, approvalTimeout: .greatestFiniteMagnitude)
    #expect(extreme.maxInlineBytes == 8 * 1024 * 1024)
    #expect(extreme.maxOutputBytes == 16 * 1024 * 1024)
    #expect(extreme.approvalTimeout == 3600)
    for value in [Double.nan, .infinity, -.infinity] {
        #expect(AIToolExecutor.Configuration(approvalTimeout: value).approvalTimeout == 180)
    }
}

@Test func theModelsCarryNoCredentialFields() {
    func labels(_ value: Any) -> [String] {
        Mirror(reflecting: value).children.compactMap(\.label).map { $0.lowercased() }
    }
    let all = labels(AIHost()) + labels(AINewHost(hostname: "h")) + labels(AIHostEdit())
        + labels(AICreatedHost(host: AIHost(), exposedToAI: false)) + labels(AISessionInfo(hostID: UUID()))
        + labels(AISessionAuthority(session: AISessionInfo(hostID: UUID()), policy: .autoRun, revision: 1))
        + labels(AIRunRequest(sessionID: UUID(), command: "", revision: 1))
    for word in ["password", "passphrase", "secret", "credential", "key", "token"] {
        #expect(!all.contains { $0.contains(word) }, "\(word)")
    }
}

@Test func noToolDescriptorMentionsACredentialField() {
    for descriptor in AIToolCatalogue.descriptors() {
        let text = descriptor.encodedString.lowercased()
        for word in ["password", "private_key", "passphrase", "secret"] {
            #expect(!text.contains(word), "\(word)")
        }
    }
}
