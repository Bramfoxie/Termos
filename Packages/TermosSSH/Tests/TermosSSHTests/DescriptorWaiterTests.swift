@testable import TermosSSH
import Foundation
import Testing

@Suite struct DescriptorWaiterTests {
    /// Task.cancel holds the task's status lock while it runs cancellation
    /// handlers, and resuming the task's continuation waits for that lock.
    /// A waiter that resumed while holding its own lock deadlocked against a
    /// handler that needs the same lock.
    @Test func finishDuringCancellationHandlerReturns() throws {
        var fds: [Int32] = [-1, -1]
        #expect(pipe(&fds) == 0)
        defer {
            close(fds[0])
            close(fds[1])
        }
        _ = fcntl(fds[0], F_SETFL, O_NONBLOCK)
        let waiter = DescriptorWaiter(.read)
        let armed = DispatchSemaphore(value: 0)
        let inHandler = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let reader = Task { [fd = fds[0]] in
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    waiter.start(fd: fd, continuation: continuation)
                    armed.signal()
                }
            } onCancel: {
                inHandler.signal()
                usleep(200_000)
                waiter.finish(.failure(CancellationError()))
            }
        }
        #expect(armed.wait(timeout: .now() + 5) == .success)
        Thread.detachNewThread {
            reader.cancel()
            cancelled.signal()
        }
        Thread.detachNewThread {
            inHandler.wait()
            waiter.finish(.success(()))
            finished.signal()
        }
        #expect(cancelled.wait(timeout: .now() + 5) == .success)
        #expect(finished.wait(timeout: .now() + 5) == .success)
    }
}
