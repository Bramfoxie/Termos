import Foundation

enum AIRPCError: Sendable {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
}

/// JSON-RPC 2.0 over one HTTP request per message, as MCP uses it. Batches are not accepted.
/// Requests are stateless: `initialize` is not required before other methods, and no session id
/// is issued. `notifications/cancelled` and every other notification is acknowledged and ignored.
struct AIRPCDispatcher: Sendable {
    /// Newest first.
    static let supportedVersions = [latestVersion, defaultVersion]
    static let latestVersion = "2025-06-18"
    /// The version a request is treated as when it carries no MCP-Protocol-Version header.
    static let defaultVersion = "2025-03-26"

    let executor: AIToolExecutor

    static func negotiatedVersion(requested: String?) -> String {
        if let requested, supportedVersions.contains(requested) { return requested }
        return latestVersion
    }

    private enum Message {
        case request(id: AIJSONValue, method: String, params: [String: AIJSONValue]?, paramsValid: Bool)
        case notification
        case response
        case invalid(id: AIJSONValue, message: String)
    }

    func handle(body: Data) async -> (status: Int, body: Data?) {
        let root: AIJSONValue
        do throws(AIJSONError) {
            root = try AIJSONParser.parse(body)
        } catch {
            let message = error == .duplicateKey ? "Duplicate member name"
                : error == .tooDeep ? "Message nested too deeply" : "Parse error"
            return (200, Self.failure(id: .null, code: AIRPCError.parseError, message: message))
        }
        switch Self.classify(root) {
        case .notification, .response:
            return (202, nil)
        case .invalid(let id, let message):
            return (200, Self.failure(id: id, code: AIRPCError.invalidRequest, message: message))
        case .request(let id, let method, let params, let paramsValid):
            guard paramsValid else {
                return (200, Self.failure(id: id, code: AIRPCError.invalidParams, message: "params must be an object"))
            }
            return (200, await respond(id: id, method: method, params: params ?? [:]))
        }
    }

    private static func validID(_ value: AIJSONValue?) -> AIJSONValue? {
        switch value {
        case .string?, .integer?: return value
        default: return nil
        }
    }

    private static func classify(_ root: AIJSONValue) -> Message {
        if case .array = root { return .invalid(id: .null, message: "Batch requests are not supported") }
        guard case .object(let object) = root else { return .invalid(id: .null, message: "Invalid Request") }
        let id = validID(object["id"])
        guard object["jsonrpc"] == .string("2.0") else {
            return .invalid(id: id ?? .null, message: "jsonrpc must be \"2.0\"")
        }
        guard let method = object["method"] else {
            let hasResult = object["result"] != nil
            let hasError = object["error"] != nil
            if id != nil, object["params"] == nil, hasResult != hasError {
                if hasResult { return .response }
                if let error = object["error"]?.objectValue,
                   error["code"]?.integerValue != nil, error["message"]?.stringValue != nil {
                    return .response
                }
            }
            return .invalid(id: id ?? .null, message: "Invalid Request")
        }
        guard object["result"] == nil, object["error"] == nil else {
            return .invalid(id: id ?? .null, message: "Invalid Request")
        }
        guard case .string(let name) = method, !name.isEmpty else {
            return .invalid(id: id ?? .null, message: "method must be a string")
        }
        if object["id"] != nil, id == nil {
            return .invalid(id: .null, message: "id must be a string or an integer")
        }
        guard let id else {
            guard object["params"] == nil || object["params"]?.objectValue != nil,
                  validNotification(method: name, params: object["params"]?.objectValue ?? [:]) else {
                return .invalid(id: .null, message: "Invalid notification params")
            }
            return .notification
        }
        switch object["params"] {
        case nil: return .request(id: id, method: name, params: nil, paramsValid: true)
        case .object(let params)?: return .request(id: id, method: name, params: params, paramsValid: true)
        default: return .request(id: id, method: name, params: nil, paramsValid: false)
        }
    }

    private static func validNotification(method: String, params: [String: AIJSONValue]) -> Bool {
        guard validMetadata(params["_meta"]) else { return false }
        switch method {
        case "ping", "notifications/initialized":
            return params.keys.allSatisfy { $0 == "_meta" }
        case "notifications/cancelled":
            return validID(params["requestId"]) != nil
                && (params["reason"] == nil || params["reason"]?.stringValue != nil)
                && params.keys.allSatisfy { ["requestId", "reason", "_meta"].contains($0) }
        case "initialize", "tools/call", "tools/list":
            return false
        default:
            return true
        }
    }

    private static func validMetadata(_ value: AIJSONValue?) -> Bool {
        value == nil || value?.objectValue != nil
    }

    private func respond(id: AIJSONValue, method: String, params: [String: AIJSONValue]) async -> Data {
        guard Self.validMetadata(params["_meta"]) else {
            return Self.failure(id: id, code: AIRPCError.invalidParams, message: "_meta must be an object")
        }
        switch method {
        case "initialize":
            guard case .string(let requested)? = params["protocolVersion"],
                  case .object? = params["capabilities"],
                  case .object(let client)? = params["clientInfo"],
                  let name = client["name"]?.stringValue, !name.isEmpty,
                  let version = client["version"]?.stringValue, !version.isEmpty else {
                return Self.failure(
                    id: id, code: AIRPCError.invalidParams,
                    message: "initialize needs protocolVersion, capabilities and clientInfo with name and version")
            }
            return Self.success(id: id, result: [
                "protocolVersion": .string(Self.negotiatedVersion(requested: requested)),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "Termos", "version": "1.0"],
            ])
        case "ping", "tools/list":
            guard params.keys.allSatisfy({ $0 == "_meta" }) else {
                return Self.failure(id: id, code: AIRPCError.invalidParams, message: "Unexpected params")
            }
            if method == "ping" { return Self.success(id: id, result: [:]) }
            return Self.success(id: id, result: ["tools": .array(AIToolCatalogue.descriptors())])
        case "tools/call":
            guard case .string(let name)? = params["name"] else {
                return Self.failure(id: id, code: AIRPCError.invalidParams, message: "name must be a string")
            }
            switch params["arguments"] {
            case nil, .object?: break
            default:
                return Self.failure(id: id, code: AIRPCError.invalidParams, message: "arguments must be an object")
            }
            switch await executor.call(name: name, arguments: params["arguments"]) {
            case .invalidParams(let message):
                return Self.failure(id: id, code: AIRPCError.invalidParams, message: message)
            case .result(let result):
                return Self.success(id: id, result: [
                    "content": [["type": "text", "text": .string(result.text)]],
                    "isError": .bool(result.isError),
                ])
            }
        default:
            return Self.failure(
                id: id, code: AIRPCError.methodNotFound, message: "Unknown method: \(method.prefix(64))")
        }
    }

    private static func success(id: AIJSONValue, result: AIJSONValue) -> Data {
        let response = AIJSONValue.object(["jsonrpc": "2.0", "id": id, "result": result])
        return response.encoded(maxBytes: AIToolExecutor.maxResultWireBytes)
            ?? failure(id: id, code: -32603, message: "Response exceeds the byte limit")
    }

    private static func failure(id: AIJSONValue, code: Int, message: String) -> Data {
        AIJSONValue.object([
            "jsonrpc": "2.0", "id": id,
            "error": ["code": .integer(Int64(code)), "message": .string(message)],
        ]).encoded()
    }
}
