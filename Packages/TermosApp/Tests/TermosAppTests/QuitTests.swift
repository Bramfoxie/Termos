import AppKit
import Testing

@testable import TermosApp

@MainActor
@Suite("Quit with a sheet open", .removesDefaultsSuites, .serialized)
struct QuitSheetTests {
    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func sheetsStopBlockingTermination() async throws {
        let allowance = SheetQuitAllowance()
        let parent = window()
        let sheet = window()
        // AppKit begins a sheet only on a window that is ordered in.
        parent.alphaValue = 0
        sheet.alphaValue = 0
        parent.setFrameOrigin(CGPoint(x: -20000, y: -20000))
        parent.orderBack(nil)
        defer { parent.close() }
        #expect(sheet.preventsApplicationTerminationWhenModal)
        parent.beginSheet(sheet, completionHandler: nil)
        defer { parent.endSheet(sheet) }
        #expect(await eventually { !sheet.preventsApplicationTerminationWhenModal })
        withExtendedLifetime(allowance) {}
    }

    @Test func liveWorkIsAskedAboutInAnAlertWhileASheetCoversTheWindow() async throws {
        _ = NSApplication.shared
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "web")
        let window = WindowModel(environment: environment)
        environment.sessions.registerWindow(window.id)
        window.openSession(.host(host.id))
        #expect(environment.sessions.hasLiveWork)
        let quit = QuitCoordinator()
        quit.attach(environment)
        quit.hasWindow = { true }
        quit.hasSheet = { true }
        var asked = 0
        quit.askInAlert = {
            asked += 1
            return false
        }
        #expect(quit.shouldTerminate() == .terminateLater)
        #expect(asked == 1)
        #expect(quit.askingWindow == nil)
        await environment.sessions.shutdown(deadline: .seconds(1))
    }
}
