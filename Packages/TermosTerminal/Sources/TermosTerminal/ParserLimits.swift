import AppKit
import SwiftTerm

enum ParserLimits {
    static let oscBytes = 64 << 10
    static let maximumHistory = 1024
    static let sharedHistory = 4096

    static func options(history: Int) -> TerminalOptions {
        var options = TerminalOptions()
        options.cols = 80
        options.rows = 24
        options.scrollback = min(max(0, history), maximumHistory)
        options.maximumOscBytes = oscBytes
        options.enableSixelReported = false
        options.kittyClipboardPolicy = []
        options.kittyGraphics.storageLimitBytesPerScreen = 0
        options.kittyGraphics.maximumImageBytes = 0
        options.inlineImages.maximumDecodedBytes = 0
        options.inlineImages.maximumPixelDimension = 0
        return options
    }
}

/// SwiftTerm 1.99.6 has no Sixel decoder switch and buffers entire APC
/// commands. Route DCS and APC to the VT ignored string state before parse.
/// Only the session's serial feed pump calls this filter.
final class GraphicsFilter: @unchecked Sendable {
    private var escape = false
    private var continuations = 0

    func filter(_ data: Data) -> [UInt8] {
        var bytes = Array(data)
        if !escape && continuations == 0 && !bytes.contains(27)
            && !bytes.contains(0x90) && !bytes.contains(0x9f)
            && (bytes.last ?? 0) < 128 { return bytes }
        for index in bytes.indices {
            let byte = bytes[index]
            if continuations > 0 && (0x80...0xbf).contains(byte) {
                continuations -= 1
                continue
            }
            continuations = 0
            switch byte {
            case 0x1b:
                escape = true
                continue
            case 0x00...0x17, 0x19, 0x1c...0x1f, 0x7f:
                continue
            case 0x50, 0x5f:
                if escape { bytes[index] = 0x58 }
            case 0x90, 0x9f:
                bytes[index] = 0x98
            case 0xc2...0xdf: continuations = 1
            case 0xe0...0xef: continuations = 2
            case 0xf0...0xf4: continuations = 3
            default: break
            }
            escape = false
        }
        return bytes
    }
}

@MainActor final class HistoryBudget {
    static let shared = HistoryBudget()
    private let sessions = NSHashTable<TerminalSession>.weakObjects()

    func update(_ session: TerminalSession, removing: Bool = false) {
        if removing { sessions.remove(session) } else { sessions.add(session) }
        let active = sessions.allObjects
        let share = ParserLimits.sharedHistory / max(active.count, 1)
        for item in active {
            item.applyHistoryShare(share)
        }
    }
}
