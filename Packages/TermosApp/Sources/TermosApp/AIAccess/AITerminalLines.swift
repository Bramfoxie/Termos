import Foundation

/// The lines the app writes into a watch terminal around the output of the agent's commands.
enum AITerminalLines {
    static let failureText = "-- disconnected --"

    static func promptLine(_ command: String) -> Data {
        let clean = String(String.UnicodeScalarView(command.unicodeScalars.map { $0.value < 0x20 && $0 != "\n" ? "\u{FFFD}" : $0 }))
        return Data("\u{1B}[0m\u{1B}[35m$\u{1B}[0m \u{1B}[1m\(clean)\u{1B}[0m\n".utf8)
    }

    static func statusLine(_ status: Int) -> Data {
        Data("\u{1B}[31m\u{2717} \(status)\u{1B}[0m\n".utf8)
    }

    static func noticeLine(_ text: String) -> Data {
        Data("\u{1B}[36m\(text)\u{1B}[0m\n".utf8)
    }
}
