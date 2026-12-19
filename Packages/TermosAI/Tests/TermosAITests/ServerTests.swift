import Darwin
import Foundation
import Testing

@testable import TermosAI

@Test func roundTripOverURLSession() async throws {
    try await withServer { running in
        let (status, data) = try await post(
            port: running.port,
            body: try rpcBody("initialize", params: [
                "protocolVersion": "2025-03-26", "capabilities": [:],
                "clientInfo": ["name": "t", "version": "1"],
            ]),
            headers: authHeaders(running.token.value))
        #expect(status == 200)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try #require(object["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-03-26")

        let (listStatus, listData) = try await post(
            port: running.port, body: try rpcBody("tools/list"), headers: authHeaders(running.token.value))
        #expect(listStatus == 200)
        let listObject = try #require(try JSONSerialization.jsonObject(with: listData) as? [String: Any])
        let listResult = try #require(listObject["result"] as? [String: Any])
        #expect((listResult["tools"] as? [[String: Any]])?.count == 21)

        await running.harness.app.addHost(label: "web", policy: .autoRun)
        let (callStatus, callData) = try await post(
            port: running.port,
            body: try rpcBody("tools/call", params: ["name": "list_hosts", "arguments": [:]]),
            headers: authHeaders(running.token.value))
        #expect(callStatus == 200)
        let callObject = try #require(try JSONSerialization.jsonObject(with: callData) as? [String: Any])
        let callResult = try #require(callObject["result"] as? [String: Any])
        #expect(callResult["isError"] as? Bool == false)

        let (noteStatus, noteData) = try await post(
            port: running.port, body: try rpcBody("ping", id: nil), headers: authHeaders(running.token.value))
        #expect(noteStatus == 202)
        #expect(noteData.isEmpty)
    }
}

@Test func configurationValuesAreClamped() {
    let wild = TermosAIServerConfiguration(
        maxConnections: 100, maxInFlight: 0, readTimeout: .nan, idleTimeout: -5, writeTimeout: .infinity,
        maxRequestDuration: 1e12, tokenProvider: { "" })
    #expect(wild.maxConnections == 8)
    #expect(wild.maxInFlight == 1)
    #expect(wild.readTimeout == 30)
    #expect(wild.idleTimeout == 120)
    #expect(wild.writeTimeout == 30)
    #expect(wild.maxRequestDuration == 3600)
    #expect(TermosAIServerConfiguration(maxConnections: -3, tokenProvider: { "" }).maxConnections == 1)
}

@Test func startIsIdempotentAndReportsTheBoundPort() async throws {
    let made = makeServer()
    let first = try await made.server.start()
    let second = try await made.server.start()
    #expect(first == second)
    #expect(first != 0)
    #expect(await made.server.isRunning)
    await made.server.stop()
    #expect(await !made.server.isRunning)
}

@Test func theListenerAcceptsIPv4LoopbackOnly() async throws {
    try await withServer { running in
        _ = try running.client()
        #expect(throws: (any Error).self) {
            _ = try RawClient(port: running.port, host: "::1", family: AF_INET6)
        }
        for address in nonLoopbackIPv4Addresses() {
            #expect(throws: (any Error).self, "\(address)") {
                _ = try RawClient(port: running.port, host: address)
            }
        }
    }
}

private func occupyPort() throws -> (fd: Int32, port: UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = 0x0100007F
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    #expect(bound == 0)
    listen(fd, 1)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
    }
    return (fd, UInt16(bigEndian: address.sin_port))
}

@Test func aFailedListenerLeavesTheServerStartable() async throws {
    let occupied = try occupyPort()
    let made = makeServer(ServerOptions(port: occupied.port))
    await #expect(throws: TermosAIServerError.self) { try await made.server.start() }
    #expect(await !made.server.isRunning)
    #expect(await made.server.currentExecutor == nil)
    close(occupied.fd)
    let port = try await made.server.start()
    #expect(port == occupied.port)
    let client = try RawClient(port: port)
    client.send(requestText(port: port))
    #expect(status(await client.readResponse()) == 200)
    await made.server.stop()
}

@Test func stopClosesTheListenerAndEveryConnection() async throws {
    let made = makeServer()
    let port = try await made.server.start()
    let client = try RawClient(port: port)
    await eventually("connection accepted") { await made.server.connectionCount == 1 }
    await made.server.stop()
    #expect(await client.readUntilClosed() == .eof)
    #expect(throws: (any Error).self) { _ = try RawClient(port: port) }
    #expect(await made.server.connectionCount == 0)
    #expect(await made.harness.app.disconnectAllCount == 1)
}

@Test func stopIsSafeToRepeatAndToRaceWithItself() async throws {
    let never = makeServer()
    await never.server.stop()
    let made = makeServer()
    try await made.server.start()
    async let first: Void = made.server.stop()
    async let second: Void = made.server.stop()
    async let third: Void = made.server.stop()
    _ = await (first, second, third)
    #expect(await !made.server.isRunning)
    #expect(await made.harness.app.disconnectAllCount == 1)
}

