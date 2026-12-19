import Foundation
import Testing

@testable import TermosAI

private func send(_ harness: Harness, _ body: String) async -> (status: Int, body: Data?) {
    await AIRPCDispatcher(executor: harness.executor).handle(body: Data(body.utf8))
}

private func object(_ data: Data?) throws -> [String: Any] {
    let data = try #require(data)
    let parsed = try JSONSerialization.jsonObject(with: data)
    return try #require(parsed as? [String: Any])
}

private func errorReply(_ harness: Harness, _ body: String) async throws -> (code: Int, id: Any, message: String) {
    let outcome = await send(harness, body)
    #expect(outcome.status == 200)
    let reply = try object(outcome.body)
    let error = try #require(reply["error"] as? [String: Any])
    #expect(reply["jsonrpc"] as? String == "2.0")
    return (error["code"] as? Int ?? 0, reply["id"] as Any, error["message"] as? String ?? "")
}

private func resultReply(_ harness: Harness, _ body: String) async throws -> [String: Any] {
    let outcome = await send(harness, body)
    #expect(outcome.status == 200)
    let reply = try object(outcome.body)
    return try #require(reply["result"] as? [String: Any])
}

private let initialize = """
    {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"VERSION",\
    "capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
    """

@Test func malformedJSONIsAParseError() async throws {
    let harness = Harness.make()
    for body in ["{not json", "", "{\"a\":1,\"a\":2}", "\u{FEFF}{}", "{} {}"] {
        let reply = try await errorReply(harness, body)
        #expect(reply.code == -32700, "\(body)")
        #expect(reply.id is NSNull)
    }
    var invalid = Data("{\"jsonrpc\":\"2.0\",\"method\":\"".utf8)
    invalid.append(contentsOf: [0xC3, 0x28])
    invalid.append(Data("\"}".utf8))
    let outcome = await AIRPCDispatcher(executor: harness.executor).handle(body: invalid)
    #expect(outcome.status == 200)
    #expect(await harness.app.log.isEmpty)
}

@Test func deeplyNestedInputIsAParseError() async throws {
    let harness = Harness.make()
    let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":"
        + String(repeating: "[", count: 5000) + String(repeating: "]", count: 5000) + "}"
    #expect(try await errorReply(harness, body).code == -32700)
}

@Test func batchesAreInvalidRequests() async throws {
    let harness = Harness.make()
    let reply = try await errorReply(harness, "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]")
    #expect(reply.code == -32600)
    #expect(reply.message == "Batch requests are not supported")
    #expect(try await errorReply(harness, "[]").code == -32600)
}

@Test func validJSONThatIsNotAnObjectIsAnInvalidRequest() async throws {
    let harness = Harness.make()
    for body in ["1", "\"x\"", "true", "null"] {
        #expect(try await errorReply(harness, body).code == -32600)
    }
}

@Test func theVersionAndMethodMustBeExact() async throws {
    let harness = Harness.make()
    for body in [
        "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}",
        "{\"id\":1,\"method\":\"ping\"}",
        "{\"jsonrpc\":2,\"id\":1,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":5}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":5}",
        "{\"jsonrpc\":\"1.0\",\"method\":\"notifications/initialized\"}",
        "{\"foo\":1}",
    ] {
        let reply = try await errorReply(harness, body)
        #expect(reply.code == -32600, "\(body)")
    }
    #expect(await harness.app.log.isEmpty)
}

@Test func theIDIsEchoedWhenItIsValid() async throws {
    let harness = Harness.make()
    let wrongVersion = try await errorReply(harness, "{\"jsonrpc\":\"1.0\",\"id\":7,\"method\":\"ping\"}")
    #expect(wrongVersion.id as? Int == 7)
    let noMethod = try await errorReply(harness, "{\"jsonrpc\":\"2.0\",\"id\":\"abc\"}")
    #expect(noMethod.id as? String == "abc")
    let ping = await send(harness, "{\"jsonrpc\":\"2.0\",\"id\":\"s-1\",\"method\":\"ping\"}")
    #expect(try object(ping.body)["id"] as? String == "s-1")
}

@Test func onlyStringsAndIntegersAreValidIDs() async throws {
    let harness = Harness.make()
    for id in ["null", "true", "1.5", "{}", "[]", "1e2"] {
        let reply = try await errorReply(harness, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"ping\"}")
        #expect(reply.code == -32600, "\(id)")
        #expect(reply.id is NSNull)
    }
}

@Test func notificationsGetAnEmptyAcceptedReply() async throws {
    let harness = Harness.make()
    for body in [
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}",
    ] {
        let outcome = await send(harness, body)
        #expect(outcome.status == 202)
        #expect(outcome.body == nil)
    }
    #expect(await harness.app.log.isEmpty)
}

@Test func responsesFromTheClientAreAcceptedAndIgnored() async throws {
    let harness = Harness.make()
    let ok = await send(harness, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}")
    #expect(ok.status == 202)
    let error = await send(harness, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":1,\"message\":\"x\"}}")
    #expect(error.status == 202)
    let both = try await errorReply(harness, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{}}")
    #expect(both.code == -32600)
    let noID = try await errorReply(harness, "{\"jsonrpc\":\"2.0\",\"result\":{}}")
    #expect(noID.code == -32600)
}

