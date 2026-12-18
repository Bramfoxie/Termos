import AppKit
import Foundation
import SwiftUI
import TermosTerminal
import TermosTerminalSupport

struct RunRecord: Codable {
    var workload: String
    var run: Int
    var cols: Int
    var rows: Int
    var bytes: UInt64
    var seconds: Double
    var mibPerSec: Double
    var mainBusyPct: Double
    var updates: Int
    var updatesPerSec: Double
    var worstUpdateGapMs: Double
    var draws: Int
    var drawsPerSec: Double
    var feedBatches: Int
    var feedBatchesPerSec: Double
    var feedWorstGapMs: Double
    var expectedBytes: UInt64? = nil
    var rssBeforeMB: Double = 0
    var rssAfterTeardownMB: Double = 0
    var peakRssMB: Double
    var note: String
}

struct LatencyRecord: Codable {
    var flooding: Bool
    var ms: Double?
    var note: String
}

struct BenchReport: Codable {
    var swiftTerm: String
    var usesMetal: Bool
    var renderer: String
    var machine: String
    var os: String
    var date: String
    var runs: [RunRecord]
    var latencies: [LatencyRecord]
    var hiddenParsed: Bool
    var hiddenFramesWhileHidden: Int
    var rssAfterMB: Double
    var ligatureFamilies: [String]
    var jetBrainsMonoNLPresent: Bool
    var tmuxPresent: Bool
}

@MainActor
final class Benchmark {
    let quick: Bool
    let outputPath: String
    var window: NSWindow!
    let updates = FrameCounter()
    let mainCpu = MainThreadCpu()
    var runs: [RunRecord] = []
    var latencies: [LatencyRecord] = []

    init(quick: Bool, outputPath: String) {
        self.quick = quick
        self.outputPath = outputPath
    }

    final class ByteMeter: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: UInt64 = 0
        private var first: UInt64 = 0
        private var last: UInt64 = 0
        private var stamps: [UInt64] = []

        func add(_ n: Int) {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            lock.withLock {
                if first == 0 { first = now }
                bytes += UInt64(n)
                last = now
                if stamps.count < 200_000 {
                    stamps.append(now)
                }
            }
        }

        func snapshot() -> (bytes: UInt64, first: UInt64, last: UInt64) {
            lock.withLock { (bytes, first, last) }
        }

