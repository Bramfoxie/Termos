import Foundation
import Testing

@testable import TermosAI

private func runArguments(_ session: UUID, _ command: String, approval: UUID? = nil) -> [String: Any] {
    var arguments: [String: Any] = ["session_id": session.uuidString, "command": command]
    if let approval { arguments["approval_id"] = approval.uuidString }
    return arguments
}

private func uploadArguments(
    _ session: UUID, path: String = "/tmp/x", content: String = "data", approval: UUID? = nil
) -> [String: Any] {
    var arguments: [String: Any] = [
        "session_id": session.uuidString, "remote_path": path, "content": content,
    ]
    if let approval { arguments["approval_id"] = approval.uuidString }
    return arguments
}

/// Asks to run `command`, waits until the card is shown and returns its approval id.
private func requestCard(_ harness: Harness, _ session: UUID, _ command: String = "uptime") async throws -> UUID {
    let before = await harness.gate.received.count
    let id = try approvalID(try await call(harness, "ssh_run", runArguments(session, command)))
    await harness.gate.waitForRequests(before + 1)
    return id
}

@Test func approvalIsBoundToTheExactCommand() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session, "uptime")
    await harness.gate.resolve(id, .allowOnce)
    let other = try await call(harness, "ssh_run", runArguments(session, "rm -rf /", approval: id))
    #expect(other.isError)
    #expect(other.text.contains("different request"))
    #expect(await harness.app.commands(for: session).isEmpty)
    let original = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(!original.isError)
    #expect(await harness.app.commands(for: session) == ["uptime"])
}

@Test func approvalIsBoundToTheSession() async throws {
    let harness = Harness.make()
    let (host, first) = await harness.session()
    let second = await harness.app.openSession(host: host.id)
    let id = try await requestCard(harness, first)
    await harness.gate.resolve(id, .allowOnce)
    let other = try await call(harness, "ssh_run", runArguments(second, "uptime", approval: id))
    #expect(other.text.contains("different request"))
    #expect(await harness.app.commands(for: second).isEmpty)
    #expect(await harness.app.commands(for: first).isEmpty)
}

@Test func approvalIsBoundToTheHost() async throws {
    let harness = Harness.make()
    let (_, first) = await harness.session(label: "one")
    let (_, second) = await harness.session(label: "two")
    let id = try await requestCard(harness, first)
    let card = try #require(await harness.gate.received.first)
    #expect(card.operation.hostID != card.operation.sessionID)
    await harness.gate.resolve(id, .allowOnce)
    #expect(try await call(harness, "ssh_run", runArguments(second, "uptime", approval: id)).isError)
    #expect(await harness.app.commands(for: second).isEmpty)
}

@Test func inlineUploadApprovalIsBoundToThePayloadAndPath() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let first = try await call(harness, "ssh_upload", uploadArguments(session, content: "aaaa"))
    let id = try approvalID(first)
    await harness.gate.waitForRequests(1)
    await harness.gate.resolve(id, .allowOnce)
    let otherContent = try await call(harness, "ssh_upload", uploadArguments(session, content: "bbbb", approval: id))
    #expect(otherContent.text.contains("different request"))
    let otherPath = try await call(harness, "ssh_upload", uploadArguments(session, path: "/etc/passwd", content: "aaaa", approval: id))
    #expect(otherPath.text.contains("different request"))
    #expect(await harness.app.uploads.isEmpty)
    let same = try await call(harness, "ssh_upload", uploadArguments(session, content: "aaaa", approval: id))
    #expect(!same.isError)
    let uploads = await harness.app.uploads
    #expect(uploads.count == 1)
    #expect(uploads.first?.data == Data("aaaa".utf8))
}

@Test func anApprovalIsConsumedByOneCall() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowOnce)
    #expect(!(try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))).isError)
    let replay = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(replay.isError)
    #expect(await harness.app.commands(for: session) == ["uptime"])
}

@Test func anUnknownApprovalIDCannotUseAnExistingCard() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowOnce)
    let result = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: UUID()))
    #expect(result.isError)
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func twoFollowUpsCannotShareOneApproval() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    let waiting = Task { try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    let second = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(second.isError)
    #expect(second.text.contains("already in use"))
    await harness.gate.resolve(id, .allowOnce)
    #expect(!(try await waiting.value).isError)
    #expect(await harness.app.commands(for: session) == ["uptime"])
}

