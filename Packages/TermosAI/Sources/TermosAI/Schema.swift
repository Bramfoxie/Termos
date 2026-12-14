import Foundation

struct AIArgumentError: Error, Sendable, Equatable {
    var message: String
}

enum AIStringKind: Sendable, Equatable {
    /// Single-line text without control characters.
    case text(maxBytes: Int)
    /// Text with at least one character that is not whitespace.
    case name(maxBytes: Int)
    case hostname
    /// A host name or address that may be empty, meaning "use the default".
    case optionalHostname
    case username
    case command
    case remotePath
    case localPath
    /// Any UTF-8 text, control characters included.
    case content(maxBytes: Int)
}

indirect enum AIPropertyKind: Sendable, Equatable {
    case string(AIStringKind)
    case integer(ClosedRange<Int64>)
    case boolean
    case uuid
    /// A UUID, or the empty string for "no group".
    case optionalUUID
    case choice([String])
    case objects([AIProperty], count: ClosedRange<Int>)
}

struct AIProperty: Sendable, Equatable {
    var name: String
    var description: String
    var kind: AIPropertyKind
    var required = false
}

struct AIToolSchema: Sendable, Equatable {
    var name: String
    var description: String
    var properties: [AIProperty]
    /// Names of which exactly one must be present.
    var exactlyOneOf: [String] = []

    func descriptor() -> AIJSONValue {
        var schema = AIJSONValue.object(Self.objectSchema(properties))
        if !exactlyOneOf.isEmpty, case .object(var members) = schema {
            members["oneOf"] = .array(exactlyOneOf.map { .object(["required": .array([.string($0)])]) })
            schema = .object(members)
        }
        return ["name": .string(name), "description": .string(description), "inputSchema": schema]
    }

    private static func objectSchema(_ properties: [AIProperty]) -> [String: AIJSONValue] {
        var members: [String: AIJSONValue] = [
            "type": "object",
            "properties": .object(Dictionary(uniqueKeysWithValues: properties.map {
                ($0.name, propertySchema($0))
            })),
            "additionalProperties": false,
        ]
        let required = properties.filter(\.required).map { AIJSONValue.string($0.name) }
        if !required.isEmpty { members["required"] = .array(required) }
        return members
    }

