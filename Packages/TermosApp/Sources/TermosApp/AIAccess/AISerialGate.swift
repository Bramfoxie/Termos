import Foundation

/// Runs one agent command at a time per session, in call order.
@MainActor
final class AISerialGate {
    private var busy = false
    private var waiters: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []

    var waitingCount: Int { waiters.count }

    /// Waits for the gate. Returns false, without holding it, when the task is cancelled while
    /// it waits; only a caller that got true may call `release`.
    func acquire() async -> Bool {
        guard busy else {
            busy = true
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { turn in
                // A task cancelled before this point has already run onCancel, which found nothing.
                if Task.isCancelled { turn.resume(returning: false) } else { waiters.append((id, turn)) }
            }
        } onCancel: {
            Task { @MainActor in self.leave(id) }
        }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().turn.resume(returning: true) }
    }

    private func leave(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).turn.resume(returning: false)
    }
}