@Test func aDecisionTakenBeforeTheFollowUpIsNotLost() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowOnce)
    await eventually { await harness.executor.broker.recordedDecision(for: id) == .allowOnce }
    let result = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(!result.isError)
    #expect(await harness.app.commands(for: session) == ["uptime"])
    #expect(await harness.executor.broker.pendingCount == 0)
}

@Test func anEarlyRejectionStopsTheCommand() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .reject)
    await eventually { await harness.executor.broker.recordedDecision(for: id) == .reject }
    let result = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(result.isError)
    #expect(result.text.contains("rejected"))
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func theDeadlineStartsWhenTheCardIsCreated() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(181))
    await harness.gate.waitForCancellations(1)
    await eventually { await harness.executor.broker.pendingCount == 0 }
    #expect(await harness.gate.cancelled == [id])
    let late = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(late.isError)
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func anApprovalGivenInTimeStillExpiresAtTheDeadline() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(100))
    await harness.gate.resolve(id, .allowOnce)
    await eventually { await harness.executor.broker.recordedDecision(for: id) == .allowOnce }
    harness.clock.advance(by: .seconds(81))
    await eventually { await harness.executor.broker.pendingCount == 0 }
    let late = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(late.isError)
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func theCardCarriesItsPresentationAndExpiryTimes() async throws {
    let harness = Harness.make(configuration: AIToolExecutor.Configuration(approvalTimeout: 90))
    let (_, session) = await harness.session()
    _ = try await requestCard(harness, session)
    let card = try #require(await harness.gate.received.first)
    #expect(card.presentedAt == harness.clock.start)
    #expect(card.expiresAt == harness.clock.start.addingTimeInterval(90))
    #expect(card.operation.kind == .command("uptime"))
}

@Test func aWaitingFollowUpEndsWhenTheDeadlinePasses() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.clock.waitForSleepers(1)
    let waiting = Task { try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    harness.clock.advance(by: .seconds(180))
    let result = try await waiting.value
    #expect(result.isError)
    #expect(result.text.contains("expired"))
    await harness.gate.waitForCancellations(1)
    #expect(await harness.app.commands(for: session).isEmpty)
    #expect(await harness.executor.broker.pendingCount == 0)
}

@Test func aWaitingFollowUpEndsWhenTheHostIsRevoked() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let id = try await requestCard(harness, session)
    let waiting = Task { try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    await harness.executor.revoke(hostID: host.id)
    let result = try await waiting.value
    #expect(result.isError)
    #expect(result.text.contains("no longer valid"))
    await harness.gate.waitForCancellations(1)
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func aWaitingFollowUpEndsWhenTheSessionIsRevoked() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    let waiting = Task { try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    await harness.executor.revoke(sessionID: session)
    #expect(try await waiting.value.text.contains("no longer valid"))
    await harness.gate.waitForCancellations(1)
}

@Test func aWaitingFollowUpEndsWhenTheServerStops() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    let waiting = Task { try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    await harness.executor.shutdown()
    #expect(try await waiting.value.isError)
    await harness.gate.waitForCancellations(1)
    let after = try await call(harness, "ssh_run", runArguments(session, "uptime"))
    #expect(after.isError)
    #expect(await harness.gate.received.count == 1)
    #expect(await harness.executor.broker.pendingCount == 0)
}

@Test func aCancelledFollowUpReleasesItsClaim() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    let waiting = Task { try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    waiting.cancel()
    #expect(try await waiting.value.isError)
    await eventually { await harness.executor.broker.claimedCount == 0 }
    #expect(await harness.executor.broker.pendingCount == 1)
    await harness.gate.resolve(id, .allowOnce)
    await eventually { await harness.executor.broker.recordedDecision(for: id) == .allowOnce }
    #expect(!(try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))).isError)
}

@Test func aRetryWithoutAnIdFollowsTheOnePendingCard() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    let retry = Task { try await call(harness, "ssh_run", runArguments(session, "uptime")) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    await harness.gate.resolve(id, .allowOnce)
    #expect(!(try await retry.value).isError)
    #expect(await harness.gate.received.count == 1)
    #expect(await harness.app.commands(for: session) == ["uptime"])
}

@Test func pendingApprovalsAreBounded() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    for index in 0..<AIApprovalBroker.maxPendingPerSession {
        _ = try approvalID(try await call(harness, "ssh_run", runArguments(session, "c\(index)")))
    }
    let extra = try await call(harness, "ssh_run", runArguments(session, "one more"))
    #expect(extra.isError)
    #expect(extra.text.contains("Too many"))
    var sessions = [session]
    for _ in 0..<(AIApprovalBroker.maxPending / AIApprovalBroker.maxPendingPerSession) {
        let (_, other) = await harness.session()
        sessions.append(other)
    }
    var presented = AIApprovalBroker.maxPendingPerSession
    for other in sessions.dropFirst() {
        for index in 0..<AIApprovalBroker.maxPendingPerSession where presented < AIApprovalBroker.maxPending {
            _ = try approvalID(try await call(harness, "ssh_run", runArguments(other, "c\(index)")))
            presented += 1
        }
    }
    #expect(await harness.executor.broker.pendingCount == AIApprovalBroker.maxPending)
    let overflow = try await call(harness, "ssh_run", runArguments(sessions.last!, "overflow"))
    #expect(overflow.text.contains("Too many"))
}

