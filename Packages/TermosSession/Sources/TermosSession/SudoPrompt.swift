import Foundation

/// Recognizes the line sudo prints when it asks for a password.
///
/// Classic sudo prints `[sudo] password for NAME:` with the words around `[sudo]` translated
/// to the language of the server, and sudo-rs prints `[sudo: authenticate] Password:`. Every
/// other password prompt, such as ssh, su, doas or a login, is left alone.
public enum SudoPrompt {
    private static let colons: Set<Character> = [":", "\u{FF1A}"]
    private static let paneBorders: Set<Character> = ["\u{2502}", "\u{2503}", "|"]

    /// `text` is the cursor line up to the cursor. It matches when it is exactly a sudo
    /// prompt, possibly after the border of a tmux or screen pane to its left.
    public static func matches(_ text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespaces)
        guard let last = line.last, colons.contains(last), line.count > 1,
            !line.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        return isPrompt(line) || paneBorders.contains(where: { border in
            line.lastIndex(of: border).map { isPrompt(line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) } ?? false
        })
    }

    private static func isPrompt<S: StringProtocol>(_ line: S) -> Bool {
        if line.hasPrefix("[sudo] ") {
            let rest = line.dropFirst("[sudo] ".count).dropLast()
            return !rest.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if line.hasPrefix("[sudo: "), let close = line.range(of: "] ", options: .backwards) {
            let rest = line[close.upperBound...].dropLast()
            return rest.trimmingCharacters(in: .whitespaces) == "Password"
        }
        return false
    }
}
