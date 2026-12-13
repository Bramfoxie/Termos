import Foundation
import Testing

@testable import TermosAI

private func head(_ text: String) -> Data { Data(text.utf8) }

@Test func parsesMinimalPostHead() {
    let result = AIHTTPParser.parseHead(from: head(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\n\r\n{}"))
    guard case .head(let parsed, let consumed) = result else {
        Issue.record("expected head"); return
    }
    #expect(parsed.method == "POST")
    #expect(parsed.target == "/mcp")
    #expect(parsed.path == "/mcp")
    #expect(parsed.header("content-length") == "2")
    #expect(consumed == "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\n\r\n".utf8.count)
}

@Test func headIsIncompleteWithoutTerminator() {
    let result = AIHTTPParser.parseHead(from: head("POST /mcp HTTP/1.1\r\nHost: x\r\n"))
    guard case .needMore = result else { Issue.record("expected needMore"); return }
}

@Test func oversizedHeadersAreRejected() {
    var text = "POST /mcp HTTP/1.1\r\n"
    for i in 0..<900 { text += "X-Pad-\(i): abcdefghijklmnopqrstuvwxyz0123456789\r\n" }
    text += "\r\n"
    let result = AIHTTPParser.parseHead(from: Data(text.utf8))
    guard case .failure(let status, _) = result else { Issue.record("expected failure"); return }
    #expect(status == 431)
}

@Test func malformedRequestLineIsRejected() {
    let result = AIHTTPParser.parseHead(from: head("GARBAGE\r\n\r\n"))
    guard case .failure(let status, _) = result else { Issue.record("expected failure"); return }
    #expect(status == 400)
}

@Test func malformedHeaderIsRejected() {
    let result = AIHTTPParser.parseHead(from: head("POST /mcp HTTP/1.1\r\nNoColonHere\r\n\r\n"))
    guard case .failure(let status, _) = result else { Issue.record("expected failure"); return }
    #expect(status == 400)
}

@Test func chunkedBodiesAreRejected() {
    let outcome: AIHTTPParseOutcome = .head(
        head: AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.1",
                         headers: ["transfer-encoding": "chunked"]), headerBytes: 10)
    guard case .head(let parsed, _) = outcome else { return }
    guard case .reject(let status, _) = AIHTTPParser.bodyPlan(for: parsed) else {
        Issue.record("expected rejection"); return
    }
    #expect(status == 400)
}

@Test func missingContentLengthIsRejected() {
    let parsed = AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.1", headers: [:])
    guard case .reject(let status, _) = AIHTTPParser.bodyPlan(for: parsed) else {
        Issue.record("expected rejection"); return
    }
    #expect(status == 411)
}

@Test func oversizedBodyIsRejected() {
    let parsed = AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.1",
                            headers: ["content-length": "\(AIHTTPParser.maxBodyBytes + 1)"])
    guard case .reject(let status, _) = AIHTTPParser.bodyPlan(for: parsed) else {
        Issue.record("expected rejection"); return
    }
    #expect(status == 413)
}

@Test func bodyCapIsOneMiB() {
    #expect(AIHTTPParser.maxBodyBytes == 1 * 1024 * 1024)
}

@Test func duplicateContentLengthIsRejected() {
    let parsed = AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.1",
                            headers: ["content-length": "5,5"])
    guard case .reject(let status, _) = AIHTTPParser.bodyPlan(for: parsed) else {
        Issue.record("expected rejection"); return
    }
    #expect(status == 400)
}

@Test func keepAliveDefaults() {
    let eleven = AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.1", headers: [:])
    #expect(AIHTTPParser.keepAlive(head: eleven, responseConnection: nil))
    let closed = AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.1",
                            headers: ["connection": "close"])
    #expect(!AIHTTPParser.keepAlive(head: closed, responseConnection: nil))
    let ten = AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.0", headers: [:])
    #expect(!AIHTTPParser.keepAlive(head: ten, responseConnection: nil))
}

@Test func sequentialRequestsInOneBufferParse() {
    let first = "POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}"
    let second = "POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Length: 40\r\nAuthorization: Bearer wrong\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}"
    var buffer = Data((first + second).utf8)
    guard case .head(_, let firstBytes) = AIHTTPParser.parseHead(from: buffer) else {
        Issue.record("expected first head"); return
    }
    #expect(firstBytes == first.utf8.count - 2)
    buffer.removeFirst(firstBytes + 2)
    guard case .head(let head, let secondBytes) = AIHTTPParser.parseHead(from: buffer) else {
        Issue.record("expected second head"); return
    }
    #expect(head.header("authorization") == "Bearer wrong")
    #expect(secondBytes == (second.utf8.count - 40))
}