@Test func allowForSessionCoversThatSessionOnly() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let other = await harness.app.openSession(host: host.id)
    let id = try await requestCard(harness, session, "one")
    await harness.gate.resolve(id, .allowSession)
    #expect(!(try await call(harness, "ssh_run", runArguments(session, "one", approval: id))).isError)
    #expect(!(try await call(harness, "ssh_run", runArguments(session, "two"))).isError)
    #expect(try await call(harness, "ssh_upload", uploadArguments(session)).isError == false)
    #expect(await harness.gate.received.count == 1)
    _ = try approvalID(try await call(harness, "ssh_run", runArguments(other, "two")))
    await harness.gate.waitForRequests(2)
    #expect(await harness.app.commands(for: other).isEmpty)
}

@Test func allowForSessionEndsWhenThePolicyChanges() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowSession)
    _ = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    await harness.app.setPolicy(host.id, .confirmEach)
    _ = try approvalID(try await call(harness, "ssh_run", runArguments(session, "two")))
    #expect(await harness.app.commands(for: session) == ["uptime"])
}

@Test func allowForSessionEndsWhenTheHostIsRevoked() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowSession)
    _ = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(await harness.executor.broker.grantCount == 1)
    await harness.executor.revoke(hostID: host.id)
    #expect(await harness.executor.broker.grantCount == 0)
    _ = try approvalID(try await call(harness, "ssh_run", runArguments(session, "two")))
}

@Test func allowForSessionEndsWithTheSession() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowSession)
    _ = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(await harness.executor.broker.grantCount == 1)
    #expect(!(try await call(harness, "ssh_disconnect", ["session_id": session.uuidString])).isError)
    #expect(await harness.executor.broker.grantCount == 0)
}

@Test func allowForSessionEndsWhenTheServerStops() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowSession)
    _ = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    await harness.executor.shutdown()
    #expect(await harness.executor.broker.grantCount == 0)
    #expect(try await call(harness, "ssh_run", runArguments(session, "two")).isError)
    #expect(await harness.app.commands(for: session) == ["uptime"])
}

@Test func theCommandPolicyIsReadWhenTheCommandRuns() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session(policy: .autoRun)
    #expect(!(try await call(harness, "ssh_run", runArguments(session, "one"))).isError)
    await harness.app.setPolicy(host.id, .confirmEach)
    _ = try approvalID(try await call(harness, "ssh_run", runArguments(session, "two")))
    #expect(await harness.app.commands(for: session) == ["one"])
}

@Test func anApprovalDoesNotSurviveAPolicyChange() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowOnce)
    await eventually { await harness.executor.broker.recordedDecision(for: id) == .allowOnce }
    await harness.app.setPolicy(host.id, .confirmEach)
    let result = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(result.isError)
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func aCommandWaitingForApprovalNeverRunsOnAHiddenHost() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.gate.resolve(id, .allowOnce)
    await harness.app.setExposed(host.id, false)
    let result = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(result.text == "session not found")
    await harness.gate.waitForCancellations(1)
    #expect(await harness.gate.cancelled == [id])
    #expect(await harness.app.commands(for: session).isEmpty)
    #expect(await harness.executor.broker.pendingCount == 0)
}

