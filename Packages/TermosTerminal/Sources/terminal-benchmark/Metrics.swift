import CoreVideo
import Darwin
import Foundation

/// Resident bytes of this process.
func residentBytes() -> UInt64 {
    var info = task_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return UInt64(info.resident_size)
}

/// CPU seconds consumed by the calling thread.
func callingThreadCpuSeconds() -> Double {
    let thread = mach_thread_self()
    defer { mach_port_deallocate(mach_task_self_, thread) }
    var info = thread_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
    let sys = Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
    return user + sys
}

/// Main thread CPU sampler. Create on the main thread.
final class MainThreadCpu {
    private let thread: thread_t

    init() {
        thread = mach_thread_self()
    }

    deinit {
        mach_port_deallocate(mach_task_self_, thread)
    }

    func cpuSeconds() -> Double {
        var info = thread_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
        let sys = Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        return user + sys
    }
}

/// Counts presented frames through SwiftTerm's diagnostics hook.
final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stamps: [UInt64] = []

    func reset() {
        lock.withLock { stamps.removeAll(keepingCapacity: true) }
    }

    func record() {
        lock.withLock {
            if stamps.count < 500_000 {
                stamps.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
            }
        }
    }

    func stats() -> (count: Int, worstGapMs: Double) {
        lock.withLock {
            guard stamps.count >= 2 else { return (stamps.count, 0) }
            var worst: UInt64 = 0
            for i in 1..<stamps.count {
                worst = max(worst, stamps[i] &- stamps[i - 1])
            }
            return (stamps.count, Double(worst) / 1_000_000)
        }
    }
}

/// Samples peak RSS on a background loop.
final class PeakRss: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var stop = false

    func start() {
        lock.withLock {
            stop = false
            peak = residentBytes()
        }
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            while !self.lock.withLock({ self.stop }) {
                let rss = residentBytes()
                self.lock.withLock {
                    if rss > self.peak { self.peak = rss }
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    func finish(includeProcessPeak: Bool = false) -> Double {
        lock.withLock { stop = true }
        var usage = rusage()
        if includeProcessPeak { getrusage(RUSAGE_SELF, &usage) }
        return Double(max(lock.withLock { peak }, residentBytes(), UInt64(usage.ru_maxrss))) / 1_048_576
    }
}