@Test func theSamePortCanBeBoundAgainAfterStop() async throws {
    let first = makeServer()
    let port = try await first.server.start()
    await first.server.stop()
    let second = makeServer(ServerOptions(port: port))
    for _ in 0..<5 {
        #expect(try await second.server.start() == port)
        let client = try RawClient(port: port)
        client.send(requestText(port: port))
        #expect(status(await client.readResponse()) == 200)
        await second.server.stop()
    }
}

@Test func stopSettlesPendingApprovalsClosesSessionsAndDropsTheReply() async throws {
    try await withServer { running in
        let (_, session) = await running.harness.session()
        let client = try running.client()
        client.send(requestText(port: running.port, body: runBody(session: session, command: "uptime")))
        guard case .response(let first) = await client.readResponse() else {
            Issue.record("no response")
            return
        }
        let card = try #require(UUID(uuidString: try toolPayload(first)["approval_id"] as? String ?? ""))
        await running.harness.gate.waitForRequests(1)
        client.send(requestText(
            port: running.port, body: runBody(session: session, command: "uptime", approval: card)))
        await eventually("follow-up in flight") { await running.server.inFlightCount == 1 }

        await running.server.stop()

        await running.harness.gate.waitForCancellations(1)
        #expect(await running.harness.app.disconnectAllCount == 1)
        #expect(await client.readUntilClosed() == .eof)
        #expect(await running.harness.app.log.contains("run") == false)
    }
}

@Test func aRestartStartsWithNoGrantsAndNoPendingCards() async throws {
    let made = makeServer()
    let port = try await made.server.start()
    let running = RunningServer(server: made.server, harness: made.harness, token: made.token, port: port)
    let (_, session) = await made.harness.session()
    let client = try running.client()
    client.send(requestText(port: port, body: runBody(session: session, command: "uptime")))
    guard case .response(let first) = await client.readResponse() else {
        Issue.record("no response")
        return
    }
    let card = try #require(UUID(uuidString: try toolPayload(first)["approval_id"] as? String ?? ""))
    await made.harness.gate.waitForRequests(1)
    await made.harness.gate.resolve(card, .allowSession)
    client.send(requestText(port: port, body: runBody(session: session, command: "uptime", approval: card)))
    guard case .response(let second) = await client.readResponse() else {
        Issue.record("no response")
        return
    }
    #expect(try toolPayload(second)["exit_code"] as? Int == 0)
    let old = try #require(await made.server.currentExecutor)
    #expect(await old.broker.grantCount == 1)

    await made.server.stop()
    #expect(await old.broker.grantCount == 0)
    #expect(await old.broker.pendingCount == 0)

    try await made.server.start()
    let fresh = try #require(await made.server.currentExecutor)
    #expect(fresh !== old)
    #expect(await fresh.broker.grantCount == 0)
    await made.server.stop()
}

@Test func revokingAHostThroughTheServerSettlesItsPendingCards() async throws {
    try await withServer { running in
        let (host, session) = await running.harness.session()
        let client = try running.client()
        client.send(requestText(port: running.port, body: runBody(session: session, command: "uptime")))
        #expect(status(await client.readResponse()) == 200)
        await running.harness.gate.waitForRequests(1)
        await running.server.revokeHost(host.id)
        await running.harness.gate.waitForCancellations(1)
    }
}

@Test func theConnectionCapIsEightAndRecovers() async throws {
    try await withServer(ServerOptions(maxConnections: 50)) { running in
        var held: [RawClient] = []
        for _ in 0..<8 { held.append(try running.client()) }
        await eventually("eight connections") { await running.server.connectionCount == 8 }
        let ninth = try running.client()
        #expect(await ninth.readUntilClosed() == .eof)
        #expect(await running.server.connectionCount == 8)
        held.removeFirst().close()
        await eventually("slot released") { await running.server.connectionCount == 7 }
        let again = try running.client()
        again.send(requestText(port: running.port))
        let read = await again.readResponse()
        #expect(status(read) == 200, "\(read)")
    }
}