@Test func aHostThatChangesWhileTheCommandStartsIsNotRunOn() async throws {
    let harness = Harness.make()
    let latch = Latch()
    await harness.app.configure { $0.runLatch = latch }
    let (host, session) = await harness.session(policy: .autoRun)
    let running = Task { try await call(harness, "ssh_run", runArguments(session, "uptime")) }
    await latch.waitForArrival()
    await harness.app.setPolicy(host.id, .confirmEach)
    await latch.release()
    let result = try await running.value
    #expect(result.isError)
    #expect(result.text.contains("settings changed"))
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func aHostHiddenWhileTheCommandStartsIsNotRunOn() async throws {
    let harness = Harness.make()
    let latch = Latch()
    await harness.app.configure { $0.runLatch = latch }
    let (host, session) = await harness.session(policy: .autoRun)
    let running = Task { try await call(harness, "ssh_run", runArguments(session, "uptime")) }
    await latch.waitForArrival()
    await harness.app.setExposed(host.id, false)
    await latch.release()
    #expect(try await running.value.text == "session not found")
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func rejectedApprovalsStopTheOperation() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    let waiting = Task { try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id)) }
    await eventually { await harness.executor.broker.claimedCount == 1 }
    await harness.gate.resolve(id, .reject)
    let result = try await waiting.value
    #expect(result.isError)
    #expect(result.text.contains("rejected"))
    #expect(await harness.executor.broker.pendingCount == 0)
}

@Test func theSessionDecisionIsOfferedOnlyForRemoteOperations() {
    let host = UUID()
    let session = UUID()
    let command = AIOperation(hostID: host, sessionID: session, kind: .command("ls"))
    let inline = AIOperation(hostID: host, sessionID: session, kind: .upload(
        remotePath: "/x", source: .inline(byteCount: 1, sha256: "00")))
    let local = AIOperation(hostID: host, sessionID: session, kind: .download(
        remotePath: "/x", destination: .localFile(AILocalFile(path: "/tmp/x"))))
    func request(_ operation: AIOperation) -> AIApprovalRequest {
        AIApprovalRequest(hostLabel: "h", operation: operation, presentedAt: Date(), expiresAt: Date())
    }
    #expect(request(command).offersSessionDecision)
    #expect(request(inline).offersSessionDecision)
    #expect(!request(local).offersSessionDecision)
}

@Test func approvalDistinguishesCanonicallyEquivalentCommandBytes() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let original = "cat /tmp/\u{00E9}"
    let distinct = "cat /tmp/e\u{0301}"
    let id = try await requestCard(harness, session, original)
    await harness.gate.resolve(id, .allowOnce)
    #expect(try await call(harness, "ssh_run", runArguments(session, distinct, approval: id)).isError)
    #expect(await harness.app.commands(for: session).isEmpty)
    #expect(!(try await call(harness, "ssh_run", runArguments(session, original, approval: id))).isError)
}

@Test func revocationRejectsCardAdmissionUsingAnEarlierGeneration() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let generation = await harness.executor.broker.generation
    await harness.executor.revoke(hostID: host.id)
    let operation = AIOperation(hostID: host.id, sessionID: session, kind: .command("uptime"))
    let result = await harness.executor.broker.authorize(
        operation, policy: .confirmEach, revision: 1, hostLabel: host.label,
        approvalID: nil, generation: generation)
    #expect(result == .revoked)
    #expect(await harness.gate.received.isEmpty)
}

@Test func recordedApprovalExpiresEvenBeforeItsTimerCallback() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session()
    let id = try await requestCard(harness, session)
    await harness.clock.waitForSleepers()
    await harness.gate.resolve(id, .allowOnce)
    await eventually { await harness.executor.broker.recordedDecision(for: id) == .allowOnce }
    harness.clock.advance(by: .seconds(180), wakeSleepers: false)
    let expired = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: id))
    #expect(expired.text.contains("expired"))
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func approvalRejectsAnUnknownIDOnAnAutoRunHost() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session(policy: .autoRun)
    let result = try await call(harness, "ssh_run", runArguments(session, "uptime", approval: UUID()))
    #expect(result.isError)
    #expect(await harness.app.commands(for: session).isEmpty)
}

