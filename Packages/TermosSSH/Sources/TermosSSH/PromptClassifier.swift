import Foundation

enum ClassifiedPrompt: Sendable, Equatable {
    case hostKeyConfirm(keyType: String, fingerprint: String, changed: Bool)
    case passphrase(description: String)
    case password(user: String, host: String)
    case keyboardInteractive
    case unknown
}

enum SSHPromptClassifier {
    static func classify(_ text: String) -> ClassifiedPrompt {
        if let confirm = classifyHostKeyConfirm(text) {
            return confirm
        }
        if let description = classifyPassphrase(text) {
            return .passphrase(description: description)
        }
        if let credentials = classifyPassword(text) {
            return .password(user: credentials.user, host: credentials.host)
        }
        if isKeyboardInteractive(text) {
            return .keyboardInteractive
        }
        return .unknown
    }

    static func classifyHostKeyConfirm(_ text: String) -> ClassifiedPrompt? {
        guard text.contains("Are you sure you want to continue connecting") else {
            return nil
        }
        if text.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            guard
                let match = changedKeyPattern.firstMatch(
                    in: text,
                    range: NSRange(text.startIndex..., in: text))
            else {
                return .hostKeyConfirm(keyType: "", fingerprint: "", changed: true)
            }
            return .hostKeyConfirm(
                keyType: group(match, 1, in: text),
                fingerprint: group(match, 2, in: text),
                changed: true)
        }
        guard text.contains("can't be established") || text.contains("key fingerprint is") else {
            return nil
        }
        guard
            let match = unknownKeyPattern.firstMatch(
                in: text,
                range: NSRange(text.startIndex..., in: text))
        else {
            return nil
        }
        return .hostKeyConfirm(
            keyType: group(match, 1, in: text),
            fingerprint: group(match, 2, in: text),
            changed: false)
    }

    static func classifyPassphrase(_ text: String) -> String? {
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("Enter passphrase for ") else { continue }
            let rest = trimmed.dropFirst("Enter passphrase for ".count)
            if rest == "(stdin):" || rest == "(stdin)" {
                return "(stdin)"
            }
            if rest.hasPrefix("key '") {
                let afterQuote = rest.dropFirst("key '".count)
                if let end = afterQuote.firstIndex(of: "'") {
                    return String(afterQuote[..<end])
                }
                return String(afterQuote).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    static func classifyPassword(_ text: String) -> (user: String, host: String)? {
        guard let line = lastContentLine(text) else { return nil }
        guard
            let match = passwordPattern.firstMatch(
                in: line,
                range: NSRange(line.startIndex..., in: line))
        else {
            return nil
        }
        return (group(match, 1, in: line), group(match, 2, in: line))
    }

    static func isKeyboardInteractive(_ text: String) -> Bool {
        guard let line = lastContentLine(text) else { return false }
        guard line.hasSuffix(":") else { return false }
        let lower = line.lowercased()
        return keyboardWords.contains { lower.contains($0) }
    }

    private static func lastContentLine(_ text: String) -> String? {
        for line in text.components(separatedBy: "\n").reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static func group(_ match: NSTextCheckingResult, _ index: Int, in text: String) -> String {
        let range = match.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else {
            return ""
        }
        return String(text[swiftRange])
    }

    private static let keyboardWords = [
        "password", "passcode", "pass phrase", "verification", "otp", "token", "pin",
    ]

    private static let unknownKeyPattern = try! NSRegularExpression(
        pattern: "([A-Za-z0-9][A-Za-z0-9_\\-]*) key fingerprint is:? +((?:SHA256|MD5):[^\\s.,;]+)"
    )
    private static let changedKeyPattern = try! NSRegularExpression(
        pattern:
            "fingerprint for the (\\S+) key sent by the remote host is\\s+((?:SHA256|MD5):[^\\s.,;]+)"
    )
    private static let passwordPattern = try! NSRegularExpression(
        pattern: "^(\\S+)@(\\S+)'s password:$"
    )
}