    private static func propertySchema(_ property: AIProperty) -> AIJSONValue {
        var members: [String: AIJSONValue] = ["description": .string(property.description)]
        switch property.kind {
        case .string(let kind):
            members["type"] = "string"
            switch kind {
            case .text(let max):
                stringLimits(max, pattern: #"^[^\u0000-\u001f\u007f-\u009f]*$"#, in: &members)
            case .name(let max):
                stringLimits(max, pattern: #"^(?=.*\S)[^\u0000-\u001f\u007f-\u009f]+$"#, in: &members)
            case .content(let max):
                stringLimits(max, in: &members)
            case .hostname, .optionalHostname:
                if kind == .hostname { members["minLength"] = 1 }
                stringLimits(255, pattern: #"^(?!-)[^\s\u0000-\u001f\u007f-\u009f]*$"#, in: &members)
            case .username:
                stringLimits(255, pattern: #"^(?!-)[^\u0000-\u001f\u007f-\u009f]*$"#, in: &members)
            case .command:
                members["minLength"] = 1
                stringLimits(AIArgumentRules.maxCommandBytes, pattern: #"^[^\u0000]+$"#, in: &members)
            case .remotePath:
                stringLimits(
                    AIArgumentRules.maxPathBytes, pattern: #"^(/|[A-Za-z]:[\\/])[^\u0000-\u001f\u007f-\u009f]*$"#,
                    in: &members)
            case .localPath:
                stringLimits(AIArgumentRules.maxPathBytes, pattern: #"^/[^\u0000-\u001f\u007f-\u009f]*$"#, in: &members)
            }
        case .integer(let range):
            members["type"] = "integer"
            members["minimum"] = .integer(range.lowerBound)
            members["maximum"] = .integer(range.upperBound)
        case .boolean: members["type"] = "boolean"
        case .uuid:
            members["type"] = "string"
            members["pattern"] = .string("^" + uuidPattern + "$")
        case .optionalUUID:
            members["type"] = "string"
            members["pattern"] = .string("^(" + uuidPattern + ")?$")
        case .choice(let values): members["type"] = "string"; members["enum"] = .array(values.map { .string($0) })
        case .objects(let items, let count):
            members["type"] = "array"
            members["minItems"] = .integer(Int64(count.lowerBound))
            members["maxItems"] = .integer(Int64(count.upperBound))
            members["items"] = .object(objectSchema(items))
        }
        return .object(members)
    }

    private static let uuidPattern = "[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"

    private static func stringLimits(_ bytes: Int, pattern: String? = nil, in members: inout [String: AIJSONValue]) {
        members["maxLength"] = .integer(Int64(bytes))
        members["x-maxUtf8Bytes"] = .integer(Int64(bytes))
        if let pattern { members["pattern"] = .string(pattern) }
    }

    /// Checks `arguments` against the schema. This is the only place tool input is validated.
    func validate(_ arguments: AIJSONValue?) throws(AIArgumentError) -> AIArguments {
        let members: [String: AIJSONValue]
        switch arguments {
        case nil: members = [:]
        case .object(let object)?: members = object
        default: throw AIArgumentError(message: "arguments must be an object")
        }
        try Self.check(members, properties: properties)
        if !exactlyOneOf.isEmpty {
            let present = exactlyOneOf.filter { members[$0] != nil }
            guard present.count == 1 else {
                let names = exactlyOneOf.map { "'\($0)'" }.joined(separator: ", ")
                throw AIArgumentError(message: "Provide exactly one of \(names).")
            }
        }
        return AIArguments(members)
    }

    private static func check(
        _ members: [String: AIJSONValue], properties: [AIProperty]
    ) throws(AIArgumentError) {
        let known = Set(properties.map(\.name))
        if let unknown = members.keys.sorted().first(where: { !known.contains($0) }) {
            throw AIArgumentError(message: "unknown argument '\(unknown.prefix(64))'")
        }
        for property in properties {
            guard let value = members[property.name] else {
                if property.required { throw AIArgumentError(message: "'\(property.name)' is required") }
                continue
            }
            try check(value, as: property)
        }
    }

    private static func check(_ value: AIJSONValue, as property: AIProperty) throws(AIArgumentError) {
        let name = property.name
        func fail(_ expectation: String) -> AIArgumentError {
            AIArgumentError(message: "'\(name)' must be \(expectation)")
        }
        switch property.kind {
        case .string(let kind):
            guard case .string(let text) = value else { throw fail("a string") }
            if let problem = AIArgumentRules.problem(with: text, kind: kind) { throw fail(problem) }
        case .integer(let range):
            guard let number = value.exactIntegralValue, range.contains(number) else {
                throw fail("an integer between \(range.lowerBound) and \(range.upperBound)")
            }
        case .boolean:
            guard case .bool = value else { throw fail("a boolean") }
        case .uuid:
            guard case .string(let text) = value, UUID(uuidString: text) != nil else {
                throw fail("a UUID")
            }
        case .optionalUUID:
            guard case .string(let text) = value, text.isEmpty || UUID(uuidString: text) != nil else {
                throw fail("a UUID or an empty string")
            }
        case .choice(let allowed):
            guard case .string(let text) = value, allowed.contains(text) else {
                throw fail("one of \(allowed.joined(separator: ", "))")
            }
        case .objects(let items, let count):
            guard case .array(let elements) = value, count.contains(elements.count) else {
                throw fail("an array of \(count.lowerBound) to \(count.upperBound) objects")
            }
            for element in elements {
                guard case .object(let object) = element else { throw fail("an array of objects") }
                try check(object, properties: items)
            }
        }
    }
}

/// Arguments that passed `AIToolSchema.validate`, so the typed accessors never see a wrong type.
struct AIArguments: Sendable {
    private let members: [String: AIJSONValue]

    init(_ members: [String: AIJSONValue]) { self.members = members }

    func has(_ name: String) -> Bool { members[name] != nil }

    func string(_ name: String) -> String? { members[name]?.stringValue }

    func integer(_ name: String) -> Int? { members[name]?.exactIntegralValue.map { Int($0) } }

    func bool(_ name: String) -> Bool? { members[name]?.boolValue }

    func uuid(_ name: String) -> UUID? { members[name]?.stringValue.flatMap { UUID(uuidString: $0) } }

    func objects(_ name: String) -> [AIArguments] {
        (members[name]?.arrayValue ?? []).compactMap { $0.objectValue.map(AIArguments.init) }
    }
}

enum AIArgumentRules {
    static let maxCommandBytes = 64 * 1024
    static let maxPathBytes = 4096

    static func hasControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    static func hasWhitespace(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isWhitespace }
    }

    /// A description of what is wrong with `text`, or nil when it is acceptable.
    static func problem(with text: String, kind: AIStringKind) -> String? {
        let bytes = text.utf8.count
        switch kind {
        case .text(let max):
            if bytes > max { return "at most \(max) bytes" }
            if hasControlCharacter(text) { return "text without control characters" }
        case .name(let max):
            if bytes > max { return "at most \(max) bytes" }
            if hasControlCharacter(text) || text.allSatisfy(\.isWhitespace) {
                return "non-blank text without control characters"
            }
        case .hostname:
            if text.isEmpty { return "not empty" }
            return hostProblem(text)
        case .optionalHostname:
            if text.isEmpty { return nil }
            return hostProblem(text)
        case .username:
            if bytes > 255 { return "at most 255 bytes" }
            if hasControlCharacter(text) { return "text without control characters" }
            if text.hasPrefix("-") { return "not starting with '-'" }
        case .command:
            if text.isEmpty { return "not empty" }
            if bytes > maxCommandBytes { return "at most \(maxCommandBytes) bytes" }
            if text.unicodeScalars.contains("\0") { return "free of NUL characters" }
        case .remotePath:
            if bytes > maxPathBytes { return "at most \(maxPathBytes) bytes" }
            if !text.hasPrefix("/"), AIRemotePath.drivePath(text) == nil { return "an absolute path" }
            if hasControlCharacter(text) { return "a path without control characters" }
        case .localPath:
            if bytes > maxPathBytes { return "at most \(maxPathBytes) bytes" }
            if !text.hasPrefix("/") { return "an absolute path" }
            if hasControlCharacter(text) { return "a path without control characters" }
        case .content(let max):
            if bytes > max { return "at most \(max) bytes" }
        }
        return nil
    }

    private static func hostProblem(_ text: String) -> String? {
        if text.utf8.count > 255 { return "at most 255 bytes" }
        if hasControlCharacter(text) || hasWhitespace(text) {
            return "free of whitespace and control characters"
        }
        if text.hasPrefix("-") { return "not starting with '-'" }
        return nil
    }
}

/// Remote paths as SFTP takes them.
enum AIRemotePath {
    /// `C:\Users\a` or `C:/Users/a` in the form OpenSSH for Windows uses over SFTP,
    /// `/C:/Users/a`. Nil for any other text.
    static func drivePath(_ text: String) -> String? {
        let scalars = Array(text.unicodeScalars.prefix(3))
        guard scalars.count == 3, scalars[0].isASCII, scalars[0].properties.isAlphabetic, scalars[1] == ":",
              scalars[2] == "\\" || scalars[2] == "/" else { return nil }
        return "/" + text.replacingOccurrences(of: "\\", with: "/")
    }

    /// A drive path in SFTP form; any other path unchanged.
    static func normalized(_ text: String) -> String {
        drivePath(text) ?? text
    }
}
