import Foundation
import Observation
import Synchronization
import TermosAI

/// Why a transfer stops between two pieces of its data.
enum AITransferStop: Error {
    case stale
    case failed(AIServiceFailure)
}

/// The main actor's answer to whether a transfer may go on, readable from anywhere. A change to
/// anything the answer was read from withdraws it before the new value is set, so the next piece
/// asks the main actor again. The condition must read only observable state.
final class AITransferPermit: Sendable {
    private let granted = Mutex(false)
    private let condition: @MainActor @Sendable () -> Bool

    init(_ condition: @escaping @MainActor @Sendable () -> Bool) {
        self.condition = condition
    }

    func check() async throws {
        try Task.checkCancellation()
        if granted.withLock({ $0 }) { return }
        guard await renew() else { throw AITransferStop.stale }
    }

    @MainActor private func renew() -> Bool {
        let holds = withObservationTracking {
            condition()
        } onChange: { [weak self] in
            self?.granted.withLock { $0 = false }
        }
        granted.withLock { $0 = holds }
        return holds
    }
}

/// Reads the source in large pieces and hands them out in the sizes asked for.
actor AIReadAhead {
    static let pieceSize = 1 << 20

    private let source: any AIByteSource
    private var buffer = Data()

    init(_ source: any AIByteSource) {
        self.source = source
    }

    func read(maxLength: Int) async throws -> Data {
        if buffer.isEmpty {
            let source = source
            do throws(AIServiceFailure) {
                buffer = try await source.read(maxLength: Self.pieceSize)
            } catch {
                throw AITransferStop.failed(error)
            }
        }
        let piece = Data(buffer.prefix(maxLength))
        buffer = buffer.dropFirst(piece.count)
        return piece
    }
}

/// Collects small pieces into large writes. `flush` writes what is left.
actor AIWriteBehind {
    private let sink: any AIByteSink
    private var buffer = Data()

    init(_ sink: any AIByteSink) {
        self.sink = sink
    }

    func write(_ chunk: Data) async throws {
        buffer.append(chunk)
        if buffer.count >= AIReadAhead.pieceSize { try await flush() }
    }

    func flush() async throws {
        guard !buffer.isEmpty else { return }
        let piece = buffer
        buffer = Data()
        do throws(AIServiceFailure) {
            try await sink.write(piece)
        } catch {
            throw AITransferStop.failed(error)
        }
    }
}
