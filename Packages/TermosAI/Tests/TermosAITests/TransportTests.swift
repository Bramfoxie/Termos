import Foundation
import Testing

@testable import TermosAI

private func expectStatus(
    _ running: RunningServer, _ text: String, _ expected: Int, closes: Bool = true,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let socket = try running.client()
    socket.send(text)
    if expected == 401 {
        await eventually("authentication delay pending", sourceLocation: sourceLocation) {
            running.clock.remaining.contains { $0 < .seconds(1) }
        }
        running.clock.advance(by: .milliseconds(200))
    }
    let read = await socket.readResponse()
    #expect(status(read) == expected, "\(text.prefix(200))", sourceLocation: sourceLocation)
    if closes { #expect(await socket.readUntilClosed() == .eof, sourceLocation: sourceLocation) }
    socket.close()
}

// MARK: Framing

@Test func ambiguousFramingIsRejectedBeforeAnyBodyIsRead() async throws {
    try await withServer { running in
        let port = running.port
        func head(_ extra: [String], omit: Set<String> = ["content-length"]) -> String {
            requestText(port: port, body: "", extra: extra, omit: omit)
        }
        let cases: [(String, Int)] = [
            (requestText(port: port, extra: ["Content-Length: 4"]), 400),
            (head(["Content-Length: +5"]), 400),
            (head(["Content-Length: -1"]), 400),
            (head(["Content-Length: 5,5"]), 400),
            (head(["Content-Length: 5, 5"]), 400),
            (head(["Content-Length: "]), 400),
            (head(["Content-Length: 0x10"]), 400),
            (head(["Content-Length: 1e2"]), 400),
            (head(["Content-Length: 99999999999999999999"]), 413),
            (head(["Content-Length: 2097152"]), 413),
            (head(["Transfer-Encoding: chunked"]), 400),
            (head(["Transfer-Encoding: gzip", "Content-Length: 5"]), 400),
            (head(["Transfer-Encoding: identity", "Content-Length: 5"]), 400),
            (head(["Content-Length : 5"]), 400),
            (head(["Content-Length:\t5\u{0B}"]), 400),
            (head([], omit: ["content-length"]), 411),
            (head(["X-A: b", " folded: c", "Content-Length: 5"]), 400),
            (head(["X-A: a\u{01}b", "Content-Length: 5"]), 400),
            (head(["X-A: a\nb", "Content-Length: 5"]), 400),
            (head(["X Y: z", "Content-Length: 5"]), 400),
            (head(["X-A", "Content-Length: 5"]), 400),
            (head(["Host: 127.0.0.1:\(port)", "Content-Length: 5"]), 400),
            (head(["Authorization: Bearer test-token", "Content-Length: 5"]), 400),
        ]
        for (text, expected) in cases { try await expectStatus(running, text, expected) }
    }
}

@Test func theRequestLineMustBeOriginFormHTTP11() async throws {
    try await withServer { running in
        let port = running.port
        for target in ["//evil/mcp", "http://127.0.0.1/mcp", "*", "mcp", "/mcp#frag", "/mc p"] {
            try await expectStatus(running, requestText(port: port, target: target), 400)
        }
        for version in ["HTTP/1.0", "HTTP/2.0", "http/1.1", "HTTP/1.1 "] {
            let text = requestText(port: port).replacingOccurrences(of: "HTTP/1.1", with: version)
            try await expectStatus(running, text, 400)
        }
        try await expectStatus(running, requestText(port: port, target: "/mcp?x=1"), 200, closes: false)
        try await expectStatus(running, requestText(port: port, target: "/other"), 404)
        try await expectStatus(running, requestText(port: port, method: "GET", target: "/mcp"), 405)
        try await expectStatus(running, requestText(port: port, method: "DELETE", target: "/mcp"), 405)
        try await expectStatus(running, requestText(port: port, method: "post"), 405)
    }
}

@Test func aHeadEndingInBareLineFeedsIsNeverParsed() async throws {
    try await withServer { running in
        let client = try running.client()
        let text = "POST /mcp HTTP/1.1\nHost: 127.0.0.1:\(running.port)\nContent-Length: 0\n\n"
        client.send(text)
        await eventually("bytes buffered") { await running.server.bufferedByteCounts == [text.utf8.count] }
        #expect(await client.readResponse(timeoutMilliseconds: 100).isTimeout)
        running.clock.advance(by: .seconds(30))
        #expect(status(await client.readResponse()) == 408)
    }
}

@Test func oversizedHeadsAndBodiesAreRefusedWithoutBuffering() async throws {
    try await withServer { running in
        var big = "POST /mcp HTTP/1.1\r\n"
        for index in 0..<900 { big += "X-Pad-\(index): abcdefghijklmnopqrstuvwxyz0123456789\r\n" }
        big += "\r\n"
        let heads = try running.client()
        heads.send(big)
        #expect(status(await heads.readResponse()) == 431)
        #expect(await heads.readUntilClosed() == .eof)

        let noTerminator = try running.client()
        noTerminator.send("POST /mcp HTTP/1.1\r\n" + String(repeating: "A", count: 40_000))
        #expect(status(await noTerminator.readResponse()) == 431)
    }
}

// MARK: Authority, origin and ordering

@Test func hostAndOriginAreCheckedBeforeTheBodyIsRead() async throws {
    try await withServer { running in
        let port = running.port
        func head(_ extra: [String] = [], omit: Set<String> = []) -> String {
            requestText(port: port, body: "", extra: extra, omit: omit, contentLength: 1000)
        }
        try await expectStatus(running, head(omit: ["host"]), 400)
        try await expectStatus(running, head(["Host: 127.0.0.1:\(port)"]), 400)
        for host in ["evil.com", "127.0.0.1", "127.0.0.1:1", "[::1]:\(port)", "127.0.0.1:\(port), evil.com",
                     "evil.com:\(port)", "127.0.0.1:\(port)x", "0.0.0.0:\(port)"] {
            try await expectStatus(
                running, requestText(port: port, body: "", omit: ["host"], contentLength: 1000)
                    .replacingOccurrences(of: "\r\n\r\n", with: "\r\nHost: \(host)\r\n\r\n"), 400)
        }
        for origin in [
            "http://evil.com", "http://localhost.evil.com", "http://localhost:3000/path",
            "http://user@localhost", "http://localhost, http://evil.com", "null", "file://",
            "http://127.0.0.1:99999", "ftp://localhost", "http://localhost:", "http://LOCALHOST@evil.com",
        ] {
            try await expectStatus(running, head(["Origin: \(origin)"]), 403)
        }
        try await expectStatus(running, head(omit: ["authorization"]), 401)
        try await expectStatus(running, head(omit: ["accept"]), 406)
    }
}

@Test func loopbackHostsAndOriginsAreAccepted() async throws {
    try await withServer { running in
        let port = running.port
        for host in ["127.0.0.1:\(port)", "localhost:\(port)", "LOCALHOST:\(port)"] {
            let text = requestText(port: port, omit: ["host"])
                .replacingOccurrences(of: "\r\n\r\n", with: "\r\nHost: \(host)\r\n\r\n")
            try await expectStatus(running, text, 200, closes: false)
        }
        for origin in ["http://localhost:3000", "https://127.0.0.1", "http://[::1]:8080", "http://LOCALHOST"] {
            try await expectStatus(running, requestText(port: port, extra: ["Origin: \(origin)"]), 200, closes: false)
        }
    }
}

@Test func theProtocolVersionHeaderIsValidatedWhenPresent() async throws {
    try await withServer { running in
        let port = running.port
        for version in AIRPCDispatcher.supportedVersions {
            try await expectStatus(
                running, requestText(port: port, extra: ["MCP-Protocol-Version: \(version)"]), 200, closes: false)
        }
        try await expectStatus(running, requestText(port: port), 200, closes: false)
        try await expectStatus(
            running, requestText(port: port, extra: ["MCP-Protocol-Version: 2000-01-01"]), 400)
    }
}

// MARK: Accept and authentication

@Test func acceptHonoursQualityAndSpecificity() async throws {
    try await withServer { running in
        let port = running.port
        func request(_ accept: String?) -> String {
            requestText(port: port, extra: accept.map { ["Accept: \($0)"] } ?? [], omit: ["accept"])
        }
        for accept in [
            "application/json", "application/json, text/event-stream", "application/*", "*/*",
            "Application/JSON", "application/json;q=0.5", "text/html, */*;q=0.1",
        ] {
            try await expectStatus(running, request(accept), 200, closes: false)
        }
        for accept in [
            "text/html", "application/json;q=0", "*/json", "*/*;q=0", "application/json;q=0, */*",
            "application/json;q=2", "application/json;q=abc", "application/json;level=1;q=1", "text/*",
            "application/jsonx",
        ] {
            try await expectStatus(running, request(accept), 406)
        }
        try await expectStatus(running, request(nil), 406)
    }
}

@Test func theBearerSchemeIsCaseInsensitiveAndTheChallengeIsSent() async throws {
    try await withServer { running in
        let port = running.port
        for scheme in ["Bearer", "bearer", "BEARER", "bEaReR"] {
            let text = requestText(port: port, extra: ["Authorization: \(scheme) test-token"], omit: ["authorization"])
            try await expectStatus(running, text, 200, closes: false)
        }
        for value in ["Basic dGVzdC10b2tlbg==", "Bearertest-token", "Bearer", "test-token", "Bearer wrong"] {
            let text = requestText(port: port, extra: ["Authorization: \(value)"], omit: ["authorization"])
            let client = try running.client()
            client.send(text)
            await eventually("delay pending") { running.clock.remaining.contains { $0 < .seconds(1) } }
            running.clock.advance(by: .milliseconds(200))
            guard case .response(let response) = await client.readResponse() else {
                Issue.record("no response for \(value)")
                continue
            }
            #expect(response.status == 401)
            #expect(response.headers["www-authenticate"] == "Bearer")
            #expect(response.headers["connection"] == "close")
            #expect(await client.readUntilClosed() == .eof)
            client.close()
        }
        try await expectStatus(running, requestText(port: port, omit: ["authorization"]), 401)
    }
}

@Test func theTokenIsReadForEveryRequest() async throws {
    try await withServer { running in
        let client = try running.client()
        client.send(requestText(port: running.port))
        #expect(status(await client.readResponse()) == 200)
        running.token.value = "rotated"
        client.send(requestText(port: running.port, token: "test-token"))
        await eventually("delay pending") { running.clock.remaining.contains { $0 < .seconds(1) } }
        running.clock.advance(by: .milliseconds(200))
        #expect(status(await client.readResponse()) == 401)
        let fresh = try running.client()
        fresh.send(requestText(port: running.port, token: "rotated"))
        #expect(status(await fresh.readResponse()) == 200)
        running.token.value = ""
        try await expectStatus(running, requestText(port: running.port, token: ""), 401)
    }
}

@Test func theAuthenticationDelayGrowsAcrossReconnects() async throws {
    try await withServer { running in
        for (attempt, delay) in [5, 10, 20, 40].enumerated() {
            let client = try running.client()
            client.send(requestText(port: running.port, token: "wrong-\(attempt)"))
            await eventually("delay of \(delay) ms pending") { running.clock.remaining == [.milliseconds(delay)] }
            if delay > 5 {
                running.clock.advance(by: .milliseconds(delay - 1))
                #expect(await client.readResponse(timeoutMilliseconds: 100).isTimeout)
                running.clock.advance(by: .milliseconds(1))
            } else {
                running.clock.advance(by: .milliseconds(delay))
            }
            #expect(status(await client.readResponse()) == 401)
            #expect(await client.readUntilClosed() == .eof)
            client.close()
            await eventually("socket released") { await running.server.connectionCount == 0 }
        }
    }
}

@Test func theAuthenticationDelayEndsWhenAnOldFailureAgesOut() async throws {
    try await withServer { running in
        for attempt in 0..<3 {
            let client = try running.client()
            client.send(requestText(port: running.port, token: "wrong-\(attempt)"))
            await eventually("delay pending") { running.clock.remaining.contains { $0 < .seconds(1) } }
            running.clock.advance(by: .milliseconds(200))
            #expect(status(await client.readResponse()) == 401)
            client.close()
            await eventually("socket released") { await running.server.connectionCount == 0 }
        }
        running.clock.advance(by: .seconds(11))
        let client = try running.client()
        client.send(requestText(port: running.port, token: "wrong-again"))
        await eventually("first-failure delay") { running.clock.remaining == [.milliseconds(5)] }
        running.clock.advance(by: .milliseconds(5))
        #expect(status(await client.readResponse()) == 401)
    }
}

@Test func bytesSentDuringTheAuthenticationDelayDoNotSuppressTheReply() async throws {
    try await withServer { running in
        let client = try running.client()
        client.send(requestText(port: running.port, token: "wrong"))
        await eventually("delay pending") { running.clock.remaining.contains { $0 < .seconds(1) } }
        client.send("GET / HTTP/1.1\r\n\r\n")
        running.clock.advance(by: .milliseconds(200))
        #expect(status(await client.readResponse()) == 401)
        #expect(await client.readUntilClosed() == .eof)
    }
}

// MARK: Deadlines, keep-alive and EOF

@Test func theRequestDeadlineCoversTheWholeHeadNotEachFragment() async throws {
    try await withServer { running in
        let client = try running.client()
        let first = "POST /mcp HTTP/1.1\r\nHo"
        client.send(first)
        await eventually("first fragment") { await running.server.bufferedByteCounts == [first.utf8.count] }
        running.clock.advance(by: .seconds(20))
        let second = "st: 127.0.0.1"
        client.send(second)
        await eventually("second fragment") {
            await running.server.bufferedByteCounts == [first.utf8.count + second.utf8.count]
        }
        #expect(running.clock.sleeperCount == 1)
        #expect(await client.readResponse(timeoutMilliseconds: 100).isTimeout)
        running.clock.advance(by: .seconds(10))
        guard case .response(let response) = await client.readResponse() else {
            Issue.record("no 408")
            return
        }
        #expect(response.status == 408)
        #expect(await client.readUntilClosed() == .eof)
    }
}

@Test func theBodyDeadlineCoversTheWholeBody() async throws {
    try await withServer { running in
        let client = try running.client()
        let text = requestText(port: running.port, body: "", contentLength: 100)
        client.send(text + String(repeating: " ", count: 10))
        await eventually("partial body") { await running.server.bufferedByteCounts.first.map { $0 >= 10 } ?? false }
        running.clock.advance(by: .seconds(29))
        client.send("x")
        await eventually("second body fragment") { await running.server.bufferedByteCounts == [11] }
        running.clock.advance(by: .seconds(1))
        #expect(status(await client.readResponse()) == 408)
    }
}

@Test func aSilentNewConnectionIsClosedAtTheReadDeadline() async throws {
    try await withServer { running in
        let client = try running.client()
        await eventually("timer armed") { running.clock.remaining == [.seconds(30)] }
        running.clock.advance(by: .seconds(30))
        #expect(await client.readUntilClosed() == .eof)
    }
}

@Test func anIdleKeepAliveSocketSurvivesTheReadDeadlineButNotTheIdleDeadline() async throws {
    try await withServer { running in
        let client = try running.client()
        client.send(requestText(port: running.port))
        #expect(status(await client.readResponse()) == 200)
        await eventually("idle timer") { running.clock.remaining == [.seconds(120)] }
        running.clock.advance(by: .seconds(60))
        client.send(requestText(port: running.port))
        #expect(status(await client.readResponse()) == 200)
        await eventually("idle timer rearmed") { running.clock.remaining == [.seconds(120)] }
        running.clock.advance(by: .seconds(119))
        #expect(await client.readUntilClosed(timeoutMilliseconds: 100) == .timeout)
        running.clock.advance(by: .seconds(1))
        #expect(await client.readUntilClosed() == .eof)
    }
}

@Test func connectionCloseIsHonouredAndKeepAliveIsDefault() async throws {
    try await withServer { running in
        let closing = try running.client()
        closing.send(requestText(port: running.port, extra: ["Connection: close"]))
        guard case .response(let response) = await closing.readResponse() else {
            Issue.record("no response")
            return
        }
        #expect(response.headers["connection"] == "close")
        #expect(await closing.readUntilClosed() == .eof)

        let tokens = try running.client()
        tokens.send(requestText(port: running.port, extra: ["Connection: keep-alive, Close"]))
        #expect(status(await tokens.readResponse()) == 200)
        #expect(await tokens.readUntilClosed() == .eof)

        let reused = try running.client()
        for _ in 0..<3 {
            reused.send(requestText(port: running.port))
            guard case .response(let kept) = await reused.readResponse() else {
                Issue.record("no response")
                return
            }
            #expect(kept.status == 200)
            #expect(kept.headers["connection"] == "keep-alive")
        }
    }
}

@Test func policyAndFramingErrorsAlwaysCloseTheConnection() async throws {
    try await withServer { running in
        let client = try running.client()
        client.send(requestText(port: running.port, extra: ["Origin: http://evil.com"]))
        guard case .response(let response) = await client.readResponse() else {
            Issue.record("no response")
            return
        }
        #expect(response.status == 403)
        #expect(response.headers["connection"] == "close")
        #expect(await client.readUntilClosed() == .eof)
    }
}

@Test func halfClosingAfterARequestStillGetsTheResponse() async throws {
    try await withServer { running in
        let client = try running.client()
        client.send(requestText(port: running.port))
        client.shutdownWrite()
        #expect(status(await client.readResponse()) == 200)
        #expect(await client.readUntilClosed() == .eof)
    }
}

@Test func endOfStreamInTheMiddleOfARequestClosesWithoutRearmingReads() async throws {
    try await withServer { running in
        let head = try running.client()
        head.send("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1")
        head.shutdownWrite()
        #expect(await head.readUntilClosed() == .eof)

        let body = try running.client()
        body.send(requestText(port: running.port, body: "", contentLength: 100))
        body.shutdownWrite()
        #expect(await body.readUntilClosed() == .eof)

        let silent = try running.client()
        silent.shutdownWrite()
        #expect(await silent.readUntilClosed() == .eof)
        await eventually("all released") { await running.server.connectionCount == 0 }
        #expect(running.clock.sleeperCount == 0)
    }
}

@Test func pipelinedRequestsAreAnsweredInOrder() async throws {
    try await withServer { running in
        let client = try running.client()
        let first = requestText(port: running.port, body: "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"ping\"}")
        let second = requestText(port: running.port, body: "{\"jsonrpc\":\"2.0\",\"id\":\"b\",\"method\":\"ping\"}")
        client.send(first + second)
        for expected in ["a", "b"] {
            guard case .response(let response) = await client.readResponse() else {
                Issue.record("no response")
                return
            }
            #expect(response.text.contains("\"id\":\"\(expected)\""))
        }
    }
}

@Test func inputDuringAnInFlightRequestIsNotBuffered() async throws {
    try await withServer { running in
        let host = await running.harness.app.addHost(label: "auto", policy: .autoRun)
        let session = await running.harness.app.openSession(host: host.id)
        let latch = Latch()
        await running.harness.app.configure { $0.runLatch = latch }
        let client = try running.client()
        client.send(requestText(port: running.port, body: runBody(session: session, command: "sleep")))
        await latch.waitForArrival()
        let junk = Data(repeating: 0x41, count: 4 * 1024 * 1024)
        _ = client.sendWhatFits(junk)
        #expect(await running.server.receivingConnectionCount == 0)
        let buffered = await running.server.bufferedByteCounts
        #expect(buffered.allSatisfy { $0 < 64 * 1024 })
        await latch.release()
        #expect(status(await client.readResponse()) == 200)
        #expect(status(await client.readResponse()) == 431)
        #expect(await client.readUntilClosed() == .eof)
    }
}

@Test func anErrorReplyIsDeliveredWhileTheClientKeepsSending() async throws {
    try await withServer { running in
        let client = try running.client()
        client.send(requestText(port: running.port, body: "", extra: ["Content-Length: 2097152"], omit: ["content-length"]))
        _ = client.sendWhatFits(Data(repeating: 0x41, count: 512 * 1024))
        guard case .response(let response) = await client.readResponse() else {
            Issue.record("the reply was lost")
            return
        }
        #expect(response.status == 413)
        #expect(await client.readUntilClosed() == .eof)
        client.close()
        await eventually("socket released") { await running.server.connectionCount == 0 }
    }
}

@Test func aLingeringSocketIsReleasedAfterTheReadDeadline() async throws {
    try await withServer { running in
        let client = try running.client()
        client.send(requestText(port: running.port, extra: ["Origin: http://evil.com"]))
        #expect(status(await client.readResponse()) == 403)
        await eventually("linger timer") { running.clock.remaining == [.seconds(5)] }
        #expect(await running.server.connectionCount == 1)
        running.clock.advance(by: .seconds(5))
        await eventually("socket released") { await running.server.connectionCount == 0 }
    }
}

@Test func tokenRotationRejectsAnAuthenticatedHeadBeforeBodyDispatch() async throws {
    try await withServer { running in
        let client = try running.client()
        let request = requestText(port: running.port)
        let marker = try #require(request.range(of: "\r\n\r\n"))
        client.send(String(request[..<marker.upperBound]) + String(pingBody.prefix(1)))
        await eventually("authenticated head consumed") { await running.server.bufferedByteCounts == [1] }
        running.token.value = "replacement"
        client.send(String(pingBody.dropFirst()))
        await eventually("delay pending") { running.clock.remaining.contains { $0 < .seconds(1) } }
        running.clock.advance(by: .milliseconds(200))
        #expect(status(await client.readResponse()) == 401)
    }
}
