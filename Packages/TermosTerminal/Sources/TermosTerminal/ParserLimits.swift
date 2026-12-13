import Foundation
import SwiftTerm

enum ParserLimits {
    static let oscBytes = 64 << 10
    static let clipboardBytes = 1 << 20
    // Base64 length plus the opcode, both separators and the 12 selection characters.
    static let clipboardOSCBytes = (clipboardBytes + 2) / 3 * 4 + 16
    static let maximumHistory = 100_000
    static let graphicsEnabled = false

    static func options(history: Int) -> TerminalOptions {
        var options = TerminalOptions()
        options.cols = 80
        options.rows = 24
        options.scrollback = min(max(0, history), maximumHistory)
        options.maximumOscBytes = clipboardOSCBytes
        options.enableSixelReported = graphicsEnabled
        options.kittyClipboardPolicy = []
        if !graphicsEnabled {
            options.kittyGraphics.storageLimitBytesPerScreen = 0
            options.kittyGraphics.maximumImageBytes = 0
        }
        options.inlineImages.maximumDecodedBytes = 0
        options.inlineImages.maximumPixelDimension = 0
        // SwiftTerm 1.99.6 derives indexes 16 to 255 from the theme by default. Programs
        // that pick fixed indexes expect the xterm cube and gray ramp.
        options.ansi256PaletteStrategy = .xterm
        return options
    }
}

/// SwiftTerm 1.99.6 has a shared OSC limit and enables its Sixel decoder
/// independently of capability reporting. Only the serial feed pump uses this filter.
final class ControlStringFilter: @unchecked Sendable {
    private enum State { case text, dcs, osc, apc }

    private static let dcsBytes = 64 << 10
    private let graphicsEnabled: Bool
    private var state = State.text
    private var sequence: [UInt8] = []
    private var discarding = false
    private var oscStartedWithC1 = false
    private var oscHasCode = false
    private var oscLimit = ParserLimits.oscBytes
    private var escape = false
    private var continuations = 0

    init(graphicsEnabled: Bool = ParserLimits.graphicsEnabled) {
        self.graphicsEnabled = graphicsEnabled
    }

    func filter(_ data: Data) -> [UInt8] {
        if state == .text && !escape && continuations == 0
            && data.withUnsafeBytes(Self.isPlainASCII) {
            return data.withUnsafeBytes { Array($0) }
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
                    finishSequence(in: &output, terminator: 0x1b)
                    continue
                case 0x07 where state == .osc:
                    finishSequence(in: &output, terminator: byte)
                    continue
                case 0x18, 0x1a:
                    if state == .text { output.append(byte) }
                    resetSequence()
                    continue
                case 0x00...0x17, 0x19, 0x1c...0x1f, 0x7f:
                    append(byte, to: &output)
                    escape = true
                    continue
                default:
                    if state == .osc {
                        emitOSC(in: &output)
                    }
                    resetSequence()
                    switch byte {
                    case 0x50 where !graphicsEnabled:
                        output.append(contentsOf: [0x1b, 0x58, 0x1b, 0x5c])
                        state = .dcs
                        continue
                    case 0x5f where !graphicsEnabled:
                        output.append(contentsOf: [0x1b, 0x58, 0x1b, 0x5c])
                        state = .apc
                        continue
                    case 0x5d:
                        state = .osc
                        continue
                    default:
                        output.append(0x1b)
                    }
                }
            }
            switch byte {
            case 0x1b:
                escape = true
            case 0x90 where !graphicsEnabled:
                output.append(contentsOf: [0x1b, 0x58, 0x1b, 0x5c])
                resetSequence()
                state = .dcs
            case 0x9f where !graphicsEnabled:
                output.append(contentsOf: [0x1b, 0x58, 0x1b, 0x5c])
                resetSequence()
                state = .apc
            case 0x9d:
                resetSequence()
                state = .osc
                oscStartedWithC1 = true
            case 0x9c where state != .text:
                finishSequence(in: &output, terminator: byte)
            case 0x07 where state == .osc:
                finishSequence(in: &output, terminator: byte)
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

    private static func isPlainASCII(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let address = bytes.baseAddress else { return true }
        var offset = 0
        while offset + 8 <= bytes.count {
            let word = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            if word & 0x8080_8080_8080_8080 != 0 { return false }
            offset += 8
        }
        while offset < bytes.count {
            if bytes[offset] >= 128 { return false }
            offset += 1
        }
        return memchr(address, 27, bytes.count) == nil
    }

    private func append(_ byte: UInt8, to output: inout [UInt8]) {
        switch state {
        case .text:
            output.append(byte)
        case .dcs, .osc:
            if !discarding {
                let limit = state == .dcs ? Self.dcsBytes : oscLimit
                if sequence.count == limit {
                    discarding = true
                } else {
                    if state == .osc, !oscHasCode, byte == 0x3b {
                        oscHasCode = true
                        if sequence.drop(while: { $0 == 0x30 }).elementsEqual([0x35, 0x32]) {
                            oscLimit = ParserLimits.clipboardOSCBytes
                        }
                    }
                    sequence.append(byte)
                }
            }
        case .apc:
            break
        }
    }

    private func finishSequence(in output: inout [UInt8], terminator: UInt8) {
        defer { resetSequence() }
        guard !discarding else { return }
        switch state {
        case .dcs:
            let request = sequence.drop(while: { (0x30...0x3b).contains($0) })
            guard (request.starts(with: [0x24, 0x71]) || request.starts(with: [0x2b, 0x71])),
                  request.dropFirst(2).allSatisfy({ (0x20...0x7e).contains($0) }) else { return }
            output.append(contentsOf: [0x1b, 0x50])
            output.append(contentsOf: sequence)
            output.append(contentsOf: [0x1b, 0x5c])
        case .osc:
            emitOSC(in: &output)
            if terminator == 0x1b {
                output.append(contentsOf: [0x1b, 0x5c])
            } else {
                output.append(terminator)
            }
        case .text, .apc:
            break
        }
    }

    private func emitOSC(in output: inout [UInt8]) {
        guard !discarding else { return }
        if oscStartedWithC1 && oscLimit == ParserLimits.oscBytes {
            output.append(0x9d)
        } else {
            output.append(contentsOf: [0x1b, 0x5d])
        }
        output.append(contentsOf: sequence)
    }

    private func resetSequence() {
        sequence.removeAll(keepingCapacity: sequence.capacity <= ParserLimits.oscBytes)
        discarding = false
        oscStartedWithC1 = false
        oscHasCode = false
        oscLimit = ParserLimits.oscBytes
        state = .text
    }
}