@Test func requestsInFlightAreCappedSeparately() async throws {
    try await withServer(ServerOptions(maxInFlight: 2)) { running in
        let host = await running.harness.app.addHost(label: "auto", policy: .autoRun)
        let session = await running.harness.app.openSession(host: host.id)
        let latch = Latch()
        await running.harness.app.configure { $0.runLatch = latch }
        let slow = [try running.client(), try running.client()]
        for client in slow {
            client.send(requestText(port: running.port, body: runBody(session: session, command: "sleep")))
        }
        await latch.waitForArrival(2)
        let third = try running.client()
        third.send(requestText(port: running.port, body: runBody(session: session, command: "sleep")))
        guard case .response(let busy) = await third.readResponse() else {
            Issue.record("no response")
            await latch.release()
            return
        }
        #expect(busy.status == 503)
        #expect(busy.text == "Server busy")
        await latch.release()
        for client in slow { #expect(status(await client.readResponse()) == 200) }
    }
}

@Test func aResetConnectionCancelsItsWork() async throws {
    try await withServer { running in
        let (_, session) = await running.harness.session()
        let client = try running.client()
        client.send(requestText(port: running.port, body: runBody(session: session, command: "uptime")))
        guard case .response(let first) = await client.readResponse() else {
            Issue.record("no response")
            return
        }
        let card = try #require(UUID(uuidString: try toolPayload(first)["approval_id"] as? String ?? ""))
        client.send(requestText(
            port: running.port, body: runBody(session: session, command: "uptime", approval: card)))
        await eventually("follow-up in flight") { await running.server.inFlightCount == 1 }
        client.abort()
        await eventually("work cancelled") { await running.server.inFlightCount == 0 }
    }
}

@Test func aLongRequestIsAbandonedAtTheConfiguredDuration() async throws {
    try await withServer(ServerOptions(maxRequestDuration: 10)) { running in
        let host = await running.harness.app.addHost(label: "auto", policy: .autoRun)
        let session = await running.harness.app.openSession(host: host.id)
        let latch = Latch()
        await running.harness.app.configure { $0.runLatch = latch }
        let client = try running.client()
        client.send(requestText(port: running.port, body: runBody(session: session, command: "sleep")))
        await latch.waitForArrival()
        await eventually("request timer armed") { running.clock.remaining == [.seconds(10)] }
        #expect(await client.readResponse(timeoutMilliseconds: 100).isTimeout)
        running.clock.advance(by: .seconds(10))
        guard case .response(let abandoned) = await client.readResponse() else {
            Issue.record("no response")
            return
        }
        #expect(abandoned.status == 503)
        #expect(abandoned.text == "Request timed out")
        #expect(await client.readUntilClosed() == .eof)
        #expect(await running.server.inFlightCount == 1)
        await latch.release()
        await eventually("work finished") { await running.server.inFlightCount == 0 }
    }
}

@Test(arguments: [false, true])
func aBlockedWriteClosesOnPeerResetOrDeadline(resetPeer: Bool) async throws {
    try await withServer { running in
        let host = await running.harness.app.addHost(policy: .autoRun)
        let session = await running.harness.app.openSession(host: host.id)
        await running.harness.app.configure {
            $0.downloadContent = Data(repeating: 0, count: 8 * 1024 * 1024)
            $0.downloadChunkSize = 64 * 1024
        }
        let client = try RawClient(port: running.port, receiveBuffer: 4096)
        let body = try rpcBody("tools/call", params: [
            "name": "ssh_download", "arguments": ["session_id": session.uuidString, "remote_path": "/file"],
        ])
        client.send(requestText(port: running.port, body: String(decoding: body, as: UTF8.self)))
        await eventually("write timer armed") {
            await running.server.writingConnectionCount == 1 && running.clock.remaining == [.seconds(30)]
        }
        if resetPeer { client.abort() }
        else { running.clock.advance(by: .seconds(30)) }
        await eventually("blocked write released the connection") { await running.server.connectionCount == 0 }
        if !resetPeer {
            let ended = await client.readToEnd()
            #expect(ended == .eof || ended == .reset)
        }
    }
}

extension RawClient.Read {
    var isTimeout: Bool {
        if case .timeout = self { return true }
        return false
    }
}

@Test func droppingTheServerClosesItsListenerAndConnections() async throws {
    var server: TermosAIServer? = makeServer().server
    let port = try await #require(server).start()
    let client = try RawClient(port: port)
    await eventually("connection accepted") { await server?.connectionCount == 1 }
    weak let released = server
    server = nil
    #expect(await client.readUntilClosed() == .eof)
    await eventually("last callback released the server") { released == nil }
    await eventually("listener stopped accepting connections") {
        guard let probe = try? RawClient(port: port) else { return true }
        probe.close()
        return false
    }
}

@Test func restartWaitsForThePreviousGenerationAndKeepsOtherSessions() async throws {
    let made = makeServer()
    let port = try await made.server.start()
    let host = await made.harness.app.addHost(policy: .autoRun)
    let client = try RawClient(port: port)
    let body = try rpcBody("tools/call", params: [
        "name": "ssh_connect", "arguments": ["host_id": host.id.uuidString],
    ])
    client.send(requestText(port: port, body: String(decoding: body, as: UTF8.self)))
    guard case .response(let connected) = await client.readResponse() else {
        Issue.record("Expected the connect reply")
        await made.server.stop()
        return
    }
    let id = try #require(UUID(uuidString: try toolPayload(connected)["session_id"] as? String ?? ""))
    let unrelated = await made.harness.app.openSession(host: host.id)
    let latch = Latch()
    await made.harness.app.configure { $0.disconnectLatch = latch }
    let stopped = Task { await made.server.stop() }
    await latch.waitForArrival()
    let secondStop = Task { await made.server.stop() }
    let restarted = Task { try await made.server.start() }
    await eventually("start is waiting for retirement") { await made.server.waitingStartCount == 1 }
    #expect(await !made.server.isRunning)
    #expect(await made.harness.app.authority(for: id) != nil)
    await latch.release()
    await stopped.value
    await secondStop.value
    _ = try await restarted.value
    #expect(await made.harness.app.authority(for: id) == nil)
    #expect(await made.harness.app.authority(for: unrelated) != nil)
    await made.server.stop()
}
