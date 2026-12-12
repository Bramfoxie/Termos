import AppKit
import Foundation
import SwiftTerm
import SwiftUI
import TermosTerminal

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
    var presents: Int
    var presentsPerSec: Double
    var feedBatches: Int
    var feedBatchesPerSec: Double
    var feedWorstGapMs: Double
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
    let frames = FrameCounter()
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

        /// Feed cadence from tap timestamps: batches per second and the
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

    func makeSession(io: LocalProcessIO, meter: ByteMeter = ByteMeter(), renderWhileHidden: Bool = false) -> TerminalSession {
        let session = TerminalSession(io: io, byteTap: { batch in meter.add(batch.count) })
        let updates = updates
        session.onUpdate = {
            updates.record()
        }
        // Workload runs measure the pipeline cadence, not compositing: with
        // suspension disabled the frame driver ticks on the display link even
        // when this launch context never shows the window. The hidden probe
        // keeps the shipped default and asserts the opposite.
        session.terminalView.suspendsRenderingWhenNotVisible = !renderWhileHidden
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

    func runWorkload(executable: String, args: [String], workload: String, run: Int, timeout: TimeInterval) async {
        frames.reset()
        updates.reset()
        let io: LocalProcessIO
        do {
            io = try LocalProcessIO(executable: executable, args: args)
        } catch {
            runs.append(RunRecord(workload: workload, run: run, cols: 0, rows: 0, bytes: 0, seconds: 0, mibPerSec: 0, mainBusyPct: 0, updates: 0, updatesPerSec: 0, worstUpdateGapMs: 0, presents: 0, presentsPerSec: 0, feedBatches: 0, feedBatchesPerSec: 0, feedWorstGapMs: 0, peakRssMB: 0, note: "spawn failed: \(error)"))
            return
        }
        let meter = ByteMeter()
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let session = makeSession(io: io, meter: meter, renderWhileHidden: true)
        show(session: session)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let dims = session.terminalView.terminalDimensions
        io.resize(cols: dims.cols, rows: dims.rows)
        frames.reset()
        updates.reset()

        let peak = PeakRss()
        peak.start()
        let cpu0 = mainCpu.cpuSeconds()
        if workload == "yes" {
            for _ in 0..<Int(timeout * 2) {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            io.close()
        }
        let deadline = Date().addingTimeInterval(30)
        while session.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let settle = Date().addingTimeInterval(2)
        var calm = meter.snapshot()
        while Date() < settle {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let next = meter.snapshot()
            if next.bytes == calm.bytes {
                break
            }
            calm = next
        }
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let cpu1 = mainCpu.cpuSeconds()
        let measured = meter.snapshot()
        let peakMB = peak.finish()
        session.stop()
        let lastByte = measured.last > 0 ? measured.last : t1
        let seconds = Double(lastByte &- t0) / 1_000_000_000
        let (updateCount, gap) = updates.stats()
        let (presentCount, _) = frames.stats()
        let (feedBatches, feedPerSec, feedGap) = meter.feedStats()
        let active = NSApp.isActive
        let occlusion = window.occlusionState.rawValue
        let busy = seconds > 0 ? (cpu1 - cpu0) / seconds * 100 : 0
        let bytes = measured.bytes
        runs.append(RunRecord(
            workload: workload, run: run, cols: dims.cols, rows: dims.rows,
            bytes: bytes, seconds: seconds,
            mibPerSec: seconds > 0 ? Double(bytes) / seconds / 1_048_576 : 0,
            mainBusyPct: busy, updates: updateCount,
            updatesPerSec: seconds > 0 ? Double(updateCount) / seconds : 0,
            worstUpdateGapMs: gap, presents: presentCount,
            presentsPerSec: seconds > 0 ? Double(presentCount) / seconds : 0,
            feedBatches: feedBatches, feedBatchesPerSec: feedPerSec, feedWorstGapMs: feedGap,
            peakRssMB: peakMB,
            note: "\(session.usesMetalRenderer ? "metal" : "core") active=\(active) occlusion=\(occlusion)"))
        print("run workload=\(workload) run=\(run) bytes=\(bytes) sec=\(String(format: "%.2f", seconds)) MiB/s=\(String(format: "%.1f", seconds > 0 ? Double(bytes) / seconds / 1_048_576 : 0)) mainBusy=\(String(format: "%.0f", busy))% updates=\(updateCount) worstGap=\(String(format: "%.0f", gap))ms presents=\(presentCount) feed=\(feedBatches)@\(String(format: "%.0f", feedPerSec))/s feedGap=\(String(format: "%.0f", feedGap))ms active=\(active) occlusion=\(occlusion) peakRss=\(String(format: "%.0f", peakMB))MB")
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
                session.stop()
                return
            }
        }

        let marker = "LAT\(Int.random(in: 100_000...999_999))"
        let t0 = Date()
        io.write(Data((marker + "\n").utf8))
        var found: Date?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let dims = session.terminalView.terminalDimensions
            let texts = session.terminalView.visibleRowsText(0..<max(1, dims.rows))
            if texts.joined().contains(marker) {
                found = Date()
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        if let (fsession, fio) = flood {
            fio.close()
            fsession.stop()
        }
        io.close()
        session.stop()
        if let found {
            let ms = found.timeIntervalSince(t0) * 1000
            latencies.append(LatencyRecord(flooding: flooding, ms: ms, note: ""))
            print("latency flooding=\(flooding) ms=\(String(format: "%.1f", ms))")
        } else {
            latencies.append(LatencyRecord(flooding: flooding, ms: nil, note: "marker not echoed within 10s"))
        }
    }

    func probeHidden() async -> (parsed: Bool, frames: Int) {
        let io: LocalProcessIO
        do {
            io = try LocalProcessIO(executable: "/bin/cat", args: [])
        } catch {
            return (false, -1)
        }
        let session = makeSession(io: io)
        session.terminalView.isHidden = true
        session.setViewVisible(false)
        let before = frames.stats().count
        io.write(Data("HIDDENTEXT-1\n".utf8))
        try? await Task.sleep(nanoseconds: 800_000_000)
        let dims = session.terminalView.terminalDimensions
        let texts = session.terminalView.visibleRowsText(0..<max(1, dims.rows)).joined()
        let parsed = texts.contains("HIDDENTEXT-1")
        let during = frames.stats().count - before
        session.terminalView.isHidden = false
        io.close()
        session.stop()
        print("hidden parsed=\(parsed) framesWhileHidden=\(during)")
        return (parsed, during)
    }

    func report(usesMetal: Bool, hidden: (Bool, Int)) {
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
            rssAfterMB: Double(residentBytes()) / 1_048_576,
            ligatureFamilies: present,
            jetBrainsMonoNLPresent: families.contains("JetBrains Mono NL"),
            tmuxPresent: tmux)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) {
            let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(outputPath)
            try? data.write(to: url)
            print("wrote \(url.path)")
        }
    }
}

func machineInfo() -> String {
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var buffer = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
    let cpu = String(cString: buffer)
    var mem: UInt64 = 0
    var memSize = MemoryLayout<UInt64>.size
    sysctlbyname("hw.memsize", &mem, &memSize, nil, 0)
    return "\(cpu), \(mem / 1_073_741_824) GB RAM"
}

func osInfo() -> String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
}
