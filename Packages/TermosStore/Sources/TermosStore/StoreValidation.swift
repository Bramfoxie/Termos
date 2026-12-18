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
        if trimmed.contains(":") || trimmed.hasPrefix("[") || trimmed.hasSuffix("]") {
            return try canonicalIPv6(trimmed, as: StoreError.invalidHostname)
        } else if trimmed.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard isIPv4(trimmed) else { throw StoreError.invalidHostname }
            return trimmed
        } else {
            return try canonicalDNS(trimmed, as: StoreError.invalidHostname)
        }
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
        if trimmed.contains(":") || trimmed.hasPrefix("[") || trimmed.hasSuffix("]") {
            return try canonicalIPv6(trimmed, as: StoreError.invalidBindAddress)
        } else if trimmed.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard isIPv4(trimmed) else { throw StoreError.invalidBindAddress }
            return trimmed
        } else {
            return try canonicalDNS(trimmed, as: StoreError.invalidBindAddress)
        }
    }

    /// An SF Symbol name or an OS glyph identifier such as `os:ubuntu`.
    public static func symbol(_ value: String?) throws -> String? {
        guard let value else { return nil }
        guard isShortIdentifier(value, allowing: ".-_:") else { throw StoreError.invalidSymbol }
        return value
    }

    public static func paletteID(_ value: String?) throws -> String? {
        guard let value else { return nil }
        guard isShortIdentifier(value, allowing: ".-_") else { throw StoreError.invalidPalette }
        return value
    }

    private static func isShortIdentifier(_ value: String, allowing extra: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar) || extra.unicodeScalars.contains(scalar))
        }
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
        if kind == .remote && rule.listenPort == 0 {
            normalized.listenPort = 0
        } else {
            normalized.listenPort = try port(rule.listenPort)
        }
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
        guard first.listenPort == second.listenPort, first.listenPort != 0 else { return false }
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
        var jumps: [UUID: UUID] = [:]
        for link in links where jumps[link.id] == nil { jumps[link.id] = link.jumpHostID }
        jumps[hostID] = jumpHostID
        guard cyclicJumpChains(from: [hostID], in: jumps).isEmpty else { throw StoreError.jumpHostCycle }
        return jumpHostID
    }

    /// The hosts on the chains from `starts` that loop or lead into a loop. `jumpHosts`
    /// maps a host to the host it jumps through.
    public static func cyclicJumpChains(
        from starts: some Sequence<UUID>, in jumpHosts: [UUID: UUID]
    ) -> Set<UUID> {
        var checked = Set<UUID>()
        var cyclic = Set<UUID>()
        for start in starts where !checked.contains(start) {
            var chain = Set<UUID>()
            var next: UUID? = start
            while let current = next {
                if cyclic.contains(current) || chain.contains(current) {
                    cyclic.formUnion(chain)
                    break
                }
                if checked.contains(current) { break }
                chain.insert(current)
                next = jumpHosts[current]
            }
            checked.formUnion(chain)
        }
        return cyclic
    }

    public static func privateKeyText(_ text: String) throws {
        guard text.utf8.count <= maxKeyBytes else { throw StoreError.keyTooLarge }
        guard !text.utf8.contains(0), text.contains("PRIVATE KEY"),
              text.components(separatedBy: "-----BEGIN ").count == 2,
              text.components(separatedBy: "-----END ").count == 2 else {
            throw StoreError.notPrivateKey
        }
    }

    public static func identitySecrets(
        kind: IdentityKind, secretKind: IdentityKind?, hasPassphrase: Bool, allowMissingKey: Bool = false
    ) throws {
        if let secretKind, secretKind != kind || kind == .agent { throw StoreError.secretNotAllowed }
        if hasPassphrase, secretKind != .key { throw StoreError.passphraseNotAllowed }
        if kind == .key, secretKind == nil, !allowMissingKey { throw StoreError.secretRequired }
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
                if part.count > 1, part.hasPrefix("0") { return false }
            }
            return true
        }
        return false
    }

    static func canonicalIPv6(_ string: String, as error: StoreError) throws -> String {
        var literal = string
        if literal.hasPrefix("[") || literal.hasSuffix("]") {
            guard literal.hasPrefix("["),
                  literal.hasSuffix("]"),
                  literal.count > 2 else {
                throw error
            }
            literal = String(literal.dropFirst().dropLast())
            guard !literal.contains("[") && !literal.contains("]") else {
                throw error
            }
        }
        let parts = literal.split(separator: "%", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { throw error }
        var zone = ""
        if parts.count == 2 {
            guard isZoneID(parts[1]) else { throw error }
            zone = "%" + parts[1]
        }
        let address = String(parts[0])
        guard address.contains(":") else { throw error }
        var parsed = in6_addr()
        let valid = address.withCString { inet_pton(AF_INET6, $0, &parsed) } == 1
        guard valid else { throw error }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &parsed, &text, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            throw error
        }
        return String(cString: text) + zone
    }

    private static func isZoneID(_ zone: Substring) -> Bool {
        guard (1...16).contains(zone.count) else { return false }
        return zone.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" }
    }

    static func canonicalDNS(_ string: String, as error: StoreError) throws -> String {
        var name = string
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty else { throw error }
        var ascii: [String] = []
        ascii.reserveCapacity(4)
        for label in name.split(separator: ".", omittingEmptySubsequences: false) {
            let converted = try toASCII(String(label), as: error)
            guard !converted.isEmpty, converted.count <= 63,
                  converted.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
                  !converted.hasPrefix("-"), !converted.hasSuffix("-") else {
                throw error
            }
            ascii.append(converted)
        }
        let joined = ascii.joined(separator: ".")
        guard joined.count <= 253 else { throw error }
        return joined
    }

    private static func toASCII(_ label: String, as error: StoreError) throws -> String {
        guard label.unicodeScalars.prefix(64).count <= 63 else { throw error }
        let lower = label.lowercased()
        guard lower.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw error
        }
        if lower.allSatisfy(\.isASCII) { return lower }
        let encoded = "xn--" + punycodeEncode(Array(lower.unicodeScalars.map(\.value)))
        guard encoded.count <= 63 else { throw error }
        return encoded
    }

    static func punycodeEncode(_ input: [UInt32]) -> String {
        let base: UInt32 = 36
        let tmin: UInt32 = 1
        let tmax: UInt32 = 26
        var output = ""
        for scalar in input where scalar < 0x80 {
            output.append(Character(UnicodeScalar(scalar)!))
        }
        let initial = output.count
        var handled = initial
        if initial > 0 { output.append("-") }
        var code: UInt32 = 0x80
        var delta: UInt32 = 0
        var bias = 72
        while handled < input.count {
            var least = UInt32.max
            for scalar in input where scalar >= code {
                least = min(least, scalar)
            }
            delta += (least - code) * UInt32(handled + 1)
            code = least
            for scalar in input {
                if scalar < code {
                    delta += 1
                } else if scalar == code {
                    var quotient = delta
                    var threshold = base
                    while true {
                        let limit: UInt32
                        if threshold <= UInt32(bias) + tmin {
                            limit = tmin
                        } else if threshold >= UInt32(bias) + tmax {
                            limit = tmax
                        } else {
                            limit = threshold - UInt32(bias)
                        }
                        if quotient < limit { break }
                        output.append(punycodeDigit(limit + (quotient - limit) % (base - limit)))
                        quotient = (quotient - limit) / (base - limit)
                        threshold += base
                    }
                    output.append(punycodeDigit(quotient))
                    bias = punycodeAdapt(delta: delta, count: handled + 1, first: handled == initial)
                    delta = 0
                    handled += 1
                }
            }
            delta += 1
            code += 1
        }
        return output
    }

    private static func punycodeDigit(_ value: UInt32) -> Character {
        Character(UnicodeScalar(value + (value < 26 ? 97 : 22))!)
    }

    private static func punycodeAdapt(delta: UInt32, count: Int, first: Bool) -> Int {
        var delta = first ? delta / 700 : delta / 2
        delta += delta / UInt32(count)
        var threshold = 0
        while delta > 455 {
            delta /= 35
            threshold += 36
        }
        return threshold + Int((36 * delta) / (delta + 38))
    }
}