        /// Feed cadence from read timestamps: batches per second and the
        /// worst gap between consecutive batches.
        func feedStats() -> (batches: Int, perSec: Double, worstGapMs: Double) {
            lock.withLock {
                guard stamps.count >= 2 else { return (stamps.count, 0, 0) }
                var worst: UInt64 = 0
                for i in 1..<stamps.count {
                    worst = max(worst, stamps[i] &- stamps[i - 1])
                }
                let span = Double(stamps.last! &- stamps.first!) / 1_000_000_000
                let perSec = span > 0 ? Double(stamps.count) / span : 0
                return (stamps.count, perSec, Double(worst) / 1_000_000)
            }
        }
    }

    final class CountingIO: TerminalIO {
        private let inner: LocalProcessIO
        private let meter: ByteMeter

        init(inner: LocalProcessIO, meter: ByteMeter) {
            self.inner = inner
            self.meter = meter
        }

        func read() async throws -> Data? {
            let chunk = try await inner.read()
            if let chunk { meter.add(chunk.count) }
            return chunk
        }

        func write(_ data: Data) async throws { try await inner.write(data) }
        func resize(cols: Int, rows: Int) { inner.resize(cols: cols, rows: rows) }
        func close() { inner.close() }
    }

    func makeSession(io: LocalProcessIO, meter: ByteMeter = ByteMeter()) -> TerminalSession {
        let session = TerminalSession(io: CountingIO(inner: io, meter: meter))
        let updates = updates
        session.onUpdate = {
            updates.record()
        }
        return session
    }

    func show(session: TerminalSession, width: CGFloat = 1500, height: CGFloat = 900) {
        let root = TermosTerminal.TerminalView(session: session)
            .frame(width: width, height: height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hosting.autoresizingMask = [.width, .height]
        if window == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
            win.title = "terminal-benchmark"
            window = win
        }
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        session.setViewVisible(true)
    }

    func runWorkload(
        executable: String, args: [String], workload: String, run: Int,
        timeout: TimeInterval, expected: UInt64? = nil
    ) async {
        let peak = PeakRss()
        peak.start()
        let before = residentBytes()
        var record = await measureWorkload(
            executable: executable, args: args, workload: workload, run: run, timeout: timeout, expected: expected)
        record.rssBeforeMB = Double(before) / 1_000_000
        record.rssAfterTeardownMB = Double(residentBytes()) / 1_000_000
        record.peakRssMB = peak.finish() * 1.048576
        runs.append(record)
        print("run workload=\(workload) run=\(run) bytes=\(record.bytes) sec=\(String(format: "%.2f", record.seconds)) MiB/s=\(String(format: "%.1f", record.mibPerSec)) mainBusy=\(String(format: "%.0f", record.mainBusyPct))% updates=\(record.updates) worstGap=\(String(format: "%.2f", record.worstUpdateGapMs))ms draws=\(record.draws) feed=\(record.feedBatches)@\(String(format: "%.0f", record.feedBatchesPerSec))/s feedGap=\(String(format: "%.0f", record.feedWorstGapMs))ms peakRSS=\(String(format: "%.0f", record.peakRssMB))MB rssBefore=\(String(format: "%.0f", record.rssBeforeMB))MB rssAfter=\(String(format: "%.0f", record.rssAfterTeardownMB))MB \(record.note)")
    }

    private func measureWorkload(
        executable: String, args: [String], workload: String, run: Int,
        timeout: TimeInterval, expected: UInt64?
    ) async -> RunRecord {
        updates.reset()
        let io: LocalProcessIO
        do {
            io = try LocalProcessIO(executable: executable, args: args)
        } catch {
            return RunRecord(workload: workload, run: run, cols: 0, rows: 0, bytes: 0, seconds: 0, mibPerSec: 0, mainBusyPct: 0, updates: 0, updatesPerSec: 0, worstUpdateGapMs: 0, draws: 0, drawsPerSec: 0, feedBatches: 0, feedBatchesPerSec: 0, feedWorstGapMs: 0, peakRssMB: 0, note: "spawn failed: \(error)")
        }
        let meter = ByteMeter()
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let session = makeSession(io: io, meter: meter)
        show(session: session)
        window.contentView?.layoutSubtreeIfNeeded()
        let dims = session.dimensions
        io.resize(cols: dims.cols, rows: dims.rows)
        let cpu0 = mainCpu.cpuSeconds()
        if workload == "yes" {
            for _ in 0..<Int(timeout * 2) {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            io.close()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while session.isRunning, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let completed = !session.isRunning && session.transportError == nil
            && (workload != "ascii" || expected == meter.snapshot().bytes)
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let cpu1 = mainCpu.cpuSeconds()
        let measured = meter.snapshot()
        let presentCount = session.renderedFrames
        let queuePeak = await session.queuedPeak
        let occlusion = window.occlusionState.rawValue
        let refreshRate = window.screen?.maximumFramesPerSecond ?? 0
        window.contentView = nil
        session.dispose()
        await session.waitForRendererShutdown()
        let seconds = Double(t1 &- t0) / 1_000_000_000
        let (updateCount, gap) = updates.stats()
        let (feedBatches, feedPerSec, feedGap) = meter.feedStats()
        let active = NSApp.isActive
        let busy = seconds > 0 ? (cpu1 - cpu0) / seconds * 100 : 0
        let bytes = measured.bytes
        return RunRecord(
            workload: workload, run: run, cols: dims.cols, rows: dims.rows,
            bytes: bytes, seconds: seconds,
            mibPerSec: seconds > 0 ? Double(bytes) / seconds / 1_048_576 : 0,
            mainBusyPct: busy, updates: updateCount,
            updatesPerSec: seconds > 0 ? Double(updateCount) / seconds : 0,
            worstUpdateGapMs: gap, draws: presentCount,
            drawsPerSec: seconds > 0 ? Double(presentCount) / seconds : 0,
            feedBatches: feedBatches, feedBatchesPerSec: feedPerSec, feedWorstGapMs: feedGap,
            expectedBytes: expected, peakRssMB: 0,
            note: "\(session.usesMetalRenderer ? "metal" : "core") active=\(active) occlusion=\(occlusion) refresh=\(refreshRate)Hz complete=\(completed) queuePeak=\(queuePeak)")
    }

    func probeLatency(flooding: Bool) async {
        let io: LocalProcessIO
        do {
            io = try LocalProcessIO(executable: "/bin/cat", args: [])
        } catch {
            latencies.append(LatencyRecord(flooding: flooding, ms: nil, note: "spawn failed"))
            return
        }
        let session = makeSession(io: io)
        show(session: session)
        try? await Task.sleep(nanoseconds: 500_000_000)

        var flood: (TerminalSession, LocalProcessIO)?
        if flooding {
            do {
                let fio = try LocalProcessIO(executable: "/usr/bin/yes", args: [])
                let fsession = makeSession(io: fio)
                fsession.setViewVisible(false)
                flood = (fsession, fio)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                latencies.append(LatencyRecord(flooding: true, ms: nil, note: "flood spawn failed"))
                io.close()
                session.dispose()
                return
            }
        }

        let marker = "LAT\(Int.random(in: 100_000...999_999))"
        let t0 = Date()
        try? await io.write(Data((marker + "\n").utf8))
        var found: Date?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let texts = session.visibleRows
            if texts.joined().contains(marker) {
                found = Date()
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        if let (fsession, fio) = flood {
            fio.close()
            fsession.dispose()
        }
        io.close()
        session.dispose()
        if let found {
            let ms = found.timeIntervalSince(t0) * 1000
            latencies.append(LatencyRecord(flooding: flooding, ms: ms, note: ""))
            print("latency flooding=\(flooding) ms=\(String(format: "%.1f", ms))")
        } else {
            latencies.append(LatencyRecord(flooding: flooding, ms: nil, note: "marker not echoed within 10s"))
        }
    }

    private func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func probeHidden() async -> (parsed: Bool, frames: Int) {
        guard let io = try? LocalProcessIO(executable: "/bin/cat"),
              let peer = try? LocalProcessIO(executable: "/bin/cat") else { return (false, -1) }
        let session = makeSession(io: io)
        let other = makeSession(io: peer)
        defer { session.dispose(); other.dispose() }
        if window == nil { return (false, -1) }
        let host = NSView(frame: window.contentView!.bounds)
        window.contentView = host
        let front = NSHostingView(rootView: TerminalView(session: session))
        let back = NSHostingView(rootView: TerminalView(session: other, wantsFocus: false))
        for view in [back as NSView, front as NSView] {
            view.frame = host.bounds
            host.addSubview(view)
        }
        host.layoutSubtreeIfNeeded()
        guard await waitFor({ session.renderedFrames > 0 }) else { return (false, -1) }
        session.setViewVisible(false)
        let before = session.renderedFrames
        let old = session.dimensions
        front.setFrameSize(NSSize(width: 880, height: 620))
        front.layoutSubtreeIfNeeded()
        let peerFrames = other.renderedFrames
        try? await peer.write(Data("active\n".utf8))
        try? await io.write(Data("HIDDENTEXT-1\n".utf8))
        let parsed = await waitFor {
            session.hasUnseenOutput && session.visibleRows.joined().contains("HIDDENTEXT-1")
                && other.renderedFrames > peerFrames
        }
        let during = session.renderedFrames - before
        other.setViewVisible(false)
        session.setViewVisible(true)
        let redrawn = await waitFor {
            session.dimensions != old && session.renderedFrames > before + during
        }
        print("hidden parsed=\(parsed) draws=\(during) resizedAndRedrawn=\(redrawn)")
        return (parsed && redrawn && !session.hasUnseenOutput, during)
    }

    func report(usesMetal: Bool, hidden: (Bool, Int)) throws {
        let families = Set(NSFontManager.shared.availableFontFamilies)
        let candidates = ["Fira Code", "JetBrains Mono", "Cascadia Code", "Cascadia Mono", "Hasklig", "PragmataPro", "Iosevka", "Dank Mono", "Victor Mono", "Monoid", "SF Mono"]
        let present = candidates.filter { families.contains($0) }
        var tmux = false
        for path in ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] {
            if FileManager.default.isExecutableFile(atPath: path) { tmux = true }
        }
        let report = BenchReport(
            swiftTerm: "1.99.6",
            usesMetal: usesMetal,
            renderer: usesMetal ? "metal" : "core",
            machine: machineInfo(),
            os: osInfo(),
            date: ISO8601DateFormatter().string(from: Date()),
            runs: runs,
            latencies: latencies,
            hiddenParsed: hidden.0,
            hiddenFramesWhileHidden: hidden.1,
            rssAfterMB: Double(residentBytes()) / 1_000_000,
            ligatureFamilies: present,
            jetBrainsMonoNLPresent: families.contains("JetBrains Mono NL"),
            tmuxPresent: tmux)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        let url = URL(fileURLWithPath: outputPath).standardizedFileURL
        try data.write(to: url, options: .atomic)
        print("wrote \(url.path)")
    }
}

func machineInfo() -> String {
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var buffer = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
    let cpu = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    var mem: UInt64 = 0
    var memSize = MemoryLayout<UInt64>.size
    sysctlbyname("hw.memsize", &mem, &memSize, nil, 0)
    return "\(cpu), \(mem / 1_073_741_824) GB RAM"
}

func osInfo() -> String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
}
