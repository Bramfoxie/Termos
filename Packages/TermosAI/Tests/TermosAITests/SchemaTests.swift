import Foundation
import Testing

@testable import TermosAI

private func schema(_ name: String) -> AIToolSchema { AIToolCatalogue.schema(named: name)! }

private func rejection(_ tool: String, _ arguments: AIJSONValue?) -> String? {
    do {
        _ = try schema(tool).validate(arguments)
        return nil
    } catch {
        return error.message
    }
}

private let hostID = "5B7B2E0E-4F54-4E42-9C0E-3B6C3C1B1A11"

@Test func catalogueNamesAreUnique() {
    #expect(AIToolCatalogue.schemas.count == 21)
    #expect(Set(AIToolCatalogue.schemas.map(\.name)).count == 21)
}

@Test func everyDescriptorForbidsExtraProperties() throws {
    for descriptor in AIToolCatalogue.descriptors() {
        let input = try #require(descriptor.objectValue?["inputSchema"]?.objectValue)
        #expect(input["additionalProperties"] == false)
    }
}

@Test func unknownArgumentsAreRejected() {
    #expect(rejection("get_host", ["host_id": .string(hostID), "password": "x"]) == "unknown argument 'password'")
    #expect(rejection("list_hosts", ["anything": 1]) == "unknown argument 'anything'")
    #expect(rejection("create_host", ["hostname": "h", "private_key": "k"]) != nil)
}

@Test func integersAreExact() {
    let bad: [AIJSONValue] = [
        .string("22"), .number("22.5"), .number("22.00000000000000000001"), true, nil, .number("1e30"),
        .integer(0), .integer(65536), .integer(-1), .integer(Int64.max),
    ]
    for value in bad {
        #expect(rejection("create_host", ["hostname": "h", "port": value]) != nil)
    }
    #expect(rejection("create_host", ["hostname": "h", "port": 22]) == nil)
    #expect(rejection("create_host", ["hostname": "h", "port": .number("22.0")]) == nil)
    #expect(rejection("create_host", ["hostname": "h", "port": .number("220e-1")]) == nil)
    #expect(rejection("create_host", ["hostname": "h", "port": 65535]) == nil)
}

@Test func wrongTypedOptionalValuesAreNotDropped() {
    #expect(rejection("update_host", ["host_id": .string(hostID), "label": 5]) != nil)
    #expect(rejection("update_host", ["host_id": .string(hostID), "label": nil]) != nil)
    #expect(rejection("update_host", ["host_id": .string(hostID), "group_id": 7]) != nil)
    #expect(rejection("set_port_forward_enabled", ["forward_id": .string(hostID), "enabled": 1]) != nil)
    #expect(rejection("set_port_forward_enabled", ["forward_id": .string(hostID), "enabled": "true"]) != nil)
}

@Test func requiredArgumentsAreEnforced() {
    #expect(rejection("get_host", nil) == "'host_id' is required")
    #expect(rejection("move_host", ["host_id": .string(hostID)]) == nil)
    #expect(rejection("create_host", [:]) == "'hostname' is required")
}

@Test func argumentsMustBeAnObject() {
    #expect(rejection("list_hosts", [1]) == "arguments must be an object")
    #expect(rejection("list_hosts", "x") == "arguments must be an object")
    #expect(rejection("list_hosts", nil) == nil)
}

@Test func hostnamesAndUsernamesRejectControlsAndOptionLookalikes() {
    for hostname in ["bad\u{0}host", "a\nb", "a b", "tab\there", "\u{7F}", "", "-oProxyCommand=x", "\u{85}x"] {
        #expect(rejection("create_host", ["hostname": .string(hostname)]) != nil)
    }
    for username in ["bad\nuser", "-l", "\u{9F}"] {
        #expect(rejection("create_host", ["hostname": "h", "username": .string(username)]) != nil)
    }
    #expect(rejection("create_host", ["hostname": "2001:db8::1", "username": "DOMAIN\\user"]) == nil)
    #expect(rejection("create_host", ["hostname": "h", "username": ""]) == nil)
}

@Test func remotePathsMustBeAbsolute() {
    let base: [String: AIJSONValue] = ["session_id": .string(hostID), "content": "x"]
    func upload(_ path: String) -> String? {
        var arguments = base
        arguments["remote_path"] = .string(path)
        return rejection("ssh_upload", .object(arguments))
    }
    #expect(upload("relative/file") != nil)
    #expect(upload("") != nil)
    #expect(upload("/tmp/a\nb") != nil)
    #expect(upload("/tmp/ok") == nil)
    #expect(upload("C:\\Users\\a\\f.txt") == nil)
    #expect(upload("c:/Users/a") == nil)
    #expect(upload("C:") != nil)
    #expect(upload("CC:\\x") != nil)
}

@Test func windowsDrivePathsTakeTheSFTPForm() {
    #expect(AIRemotePath.normalized("C:\\Users\\Иван\\f.txt") == "/C:/Users/Иван/f.txt")
    #expect(AIRemotePath.normalized("d:/data") == "/d:/data")
    #expect(AIRemotePath.normalized("/C:/Users") == "/C:/Users")
    #expect(AIRemotePath.normalized("/tmp/a\\b") == "/tmp/a\\b")
    #expect(AIRemotePath.drivePath("Ж:\\x") == nil)
}

