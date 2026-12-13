import Foundation
import Synchronization

/// Receives command output while the command runs. The package redacts and limits it here, so
/// an adapter never builds or returns an output string of its own.
public protocol AIOutputSink: Sendable {
    /// Raw output, standard output and standard error interleaved in arrival order.
    func write(_ chunk: Data)
}

final class AIOutputCollection: Sendable {
    private let limit: Int
    private let collector = Mutex<AIOutputCollector?>(nil)

    init(limit: Int) { self.limit = limit }

    func makeSink(for snapshot: AICredentialSnapshot) -> any AIOutputSink {
        let prepared = AIOutputCollector(limit: limit, secrets: snapshot.redactionValues)
        return collector.withLock {
            $0 = prepared
            return prepared
        }
    }

    func finish() -> AICollectedOutput? { collector.withLock { $0?.finish() } }
}

struct AICollectedOutput: Sendable, Equatable {
    var text: String
    var truncated: Bool
    var omittedBytes: Int
}

/// Redacts secrets across chunk boundaries and keeps at most `limit` bytes of UTF-8 text,
/// truncation marker included. Memory stays bounded by `limit` plus the longest secret.
final class AIOutputCollector: AIOutputSink, Sendable {
    static let marker = "\n[output truncated]"
    static let replacement = Array("[redacted]".utf8)
    static let minimumLimit = 64

    private struct State {
        var pending: [UInt8] = []
        var kept: [UInt8] = []
        var truncated = false
        var omitted = 0
    }

    private let state = Mutex(State())
    private let limit: Int
    private let secrets: [[UInt8]]
    private let longestSecret: Int

    init(limit: Int, secrets: [String]) {
        self.limit = max(limit, Self.minimumLimit)
        let unique = Set(secrets.filter { !$0.isEmpty }.map { Array($0.utf8) })
        self.secrets = unique.sorted { $0.count > $1.count }
        longestSecret = self.secrets.first?.count ?? 0
    }

    func write(_ chunk: Data) {
        state.withLock { state in
            var offset = chunk.startIndex
            while offset < chunk.endIndex, !state.truncated {
                let count = min(4096, chunk.endIndex - offset)
                state.pending.append(contentsOf: chunk[offset..<(offset + count)])
                offset += count
                process(&state, final: false)
            }
            state.omitted += chunk.endIndex - offset
        }
    }

    func finish() -> AICollectedOutput {
        state.withLock { state in
            if !state.truncated { process(&state, final: true) }
            var bytes = state.kept
            var truncated = state.truncated
            let marker = Array(Self.marker.utf8)
            let budget = truncated ? limit - marker.count : limit
            if bytes.count > budget { bytes = Array(bytes.prefix(budget)); truncated = true }
            var text = Self.decodeWholeScalars(bytes)
            if text.utf8.count > budget {
                text = Self.prefix(of: text, utf8Bytes: budget)
                truncated = true
            }
            if truncated && text.utf8.count > limit - marker.count {
                text = Self.prefix(of: text, utf8Bytes: limit - marker.count)
            }
            let total = state.kept.count + state.omitted
            let omitted = truncated ? max(0, total - text.utf8.count) : 0
            if truncated { text += Self.marker }
            return AICollectedOutput(text: text, truncated: truncated, omittedBytes: omitted)
        }
    }

    private func process(_ state: inout State, final: Bool) {
        var index = 0
        var plain: [UInt8] = []
        while index < state.pending.count {
            let rest = state.pending[index...]
            if !final, isProperPrefixOfSecret(rest) { break }
            if let length = matchLength(rest) {
                emit(&state, plain)
                plain.removeAll(keepingCapacity: true)
                emit(&state, Self.replacement)
                index += length
                if state.truncated { break }
                continue
            }
            plain.append(state.pending[index])
            index += 1
        }
        emit(&state, plain)
        if state.truncated {
            state.omitted += state.pending.count - index
            state.pending.removeAll(keepingCapacity: false)
        } else {
            state.pending = Array(state.pending[index...])
        }
    }

    private func emit(_ state: inout State, _ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        if state.truncated {
            state.omitted += bytes.count
            return
        }
        let room = limit - state.kept.count
        if bytes.count <= room {
            state.kept.append(contentsOf: bytes)
        } else {
            state.kept.append(contentsOf: bytes.prefix(room))
            state.omitted += bytes.count - room
            state.truncated = true
        }
    }

    private func matchLength(_ rest: ArraySlice<UInt8>) -> Int? {
        for secret in secrets where secret.count <= rest.count && rest.starts(with: secret) {
            return secret.count
        }
        return nil
    }

    private func isProperPrefixOfSecret(_ rest: ArraySlice<UInt8>) -> Bool {
        guard rest.count < longestSecret else { return false }
        return secrets.contains { $0.count > rest.count && $0.starts(with: rest) }
    }

    private static func decodeWholeScalars(_ bytes: [UInt8]) -> String {
        var end = bytes.count
        var start = end
        while start > 0, end - start < 4, bytes[start - 1] & 0xC0 == 0x80 { start -= 1 }
        if start > 0 {
            let lead = bytes[start - 1]
            let needed = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
            if lead >= 0xC0, end - (start - 1) < needed { end = start - 1 }
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    private static func prefix(of text: String, utf8Bytes: Int) -> String {
        var result = String.UnicodeScalarView()
        var used = 0
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            if used + size > utf8Bytes { break }
            result.append(scalar)
            used += size
        }
        return String(result)
    }
}
