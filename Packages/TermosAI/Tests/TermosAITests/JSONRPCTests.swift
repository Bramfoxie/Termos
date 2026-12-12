import Foundation
import Testing

@testable import TermosAI

private func dispatcher(
    _ fixtures: TestFixtures? = nil
) -> (AIRPCDispatcher, TestFixtures) {
    let owned = fixtures ?? TestFixtures.make()
    return (AIRPCDispatcher(executor: owned.executor), owned)
}

private func rpc(_ body: String) -> Data { Data(body.utf8) }

private func responseObject(_ outcome: (status: Int, body: Data?)) throws -> [String: Any] {
    let body = try #require(outcome.body)
    let value = try JSONSerialization.jsonObject(with: body)
    return try #require(value as? [String: Any])
}

@Test func parseErrorHasCorrectCode() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc("{not json"))
    #expect(outcome.status == 200)
    let object = try responseObject(outcome)
    let error = try #require(object["error"] as? [String: Any])
    #expect(error["code"] as? Int == -32700)
    #expect(object["id"] is NSNull)
}

@Test func batchRequestsAreRejected() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc("[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]"))
    #expect(outcome.status == 200)
    let object = try responseObject(outcome)
    let error = try #require(object["error"] as? [String: Any])
    #expect(error["code"] as? Int == -32600)
}

@Test func missingMethodWithIDIsInvalidRequest() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc("{\"jsonrpc\":\"2.0\",\"id\":1}"))
    let object = try responseObject(outcome)
    let error = try #require(object["error"] as? [String: Any])
    #expect(error["code"] as? Int == -32600)
    #expect(object["id"] as? Int == 1)
}

@Test func unknownMethodHasCorrectCode() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(
        body: rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"teapot/brew\"}"))
    let object = try responseObject(outcome)
    let error = try #require(object["error"] as? [String: Any])
    #expect(error["code"] as? Int == -32601)
}

@Test func toolsCallWithoutNameIsInvalidParams() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(
        body: rpc("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{}}"))
    let object = try responseObject(outcome)
    let error = try #require(object["error"] as? [String: Any])
    #expect(error["code"] as? Int == -32602)
}

@Test func toolsCallWithNonObjectArgumentsIsInvalidParams() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(
        body: rpc("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"ping\",\"arguments\":[1,2]}}"))
    let object = try responseObject(outcome)
    let error = try #require(object["error"] as? [String: Any])
    #expect(error["code"] as? Int == -32602)
}

@Test func notificationsGet202WithNoBody() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc("{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}"))
    #expect(outcome.status == 202)
    #expect(outcome.body == nil)
}

@Test func initializeNegotiatesRequestedVersion() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}"))
    let object = try responseObject(outcome)
    let result = try #require(object["result"] as? [String: Any])
    #expect(result["protocolVersion"] as? String == "2025-03-26")
}

@Test func initializeFallsBackToLatestVersion() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2000-01-01\"}}"))
    let object = try responseObject(outcome)
    let result = try #require(object["result"] as? [String: Any])
    #expect(result["protocolVersion"] as? String == AIRPCDispatcher.latestVersion)
}

@Test func pingReturnsEmptyResult() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}"))
    let object = try responseObject(outcome)
    #expect(object["id"] as? Int == 7)
    let result = try #require(object["result"] as? [String: Any])
    #expect(result.isEmpty)
}

@Test func toolsListAdvertisesAllTools() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(
        body: rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}"))
    let object = try responseObject(outcome)
    let result = try #require(object["result"] as? [String: Any])
    let tools = try #require(result["tools"] as? [[String: Any]])
    #expect(tools.count == 19)
    for tool in tools {
        #expect(tool["description"] is String)
        #expect(tool["inputSchema"] is [String: Any])
    }
}

@Test func toolsListNamesMatchExactly() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(
        body: rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}"))
    let object = try responseObject(outcome)
    let result = try #require(object["result"] as? [String: Any])
    let tools = try #require(result["tools"] as? [[String: Any]])
    #expect(Set(tools.compactMap { $0["name"] as? String }) == [
        "list_hosts", "get_host", "create_host", "update_host", "delete_host", "move_host",
        "list_groups", "create_group", "delete_group",
        "list_port_forwards", "create_port_forward", "delete_port_forward",
        "set_port_forward_enabled",
        "ssh_connect", "ssh_run", "ssh_upload", "ssh_download", "ssh_disconnect",
        "list_ssh_sessions",
    ])
}

@Test func unknownToolIsAnErrorResult() async throws {
    let (handler, _) = dispatcher()
    let outcome = await handler.handle(body: rpc(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\",\"arguments\":{}}}"))
    let object = try responseObject(outcome)
    let result = try #require(object["result"] as? [String: Any])
    #expect(result["isError"] as? Bool == true)
}