@Test func uploadSourcesAreMutuallyExclusive() {
    let common: [String: AIJSONValue] = ["session_id": .string(hostID), "remote_path": "/tmp/x"]
    func upload(_ extra: [String: AIJSONValue]) -> String? {
        rejection("ssh_upload", .object(common.merging(extra) { _, new in new }))
    }
    #expect(upload([:]) != nil)
    #expect(upload(["content": "a", "content_base64": "YQ=="]) != nil)
    #expect(upload(["content": "a", "local_path": "/tmp/a"]) != nil)
    #expect(upload(["content": "a", "content_base64": "YQ==", "local_path": "/tmp/a"]) != nil)
    #expect(upload(["content": ""]) == nil)
    #expect(upload(["local_path": "/tmp/a"]) == nil)
    #expect(upload(["local_path": "relative"]) != nil)
}

@Test func commandsMustBeNonEmptyAndFreeOfNUL() {
    func run(_ command: String) -> String? {
        rejection("ssh_run", ["session_id": .string(hostID), "command": .string(command)])
    }
    #expect(run("") != nil)
    #expect(run("a\u{0}b") != nil)
    #expect(run("echo a\nb\tc") == nil)
}

@Test func uuidsMustBeCanonical() {
    #expect(rejection("get_host", ["host_id": "not-a-uuid"]) != nil)
    #expect(rejection("get_host", ["host_id": .string(" " + hostID)]) != nil)
    #expect(rejection("get_host", ["host_id": .string(hostID.lowercased())]) == nil)
    #expect(rejection("move_host", ["host_id": .string(hostID), "group_id": ""]) == nil)
    #expect(rejection("move_host", ["host_id": .string(hostID), "group_id": "x"]) != nil)
}

@Test func forwardRulesAreValidatedPerItem() {
    func create(_ rules: AIJSONValue) -> String? {
        rejection("create_port_forward", [
            "direction": "local_to_remote", "host_id": .string(hostID), "rules": rules,
        ])
    }
    #expect(create([]) != nil)
    #expect(create([["listen_port": 1, "dest_port": 2]]) == nil)
    #expect(create([["listen_port": 1]]) != nil)
    #expect(create([["listen_port": 0, "dest_port": 2]]) != nil)
    #expect(create([["listen_port": 1, "dest_port": 2, "extra": 1]]) != nil)
    #expect(create([["listen_port": "1", "dest_port": 2]]) != nil)
    #expect(create([1]) != nil)
    let tooMany = AIJSONValue.array(Array(
        repeating: ["listen_port": 1, "dest_port": 2], count: AIToolCatalogue.maxForwardRules + 1))
    #expect(create(tooMany) != nil)
    #expect(rejection("create_port_forward", [
        "direction": "sideways", "host_id": .string(hostID), "rules": [["listen_port": 1, "dest_port": 2]],
    ]) != nil)
}

@Test func validatedArgumentsExposeTypedValues() throws {
    let arguments = try schema("create_port_forward").validate([
        "direction": "remote_to_local", "host_id": .string(hostID), "name": "n",
        "rules": [["listen_port": 80, "dest_port": 8080, "dest_host": "db"]],
    ])
    #expect(arguments.string("direction") == "remote_to_local")
    #expect(arguments.uuid("host_id") == UUID(uuidString: hostID))
    let rule = try #require(arguments.objects("rules").first)
    #expect(rule.integer("listen_port") == 80)
    #expect(rule.string("dest_host") == "db")
}

@Test func publishedSchemaMatchesTheValidator() throws {
    let descriptor = schema("ssh_upload").descriptor()
    let input = try #require(descriptor.objectValue?["inputSchema"]?.objectValue)
    let required = try #require(input["required"]?.arrayValue)
    #expect(Set(required.compactMap(\.stringValue)) == ["session_id", "remote_path"])
    let properties = try #require(input["properties"]?.objectValue)
    #expect(properties["remote_path"]?.objectValue?["pattern"]?.stringValue?.hasPrefix("^(/|[A-Za-z]:") == true)
    #expect(properties["local_path"]?.objectValue?["pattern"]?.stringValue?.hasPrefix("^/") == true)
    #expect(input["oneOf"]?.arrayValue?.count == 3)
    let host = try #require(schema("create_host").descriptor().objectValue?["inputSchema"]?.objectValue)
    let port = try #require(host["properties"]?.objectValue?["port"]?.objectValue)
    #expect(port["minimum"] == 1)
    #expect(port["maximum"] == 65535)
}

@Test func sectionIDMustBeAUUIDOrEmpty() {
    let host = UUID().uuidString
    #expect(rejection("move_host", ["host_id": .string(host), "section_id": ""]) == nil)
    #expect(rejection("move_host", ["host_id": .string(host), "section_id": .string(UUID().uuidString)]) == nil)
    #expect(rejection("move_host", ["host_id": .string(host), "section_id": "x"]) != nil)
    #expect(rejection("update_host", ["host_id": .string(host), "section_id": 7]) != nil)
}
