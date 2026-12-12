import AppKit
import Foundation
import TermosTerminal

setlinebuf(stdout)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let quick: Bool
    let outputPath: String
    var bench: Benchmark!

    init(quick: Bool, outputPath: String) {
        self.quick = quick
        self.outputPath = outputPath
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        bench = Benchmark(quick: quick, outputPath: outputPath)
        Task { @MainActor in
            await run()
            NSApp.terminate(nil)
        }
    }

    func run() async {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "terminal benchmark")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        var hidden: (Bool, Int) = (false, -1)

        let asciiBytes = quick ? 5_000_000 : 200_000_000
        let fixture = Workloads.asciiLog(targetBytes: asciiBytes)
        let yesSeconds = quick ? 3.0 : 10.0
        let repeatCount = quick ? 1 : 2

        for run in 1...repeatCount {
            await bench.runWorkload(
                executable: "/bin/cat", args: [fixture.path],
                workload: "ascii", run: run, timeout: 300)
        }
        for run in 1...repeatCount {
            await bench.runWorkload(
                executable: "/usr/bin/yes", args: [],
                workload: "yes", run: run, timeout: yesSeconds)
        }

        let latencySamples = quick ? 1 : 3
        for _ in 1...latencySamples {
            await bench.probeLatency(flooding: false)
        }
        for _ in 1...latencySamples {
            await bench.probeLatency(flooding: true)
        }

        hidden = await bench.probeHidden()

        let usesMetal = bench.runs.first?.note.hasPrefix("metal") == true
        bench.report(usesMetal: usesMetal, hidden: hidden)
        try? FileManager.default.removeItem(at: Workloads.directory())
    }
}

var quick = false
var output = "terminal-results.json"
var index = 1
while index < CommandLine.arguments.count {
    switch CommandLine.arguments[index] {
    case "--quick":
        quick = true
    case "--output":
        if index + 1 < CommandLine.arguments.count {
            output = CommandLine.arguments[index + 1]
            index += 1
        }
    default:
        break
    }
    index += 1
}

if let option = CommandLine.arguments.firstIndex(of: "--memory-probe"),
   option + 1 < CommandLine.arguments.count {
    let mode = CommandLine.arguments[option + 1]
    guard ["idle", "parser", "metal"].contains(mode) else { exit(2) }
    let peak = PeakRss()
    peak.start()
    let app = NSApplication.shared
    app.setActivationPolicy(mode == "metal" ? .regular : .prohibited)
    Task { @MainActor in
        do {
            let bench = Benchmark(quick: true, outputPath: "")
            let meter = Benchmark.ByteMeter()
            let count = mode == "idle" ? 0 : (quick ? 32768 : 262144)
            let line = String(repeating: "x", count: 126)
            let command = count == 0 ? "exit 0" : "/usr/bin/yes \(line) | /usr/bin/head -n \(count)"
            let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c", command])
            let session = bench.makeSession(io: io, meter: meter)
            if mode == "metal" { bench.show(session: session, width: 640, height: 400) }
            let deadline = ContinuousClock.now + .seconds(300)
            while session.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let bytes = meter.snapshot().bytes
            let queue = await session.queuedPeak
            let grid = session.dimensions
            let rendered = session.usesMetalRenderer && session.renderedFrames > 0
            let complete = !session.isRunning && session.transportError == nil && bytes == count * 128
            session.dispose()
            await session.waitForRendererShutdown()
            let mb = peak.finish() * 1.048576
            print("mode=\(mode) grid=\(grid) peakMB=\(mb) bytes=\(bytes) complete=\(complete) queuePeak=\(queue) metal=\(rendered)")
            exit(complete && mb < 200 && (mode != "metal" || rendered) ? 0 : 1)
        } catch {
            print(error)
            exit(1)
        }
    }
    app.run()
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(quick: quick, outputPath: output)
app.delegate = delegate
app.run()
