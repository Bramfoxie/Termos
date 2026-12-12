import AppKit
import Foundation
import SwiftTerm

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
        let frames = bench.frames
        TerminalView.onFramePresented = {
            frames.record()
        }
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

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(quick: quick, outputPath: output)
app.delegate = delegate
app.run()
