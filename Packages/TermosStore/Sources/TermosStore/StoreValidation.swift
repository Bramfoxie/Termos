import Darwin
import Foundation

public enum StoreValidation {
    public static let defaultSSHPort = 22
    public static let maxKeyBytes = 64 * 1024

    @discardableResult
    public static func label(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StoreError.emptyLabel }
        guard !containsControlCharacters(trimmed) else { throw StoreError.emptyLabel }
        return trimmed
    }

    @discardableResult
    public static func hostname(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StoreError.invalidHostname }
        guard !containsControlCharacters(trimmed) else { throw StoreError.invalidHostname }
        if trimmed.contains(":") {
            guard isIPv6(trimmed) else { throw StoreError.invalidHostname }
        } else if trimmed.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard isIPv4(trimmed) else { throw StoreError.invalidHostname }
        } else {
            guard isDNSName(trimmed) else { throw StoreError.invalidHostname }
        }
        return trimmed
    }

    @discardableResult
    public static func port(_ value: Int) throws -> Int {
        guard (1...65535).contains(value) else { throw StoreError.invalidPort }
        return value
    }

    @discardableResult
    public static func username(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !containsControlCharacters(trimmed) else { throw StoreError.invalidUsername }
        return trimmed
    }

    @discardableResult
    public static func bindAddress(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StoreError.invalidBindAddress }
        guard !containsControlCharacters(trimmed) else { throw StoreError.invalidBindAddress }
        if trimmed.contains(":") {
            guard isIPv6(trimmed) else { throw StoreError.invalidBindAddress }
        } else if trimmed.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard isIPv4(trimmed) else { throw StoreError.invalidBindAddress }
        } else {
            guard isDNSName(trimmed) else { throw StoreError.invalidBindAddress }
        }
        return trimmed
    }

    public static func tint(_ value: Int?) throws -> Int? {
        guard let value else { return nil }
        guard (0..<8).contains(value) else { throw StoreError.invalidTint }
        return value
    }

    public static func palette(_ value: Int?) throws -> Int? {
        guard let value else { return nil }
        guard value >= 0 else { throw StoreError.invalidPalette }
        return value
    }

    public static func fontSize(_ value: Double?) throws -> Double? {
        guard let value else { return nil }
        guard value.isFinite, value > 0, value <= 256 else { throw StoreError.invalidFontSize }
        return value
    }

    public static func fontFamily(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StoreError.invalidFontSize }
        return trimmed
    }

    public static func rules(_ rules: [ForwardRule], kind: ForwardKind) throws -> [ForwardRule] {
        guard !rules.isEmpty else { throw StoreError.incompleteRule }
        let normalized = try rules.map { try rule($0, kind: kind) }
        for index in normalized.indices {
            for other in normalized[..<index] where conflicts(normalized[index], other) {
                throw StoreError.duplicateListenPort
            }
        }
        return normalized
    }

    @discardableResult
    public static func rule(_ rule: ForwardRule, kind: ForwardKind) throws -> ForwardRule {
        var normalized = rule
        normalized.listenPort = try port(rule.listenPort)
        normalized.bindAddress = try bindAddress(rule.bindAddress)
        switch kind {
        case .local, .remote:
            guard let host = rule.destinationHost,
                  !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let destPort = rule.destinationPort else {
                throw StoreError.incompleteRule
            }
            normalized.destinationHost = try hostname(host)
            normalized.destinationPort = try port(destPort)
        case .dynamic:
            guard rule.destinationHost == nil, rule.destinationPort == nil else {
                throw StoreError.incompleteRule
            }
            normalized.destinationHost = nil
            normalized.destinationPort = nil
        }
        return normalized
    }

    private static func conflicts(_ first: ForwardRule, _ second: ForwardRule) -> Bool {
        guard first.listenPort == second.listenPort else { return false }
        if first.bindAddress == second.bindAddress { return true }
        return isWildcardBind(first.bindAddress) || isWildcardBind(second.bindAddress)
    }

    private static func isWildcardBind(_ bindAddress: String) -> Bool {
        bindAddress == "0.0.0.0" || bindAddress == "::"
    }

    public static func jumpHost(
        hostID: UUID,
        jumpHostID: UUID?,
        links: [(id: UUID, jumpHostID: UUID?)]
    ) throws -> UUID? {
        guard let jumpHostID else { return nil }
        guard jumpHostID != hostID else { throw StoreError.jumpHostCycle }
        var next = links.first(where: { $0.id == jumpHostID })?.jumpHostID
        while let current = next {
            guard current != hostID else { throw StoreError.jumpHostCycle }
            next = links.first(where: { $0.id == current })?.jumpHostID
        }
        return jumpHostID
    }

    public static func containsControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
                || CharacterSet.newlines.contains(scalar)
        }
    }

    static func isIPv4(_ string: String) -> Bool {
        if string.allSatisfy({ $0.isNumber || $0 == "." }) {
            let parts = string.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4 else { return false }
            for part in parts {
                guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber),
                      let value = Int(part), value <= 255 else { return false }
            }
            return true
        }
        return false
    }

    static func isIPv6(_ string: String) -> Bool {
        let address = string.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard address.count <= 2 else { return false }
        if address.count == 2 {
            guard !address[1].isEmpty, !containsControlCharacters(String(address[1])) else { return false }
        }
        let literal = String(address[0])
        guard literal.contains(":") else { return false }
        var addr = in6_addr()
        return literal.withCString { inet_pton(AF_INET6, $0, &addr) } == 1
    }

    static func isDNSName(_ string: String) -> Bool {
        var name = string
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.count <= 253 else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(isDNSLabel)
    }

    private static func isDNSLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty, label.count <= 63 else { return false }
        guard label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return false }
        guard let first = label.first, let last = label.last,
              first != "-", last != "-" else { return false }
        return true
    }
}
