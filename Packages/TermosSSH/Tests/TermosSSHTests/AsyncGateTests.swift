import Foundation
import Testing

@testable import TermosSSH

struct AsyncGateTests {
  @Test func waitersRunInArrivalOrderAndCancelledOnesLeave() async throws {
    let gate = AsyncGate(capacity: 1)
    try await gate.acquire()
    let order = LockedBox<[Int]>([])
    var waiters: [Task<Void, Error>] = []
    for index in 0..<4 {
      waiters.append(Task {
        try await gate.acquire()
        order.set(order.get() + [index])
        gate.release()
      })
      let deadline = ContinuousClock.now + .seconds(5)
      while gate.waitingCount <= index, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      try #require(gate.waitingCount == index + 1)
    }
    waiters[1].cancel()
    await #expect(throws: CancellationError.self) { try await waiters[1].value }
    gate.release()
    for index in [0, 2, 3] { try await waiters[index].value }
    #expect(order.get() == [0, 2, 3])
    try await gate.acquire()
    gate.release()
  }

  @Test func cancelledTaskDoesNotTakeSlot() async throws {
    let gate = AsyncGate(capacity: 1)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await gate.acquire()
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    try await gate.acquire()
    gate.release()
  }
}
