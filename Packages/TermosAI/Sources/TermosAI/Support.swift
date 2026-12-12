import Foundation

enum AIValidation {
    static let defaultSSHPort = 22

    static func containsControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 && $0.value != 0x09 && $0.value != 0x0A && $0.value != 0x0D }
    }

    static func hostname(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsControlCharacters(trimmed) else { return nil }
        return trimmed
    }

    static func port(_ value: Int) -> Int? {
        (1...65535).contains(value) ? value : nil
    }

    static func username(_ text: String) -> String? {
        containsControlCharacters(text) ? nil : text
    }

    static func remotePath(_ text: String) -> String? {
        guard !text.isEmpty, !containsControlCharacters(text) else { return nil }
        return text
    }
}

enum AIJSON {
    static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, !isBoolean(number) { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, isBoolean(number) else { return nil }
        return number.boolValue
    }

    static func string(_ dict: [String: Any], _ key: String) -> String? {
        dict[key] as? String
    }

    static func int(_ dict: [String: Any], _ key: String) -> Int? {
        int(dict[key])
    }

    static func bool(_ dict: [String: Any], _ key: String) -> Bool? {
        bool(dict[key])
    }

    static func uuid(_ dict: [String: Any], _ key: String) -> UUID? {
        guard let text = dict[key] as? String, !text.isEmpty else { return nil }
        return UUID(uuidString: text)
    }

    static func encode(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                  withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return "\(value)"
        }
        return text
    }

    static func schemaObject(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    static func str(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    static func int(_ description: String) -> [String: Any] {
        ["type": "integer", "description": description]
    }

    static func bool(_ description: String) -> [String: Any] {
        ["type": "boolean", "description": description]
    }
}