@Test func unknownMethodsAreMethodNotFound() async throws {
    let harness = Harness.make()
    let reply = try await errorReply(harness, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"teapot/brew\"}")
    #expect(reply.code == -32601)
}

@Test func paramsMustBeAnObject() async throws {
    let harness = Harness.make()
    for method in ["ping", "tools/list", "tools/call", "initialize"] {
        for params in ["[]", "5", "\"x\"", "null", "true"] {
            let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\(method)\",\"params\":\(params)}"
            #expect(try await errorReply(harness, body).code == -32602, "\(body)")
        }
    }
    #expect(await harness.app.log.isEmpty)
}

@Test func toolsCallValidatesNameAndArgumentsBeforeDispatch() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    await harness.app.clearLog()
    for params in [
        "{}", "{\"name\":5}", "{\"name\":\"get_host\",\"arguments\":[1]}",
        "{\"name\":\"get_host\",\"arguments\":\"x\"}", "{\"name\":\"get_host\",\"arguments\":null}",
        "{\"name\":\"get_host\",\"arguments\":{}}", "{\"name\":\"nope\",\"arguments\":{}}",
        "{\"name\":\"get_host\",\"arguments\":{\"host_id\":\"\(host.id.uuidString)\",\"password\":\"x\"}}",
        "{\"name\":\"get_host\",\"arguments\":{\"host_id\":5}}",
    ] {
        let body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":\(params)}"
        #expect(try await errorReply(harness, body).code == -32602, "\(params)")
    }
    #expect(await harness.app.log.isEmpty)
}

@Test func aToolCallReturnsATextContentResult() async throws {
    let harness = Harness.make()
    await harness.app.addHost(label: "web")
    let result = try await resultReply(
        harness, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"list_hosts\"}}")
    #expect(result["isError"] as? Bool == false)
    let content = try #require(result["content"] as? [[String: Any]])
    #expect(content.first?["type"] as? String == "text")
    #expect((content.first?["text"] as? String)?.contains("web") == true)
}

@Test func aFailingToolIsAnErrorResultNotAProtocolError() async throws {
    let harness = Harness.make()
    let result = try await resultReply(harness, """
        {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_host","arguments":{"host_id":"\(UUID().uuidString)"}}}
        """)
    #expect(result["isError"] as? Bool == true)
}

@Test func initializeNegotiatesEverySupportedVersion() async throws {
    let harness = Harness.make()
    for version in ["2025-03-26", "2025-06-18"] {
        let result = try await resultReply(harness, initialize.replacingOccurrences(of: "VERSION", with: version))
        #expect(result["protocolVersion"] as? String == version)
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "Termos")
    }
}

@Test func initializeFallsBackToTheLatestVersion() async throws {
    let harness = Harness.make()
    for version in ["2000-01-01", "2024-11-05", "", "latest"] {
        let result = try await resultReply(harness, initialize.replacingOccurrences(of: "VERSION", with: version))
        #expect(result["protocolVersion"] as? String == AIRPCDispatcher.latestVersion)
    }
}

@Test func initializeRequiresTheClientMetadata() async throws {
    let harness = Harness.make()
    for params in [
        "{}", "{\"protocolVersion\":5,\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}",
        "{\"protocolVersion\":\"2025-06-18\",\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}",
        "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":[],\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}",
        "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}",
        "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\"}}",
        "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"version\":\"1\"}}",
        "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":\"t\"}",
    ] {
        let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":\(params)}"
        #expect(try await errorReply(harness, body).code == -32602, "\(params)")
    }
}

@Test func pingReturnsAnEmptyResult() async throws {
    let harness = Harness.make()
    let result = try await resultReply(harness, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}")
    #expect(result.isEmpty)
}

@Test func toolsListAdvertisesEveryTool() async throws {
    let harness = Harness.make()
    let result = try await resultReply(harness, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")
    let tools = try #require(result["tools"] as? [[String: Any]])
    #expect(tools.count == 21)
    #expect(Set(tools.compactMap { $0["name"] as? String }) == [
        "list_hosts", "get_host", "create_host", "update_host", "delete_host", "move_host",
        "list_groups", "create_group", "delete_group",
        "list_port_forwards", "create_port_forward", "delete_port_forward",
        "set_port_forward_enabled",
        "ssh_connect", "ssh_run", "ssh_upload", "ssh_download", "ssh_disconnect",
        "ssh_transfer_status", "ssh_transfer_cancel",
        "list_ssh_sessions",
    ])
    for tool in tools {
        #expect(tool["description"] is String)
        #expect((tool["inputSchema"] as? [String: Any])?["type"] as? String == "object")
    }
}

@Test func malformedNotificationsAndResponsesDoNotGetAccepted() async throws {
    let harness = Harness.make()
    for body in [
        #"{"jsonrpc":"2.0","method":"ping","params":false}"#,
        #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{}}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized","params":{"_meta":null}}"#,
        #"{"jsonrpc":"2.0","id":1,"error":{"code":0,"message":false}}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"ping","result":null}"#,
    ] {
        #expect(try await errorReply(harness, body).code == -32600)
    }
    #expect(await harness.app.log.isEmpty)
}

@Test func pingAndCatalogueRejectUnexpectedParameters() async throws {
    let harness = Harness.make()
    for method in ["ping", "tools/list"] {
        let body = #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":{"unexpected":false}}"#
        #expect(try await errorReply(harness, body).code == -32602)
    }
}
