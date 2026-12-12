import Dispatch

final class StoreSerialExecutor: SerialExecutor, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.termos.app.store")

    func enqueue(_ job: UnownedJob) {
        let executor = asUnownedSerialExecutor()
        queue.async {
            job.runSynchronously(on: executor)
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}

@globalActor
public final actor StoreActor: GlobalActor {
    public static let shared = StoreActor()

    private static let executor = StoreSerialExecutor()

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        Self.executor.asUnownedSerialExecutor()
    }
}
