import Foundation

enum AIRPCError: Sendable {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
}

struct AIRPCDispatcher: Sendable {
    static let supportedVersions: Set<String> = ["2024-11-05", "2025-03-26", "2025-06-18"]
    static let latestVersion = "2025-06-18"

    let executor: AIToolExecutor

    static func negotiatedVersion(requested: Any?) -> String {
        if let requested = requested as? String, supportedVersions.contains(requested) {
            return requested
        }
        return latestVersion
    }

    func handle(body: Data) async -> (status: Int, body: Data?) {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: body)
        } catch {
            return (200, envelope(["jsonrpc": "2.0", "id": NSNull(),
                                   "error": ["code": AIRPCError.parseError, "message": "Parse error"]]))
        }
        guard let object = root as? [String: Any] else {
            return (200, envelope(["jsonrpc": "2.0", "id": NSNull(),
                                   "error": ["code": AIRPCError.invalidRequest,
                                             "message": "Batch requests are not supported"]]))
        }
        let id = object["id"]
        guard let method = object["method"] as? String else {
            if id == nil { return (202, nil) }
            return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(),
                                   "error": ["code": AIRPCError.invalidRequest,
                                             "message": "Invalid Request"]]))
        }
        if id == nil { return (202, nil) }
        let params = object["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [
                "protocolVersion": Self.negotiatedVersion(requested: params["protocolVersion"]),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "Termos", "version": "1.0"],
            ] as [String: Any]]))
        case "ping":
            return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(),
                                   "result": [:] as [String: Any]]))
        case "tools/list":
            return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [
                "tools": AIToolCatalogue.descriptors().compactMap { try? JSONSerialization.jsonObject(with: $0.encoded()) },
            ]]))
        case "tools/call":
            guard let name = params["name"] as? String else {
                return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(),
                                       "error": ["code": AIRPCError.invalidParams,
                                                 "message": "Missing tool name"]]))
            }
            guard params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(),
                                       "error": ["code": AIRPCError.invalidParams,
                                                 "message": "arguments must be an object"]]))
            }
            let arguments = (params["arguments"] as? [String: Any])
                .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { try? AIJSONParser.parse($0) }
            switch await executor.call(name: name, arguments: arguments ?? [:]) {
            case .invalidParams(let message):
                return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(),
                                       "error": ["code": AIRPCError.invalidParams, "message": message]]))
            case .result(let result):
                return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [
                    "content": [["type": "text", "text": result.text]],
                    "isError": result.isError,
                ] as [String: Any]]))
            }
        default:
            return (200, envelope(["jsonrpc": "2.0", "id": id ?? NSNull(),
                                   "error": ["code": AIRPCError.methodNotFound,
                                             "message": "Unknown method: \(method)"]]))
        }
    }

    private func envelope(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object)
    }
}