@Test func unrelatedRevocationDoesNotInvalidateCardAuthority() async {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let generation = await harness.executor.broker.generation
    await harness.executor.revoke(sessionID: UUID())
    let result = await harness.executor.broker.authorize(
        AIOperation(hostID: host.id, sessionID: session, kind: .command("uptime")),
        policy: .confirmEach, revision: 1, hostLabel: host.label, approvalID: nil, generation: generation)
    guard case .awaiting = result else {
        Issue.record("Expected a card for the unaffected session")
        return
    }
    await harness.executor.shutdown()
}

@Test func autoRunCoversSudoPrimingOnlyWhenTheAuthorityAllowsIt() async {
    let harness = Harness.make()
    let (host, session) = await harness.session(policy: .autoRun)
    let generation = await harness.executor.broker.generation
    let sudo = AIOperation(hostID: host.id, sessionID: session, kind: .command("sudo true"), primesSudo: true)
    let covered = await harness.executor.broker.authorize(
        sudo, policy: .autoRun, revision: 1, hostLabel: host.label, approvalID: nil, generation: generation,
        autoRunPrimesSudo: true)
    #expect(covered == .approved)
    let uncovered = await harness.executor.broker.authorize(
        sudo, policy: .autoRun, revision: 1, hostLabel: host.label, approvalID: nil, generation: generation)
    guard case .awaiting = uncovered else {
        Issue.record("Expected a card when the authority does not let auto run cover sudo")
        return
    }
    let asking = await harness.executor.broker.authorize(
        AIOperation(hostID: host.id, sessionID: UUID(), kind: .command("sudo id"), primesSudo: true),
        policy: .confirmEach, revision: 1, hostLabel: host.label, approvalID: nil, generation: generation,
        autoRunPrimesSudo: true)
    guard case .awaiting = asking else {
        Issue.record("Expected a card for sudo on a host that asks")
        return
    }
    await harness.executor.shutdown()
}

@Test func autoRunCoversLocalFileTransfersOnlyWhenTheAuthorityAllowsIt() async {
    let harness = Harness.make()
    let (host, session) = await harness.session(policy: .autoRun)
    let generation = await harness.executor.broker.generation
    let upload = AIOperation(hostID: host.id, sessionID: session, kind: .upload(
        remotePath: "/x", source: .localFile(AILocalFile(path: "/tmp/x"))))
    let download = AIOperation(hostID: host.id, sessionID: session, kind: .download(
        remotePath: "/x", destination: .localFile(AILocalFile(path: "/tmp/y"))))
    for operation in [upload, download] {
        let covered = await harness.executor.broker.authorize(
            operation, policy: .autoRun, revision: 1, hostLabel: host.label, approvalID: nil, generation: generation,
            autoRunPrimesSudo: true, autoRunTransfersLocalFiles: true)
        #expect(covered == .approved)
        let uncovered = await harness.executor.broker.authorize(
            operation, policy: .autoRun, revision: 1, hostLabel: host.label, approvalID: nil, generation: generation,
            autoRunPrimesSudo: true)
        guard case .awaiting = uncovered else {
            Issue.record("Expected a card when the authority does not let auto run cover local files")
            return
        }
    }
    await harness.executor.shutdown()
}

@Test func hostsThatAskStillAskForLocalFileTransfersEvenWhenTheAuthorityCoversAutoRun() async {
    let harness = Harness.make()
    let (host, session) = await harness.session(policy: .confirmEach)
    let generation = await harness.executor.broker.generation
    let local = AIOperation(hostID: host.id, sessionID: session, kind: .upload(
        remotePath: "/x", source: .localFile(AILocalFile(path: "/tmp/x"))))
    let result = await harness.executor.broker.authorize(
        local, policy: .confirmEach, revision: 1, hostLabel: host.label, approvalID: nil, generation: generation,
        autoRunPrimesSudo: true, autoRunTransfersLocalFiles: true)
    guard case .awaiting(let request) = result else {
        Issue.record("Expected a card for a local file transfer on a host that asks")
        return
    }
    #expect(!request.offersSessionDecision)
    await harness.executor.shutdown()
}