@Test func loopbackOriginsPass() {
    #expect(AIRequestPolicy.isLoopbackOrigin("http://localhost:3000"))
    #expect(AIRequestPolicy.isLoopbackOrigin("https://127.0.0.1"))
    #expect(AIRequestPolicy.isLoopbackOrigin("http://[::1]:8080"))
    #expect(AIRequestPolicy.isLoopbackOrigin("http://localhost"))
    #expect(!AIRequestPolicy.isLoopbackOrigin("http://evil.com"))
    #expect(!AIRequestPolicy.isLoopbackOrigin("http://127.0.0.1.evil.com"))
    #expect(!AIRequestPolicy.isLoopbackOrigin("file:///etc/passwd"))
    #expect(!AIRequestPolicy.isLoopbackOrigin("not a url"))
}

@Test func acceptHeaderCheck() {
    #expect(!AIRequestPolicy.acceptsJSON(nil))
    #expect(!AIRequestPolicy.acceptsJSON("application/json;q=0, */*"))
    #expect(!AIRequestPolicy.acceptsJSON("*/json"))
    #expect(AIRequestPolicy.acceptsJSON("application/json; q=0.5"))
    #expect(AIRequestPolicy.acceptsJSON("application/json"))
    #expect(AIRequestPolicy.acceptsJSON("application/json, text/event-stream"))
    #expect(AIRequestPolicy.acceptsJSON("*/*"))
    #expect(!AIRequestPolicy.acceptsJSON("text/html"))
    #expect(!AIRequestPolicy.acceptsJSON("text/event-stream"))
    #expect(AIRequestPolicy.acceptsJSON(#"text/html; profile="a,b;c", application/json"#))
    #expect(!AIRequestPolicy.acceptsJSON(#"application/json, text/html; profile="unfinished"#))
    #expect(!AIRequestPolicy.acceptsJSON("application/json, */json"))
}

@Test func strictHTTPFramingAndAuthorities() {
    for headers in [
        "Content-Length : 0", "Content-Length: 0\r\nContent-Length:",
        "Host: localhost\r\nHost: elsewhere", "Origin: http://localhost\nX: value",
    ] {
        guard case .failure = AIHTTPParser.parseHead(from: head("POST /mcp HTTP/1.1\r\n\(headers)\r\n\r\n")) else {
            Issue.record("Malformed headers were accepted")
            continue
        }
    }
    for headers in [
        ["content-length": "+3"], ["content-length": "0,"],
        ["content-length": "0", "transfer-encoding": "gzip"],
    ] {
        let request = AIHTTPHead(method: "POST", target: "/mcp", version: "HTTP/1.1", headers: headers)
        guard case .reject = AIHTTPParser.bodyPlan(for: request) else {
            Issue.record("Ambiguous framing was accepted")
            continue
        }
    }
    #expect(AIRequestPolicy.allowsHost("127.0.0.1:1234", port: 1234))
    #expect(!AIRequestPolicy.allowsHost("127.0.0.1:1235", port: 1234))
    #expect(!AIRequestPolicy.allowsHost("foreign.invalid:1234", port: 1234))
    #expect(!AIRequestPolicy.isLoopbackOrigin("http://localhost/path"))
    #expect(!AIRequestPolicy.isLoopbackOrigin("http://user@localhost"))
}

@Test func constantTimeAuth() {
    #expect(AIRequestPolicy.constantTimeEquals("token-abc", "token-abc"))
    #expect(!AIRequestPolicy.constantTimeEquals("token-abc", "token-abd"))
    #expect(!AIRequestPolicy.constantTimeEquals("short", "a-much-longer-token"))
    #expect(!AIRequestPolicy.constantTimeEquals("anything", ""))
    #expect(!AIRequestPolicy.constantTimeEquals("", ""))
}

@Test func versionNegotiation() {
    #expect(AIRPCDispatcher.negotiatedVersion(requested: "2024-11-05") == AIRPCDispatcher.latestVersion)
    #expect(AIRPCDispatcher.negotiatedVersion(requested: "2025-03-26") == "2025-03-26")
    #expect(AIRPCDispatcher.negotiatedVersion(requested: "2025-06-18") == "2025-06-18")
    #expect(AIRPCDispatcher.negotiatedVersion(requested: "1999-01-01") == AIRPCDispatcher.latestVersion)
    #expect(AIRPCDispatcher.negotiatedVersion(requested: nil) == AIRPCDispatcher.latestVersion)
}

@Test func originFormRequiresValidPathAndQueryBytes() {
    for target in ["/mcp?x=%", "/mcp?x=%A", "/mcp?x=%AZ", "/mcp?x=[a]"] {
        let response = AIHTTPParser.parseHead(from: head("POST \(target) HTTP/1.1\r\n\r\n"))
        guard case .failure(status: 400, message: _) = response else {
            Issue.record("Expected rejection for \(target)")
            continue
        }
    }
    let good = AIHTTPParser.parseHead(from: head("POST /mcp?x=%3F+hello HTTP/1.1\r\n\r\n"))
    if case .head = good {} else { Issue.record("Expected valid query") }
}
