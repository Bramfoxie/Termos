import Foundation
import TermosAI
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Agent transfer data", .removesDefaultsSuites, .serialized)
struct AITransferStreamTests {
    private struct Bytes: AIByteSource {
        actor Store {
            var rest: Data
            private(set) var requests: [Int] = []
            init(_ data: Data) { rest = data }
            func take(_ count: Int) -> Data {
                requests.append(count)
                let piece = Data(rest.prefix(count))
                rest = rest.dropFirst(piece.count)
                return piece
            }
        }
        let store: Store
        func read(maxLength: Int) async throws(AIServiceFailure) -> Data { await store.take(maxLength) }
    }

    enum Change: CaseIterable {
        case takenOver, stopped, hostEdited, connectionLost
    }

    @Test(arguments: Change.allCases)
    func aPermitIsWithdrawnByEveryChangeThatStopsATransfer(_ change: Change) async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .neverConfirm)
        let id = try await rig.connect(host)
        // A first call gives the session the authority its transfers are checked against.
        #expect(try await rig.run(id, "true").isError == false)
        let registry = rig.center.sessions
        let watch = try #require(registry.session(id))
        let revision = watch.authorityRevision
        let permit = AITransferPermit { registry.isCurrent(watch, revision: revision) }
        try await permit.check()
        try await permit.check()
        switch change {
        case .takenOver: registry.takeOver(id)
        case .stopped: registry.stop(id)
        case .hostEdited:
            try await rig.edit(host) { $0.aiConfirmation = .alwaysConfirm }
            #expect(await eventually { !registry.isCurrent(watch, revision: revision) })
        case .connectionLost:
            rig.transport.connections.get().last?.drop()
            #expect(await eventually { watch.hasEnded })
        }
        await #expect(throws: AITransferStop.self) { try await permit.check() }
        await rig.stop()
    }

    @Test func theSourceIsReadInLargePiecesAndHandedOutInSmallOnes() async throws {
        let content = Data((0..<(AIReadAhead.pieceSize + 100_000)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let store = Bytes.Store(content)
        let pieces = AIReadAhead(Bytes(store: store))
        var received = Data()
        while true {
            let piece = try await pieces.read(maxLength: 32 * 1024)
            if piece.isEmpty { break }
            #expect(piece.count <= 32 * 1024 && piece.startIndex == 0)
            received.append(piece)
        }
        #expect(received == content)
        #expect(await store.requests == Array(repeating: AIReadAhead.pieceSize, count: 3))
    }
}
