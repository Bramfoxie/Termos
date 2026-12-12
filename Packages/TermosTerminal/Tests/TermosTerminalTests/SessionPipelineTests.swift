import Foundation
import Testing
@testable import TermosTerminal

@Suite("Session pipeline")
struct SessionPipelineTests {
    @Test("Bytes flow from IO to the terminal through the tap")
    func tapSeesOutput() async throws {
        let io = try LocalProcessIO(executable: "/bin/echo", args: ["pipeline-marker-1"])
        let counter = ByteCounter()
        let session = await MainActor.run {
            TerminalSession(io: io, byteTap: { batch in
                Task { await counter.add(batch.count) }
            })
        }
        let deadline = Date().addingTimeInterval(10)
        while await counter.total == 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let total = await counter.total
        let snapshot = await MainActor.run {
            let dims = session.terminalView.terminalDimensions
            return session.terminalView.visibleRowsText(0..<max(1, dims.rows)).joined()
        }
        await MainActor.run { session.stop() }
        #expect(total > 0)
        #expect(snapshot.contains("pipeline-marker-1"))
    }

    @Test("Session reports exit when the child ends")
    func exitReported() async throws {
        let io = try LocalProcessIO(executable: "/usr/bin/true", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        let deadline = Date().addingTimeInterval(10)
        while await MainActor.run(body: { session.isRunning }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let running = await MainActor.run { session.isRunning }
        await MainActor.run { session.stop() }
        #expect(!running)
    }

    @Test("Title, directory and bell arrive through the delegate")
    func delegateState() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let counter = ByteCounter()
        let session = await MainActor.run {
            TerminalSession(io: io, byteTap: { batch in
                Task { await counter.add(batch.count) }
            })
        }
        io.write(Data("\u{1B}]0;some-title\u{07}\n".utf8))
        io.write(Data("\u{1B}]7;file:///tmp\u{07}\n".utf8))
        io.write(Data("\u{07}\n".utf8))
        let deadline = Date().addingTimeInterval(10)
        while await MainActor.run(body: { session.title != "some-title" || session.currentDirectory == nil || session.bellCount == 0 }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let total = await counter.total
        let title = await MainActor.run { session.title }
        let directory = await MainActor.run { session.currentDirectory }
        let bells = await MainActor.run { session.bellCount }
        await MainActor.run { session.stop() }
        #expect(title == "some-title")
        #expect(directory == "/tmp")
        #expect(bells >= 1)
    }

    @Test("Appearance applies live without recreating the view")
    func appearanceLiveUpdate() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        let view = await MainActor.run { session.terminalView }
        let before = await MainActor.run { session.terminalView.font.pointSize }
        await MainActor.run {
            var appearance = session.appearance
            appearance.fontSize = 18
            appearance.palette = .solarizedLight
            session.appearance = appearance
        }
        let sameView = await MainActor.run { session.terminalView === view }
        let after = await MainActor.run { session.terminalView.font.pointSize }
        await MainActor.run { session.stop() }
        #expect(sameView)
        #expect(after == 18)
        #expect(before != after)
    }

    @Test("Font shortcuts and drops reach the app")
    func viewCallbacks() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let session = await MainActor.run { TerminalSession(io: io) }
        let baseSize = await MainActor.run { session.appearance.fontSize }
        await MainActor.run { session.terminalView.fontSizeHandler?(1) }
        let grown = await MainActor.run { session.appearance.fontSize }
        await MainActor.run { session.terminalView.fontSizeHandler?(0) }
        let reset = await MainActor.run { session.appearance.fontSize }
        let dropped = LockedBox<[URL]>([])
        await MainActor.run {
            session.onDropURLs = { urls in
                dropped.set(urls)
            }
            session.terminalView.dropHandler?([URL(fileURLWithPath: "/tmp/x.txt")])
        }
        await MainActor.run { session.stop() }
        #expect(grown == min(max(baseSize + 1, 9), 22))
        #expect(reset == 13)
        #expect(dropped.get().count == 1)
    }

    @Test("Scrollback stays within its limit")
    func scrollbackLimit() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        let counter = ByteCounter()
        let session = await MainActor.run {
            TerminalSession(io: io, scrollbackLimit: 100, byteTap: { batch in
                Task { await counter.add(batch.count) }
            })
        }
        for i in 0..<300 {
            io.write(Data("scroll line \(i) padding padding padding\n".utf8))
        }
        let deadline = Date().addingTimeInterval(20)
        var fed = 0
        while fed < 12_000, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            fed = await counter.total
        }
        #expect(fed >= 12_000)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let rows = await MainActor.run {
            session.terminalView.terminalContentSnapshot(region: .all, buffer: .normal)?.rows.count ?? -1
        }
        await MainActor.run { session.stop() }
        #expect(rows >= 0)
        #expect(rows <= 100 + 100)
    }
}

private actor ByteCounter {
    private(set) var total = 0

    func add(_ n: Int) {
        total += n
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func set(_ value: Value) {
        lock.withLock { self.value = value }
    }

    func get() -> Value {
        lock.withLock { value }
    }
}
