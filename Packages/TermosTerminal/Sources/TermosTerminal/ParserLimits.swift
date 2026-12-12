import Foundation
import SwiftTerm

enum ParserLimits {
    static let oscBytes = 64 << 10
    static let maximumHistory = 100_000
    static let graphicsEnabled = false

    static func options(history: Int) -> TerminalOptions {
        var options = TerminalOptions()
        options.cols = 80
        options.rows = 24
        options.scrollback = min(max(0, history), maximumHistory)
        options.maximumOscBytes = oscBytes
        options.enableSixelReported = graphicsEnabled
        options.kittyClipboardPolicy = []
        if !graphicsEnabled {
            options.kittyGraphics.storageLimitBytesPerScreen = 0
            options.kittyGraphics.maximumImageBytes = 0
        }
        options.inlineImages.maximumDecodedBytes = 0
        options.inlineImages.maximumPixelDimension = 0
        return options
    }
}

/// SwiftTerm 1.99.6 selects the Sixel decoder independently of capability
/// reporting. Buffer bounded DCS requests until their handler is known.
final class GraphicsFilter: @unchecked Sendable {
    private enum State { case text, dcs, discard }

    private static let dcsBytes = 64 << 10
    private var state = State.text
    private var sequence: [UInt8] = []
    private var escape = false
    private var continuations = 0

    func filter(_ data: Data) -> [UInt8] {
        if state == .text && !escape && continuations == 0
            && data.allSatisfy({ $0 < 128 && $0 != 27 }) {
            return Array(data)
        }

        var output: [UInt8] = []
        output.reserveCapacity(data.count)
        for byte in data {
            if continuations > 0 && (0x80...0xbf).contains(byte) {
                continuations -= 1
                append(byte, to: &output)
                continue
            }
            continuations = 0
            if escape {
                escape = false
                switch byte {
                case 0x5c where state != .text:
                    finishDCS(in: &output)
                    continue
                case 0x00...0x17, 0x19, 0x1c...0x1f, 0x7f:
                    append(byte, to: &output)
                    escape = true
                    continue
                default:
                    resetSequence()
                    switch byte {
                    case 0x50:
                        output.append(contentsOf: [0x1b, 0x58, 0x1b, 0x5c])
                        state = .dcs
                        continue
                    case 0x5f:
                        output.append(contentsOf: [0x1b, 0x58, 0x1b, 0x5c])
                        state = .discard
                        continue
                    default:
                        output.append(0x1b)
                    }
                }
            }
            switch byte {
            case 0x1b:
                escape = true
            case 0x90:
                output.append(contentsOf: [0x98, 0x9c])
                resetSequence()
                state = .dcs
            case 0x9f:
                output.append(contentsOf: [0x98, 0x9c])
                resetSequence()
                state = .discard
            case 0x9c where state != .text:
                finishDCS(in: &output)
            case 0x18, 0x1a:
                if state == .text { output.append(byte) }
                resetSequence()
            default:
                switch byte {
                case 0xc2...0xdf: continuations = 1
                case 0xe0...0xef: continuations = 2
                case 0xf0...0xf4: continuations = 3
                default: break
                }
                append(byte, to: &output)
            }
        }
        return output
    }

    private func append(_ byte: UInt8, to output: inout [UInt8]) {
        switch state {
        case .text:
            output.append(byte)
        case .dcs:
            if sequence.count < Self.dcsBytes {
                sequence.append(byte)
            } else {
                resetSequence()
                state = .discard
            }
        case .discard:
            break
        }
    }

    private func finishDCS(in output: inout [UInt8]) {
        if state == .dcs {
            let header = sequence.drop(while: { (0x30...0x3b).contains($0) })
            if (header.starts(with: [0x24, 0x71]) || header.starts(with: [0x2b, 0x71]))
                && header.dropFirst(2).allSatisfy({ (0x20...0x7e).contains($0) }) {
                output.append(contentsOf: [0x1b, 0x50])
                output.append(contentsOf: sequence)
                output.append(contentsOf: [0x1b, 0x5c])
            }
        }
        resetSequence()
    }

    private func resetSequence() {
        sequence.removeAll(keepingCapacity: true)
        state = .text
    }
}
