import AppKit
import Foundation
import SwiftUI
import TermosDesign
import TermosSession
import TermosSFTP
import TermosSSH
import TermosStore
import TermosTerminal
import Testing

@testable import TermosApp

@MainActor
@Suite("Session tabs", .removesDefaultsSuites)
struct SessionTabTests {
    @Test func connectOpensATabThatShowsTheFailure() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        let window = WindowModel(environment: environment)
        window.actions.connect(.host(host.id))
        #expect(window.tabs.count == 1)
        #expect(window.showsTerminal)
        let handle = try #require(window.activeHandle)
        #expect(await eventually { handle.session.state == .failed(.ssh(.missingTool(path: "termos-askpass"))) })
        window.requestClose(handle.id)
        #expect(window.pendingTabClose == nil)
        #expect(window.tabs.isEmpty)
        #expect(!window.showsTerminal)
    }

    @Test func liveTabsAskBeforeClosing() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api-eu-1")
        let window = WindowModel(environment: environment)
        let first = window.openSession(.host(host.id))
        let second = window.openSession(.host(host.id))
        #expect(window.activeSession == second.id)
        #expect(environment.sessions.hasLiveWork)
        window.requestClose(second.id)
        #expect(window.pendingTabClose == second.id)
        #expect(window.tabs.count == 2)
        window.confirmTabClose()
        #expect(window.tabs.map(\.id) == [first.id])
        #expect(window.activeSession == first.id)
        await environment.sessions.shutdown(deadline: .seconds(1))
        #expect(window.tabs.isEmpty)
    }

    @Test func quitAsksInTheWindowThatWasKeyLast() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api-eu-1")
        let first = WindowModel(environment: environment)
        let second = WindowModel(environment: environment)
        environment.sessions.registerWindow(first.id)
        environment.sessions.registerWindow(second.id)
        first.openSession(.host(host.id))
        let quit = QuitCoordinator()
        quit.attach(environment)
        quit.hasWindow = { true }
        #expect(quit.shouldTerminate() == .terminateLater)
        #expect(quit.askingWindow == first.id)
        quit.lastKeyWindow = second.id
        _ = quit.shouldTerminate()
        #expect(quit.askingWindow == second.id)
        environment.sessions.unregisterWindow(second.id)
        _ = quit.shouldTerminate()
        #expect(quit.askingWindow == first.id)
        await environment.sessions.shutdown(deadline: .seconds(1))
    }

    @Test func abandonedIsolatedStateIsRemoved() throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "termos-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        let own = parent.appending(path: "termos-\(ProcessInfo.processInfo.processIdentifier)")
        let gone = parent.appending(path: "termos-999999")
        let other = parent.appending(path: "termos-notes")
        for url in [own, gone, other] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        SSHSetup.removeAbandonedIsolatedState(in: parent)
        #expect(FileManager.default.fileExists(atPath: own.path))
        #expect(!FileManager.default.fileExists(atPath: gone.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func tabsSwitchCycleAndReorder() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "a")
        let window = WindowModel(environment: environment)
        let ids = (0..<3).map { _ in window.openSession(.host(host.id)).id }
        window.selectTab(at: 0)
        #expect(window.activeSession == ids[0])
        window.selectTab(at: 8)
        #expect(window.activeSession == ids[2])
        window.cycleTab(by: 1)
        #expect(window.activeSession == ids[0])
        window.cycleTab(by: -1)
        #expect(window.activeSession == ids[2])
        environment.sessions.reorder(ids[2], before: ids[0])
        #expect(window.tabs.map(\.id) == [ids[2], ids[0], ids[1]])
        window.newTab()
        #expect(window.tabs.count == 4)
        await environment.sessions.shutdown(deadline: .seconds(1))
    }

    @Test func tabsOfAClosedWindowMoveToAnother() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "a")
        let first = WindowModel(environment: environment)
        let second = WindowModel(environment: environment)
        environment.sessions.registerWindow(first.id)
        environment.sessions.registerWindow(second.id)
        let handle = first.openSession(.host(host.id))
        environment.sessions.unregisterWindow(first.id)
        #expect(second.tabs.map(\.id) == [handle.id])
        environment.sessions.unregisterWindow(second.id)
        let third = WindowModel(environment: environment)
        environment.sessions.registerWindow(third.id)
        #expect(third.tabs.map(\.id) == [handle.id])
        second.show(handle.id)
        #expect(second.tabs.map(\.id) == [handle.id])
        #expect(third.tabs.isEmpty)
        await environment.sessions.shutdown(deadline: .seconds(1))
    }

    @Test func aFailedCardNamesTheHopOfAJumpRoute() {
        let jump = RouteHop(name: "jump-box", endpoint: SSHEndpoint(host: "127.0.0.1", port: 56645, username: "tester"))
        let inner = RouteHop(name: "inner-app", endpoint: SSHEndpoint(host: "inner", username: "tester"))
        let en = Localizer(language: .english)
        let ru = Localizer(language: .russian)
        let atInner = ConnectProgress(hops: [jump, inner], activeHop: 1)
        let atJump = ConnectProgress(hops: [jump, inner], activeHop: 0)
        #expect(SessionPresentation.failedHop(atInner, localizer: en) == "Failed at hop 2 of 2: server inner-app")
        #expect(SessionPresentation.failedHop(atJump, localizer: en) == "Failed at hop 1 of 2: jump host jump-box")
        #expect(SessionPresentation.failedHop(atJump, localizer: ru) == "Ошибка на шаге 1 из 2: промежуточный хост jump-box")
        #expect(SessionPresentation.failedHop(ConnectProgress(hops: [inner], activeHop: 0), localizer: en) == nil)
        #expect(SessionPresentation.failedHop(nil, localizer: en) == nil)
    }

    @Test func aHopAddressWrapsInsteadOfBeingCut() {
        func height(jumpAddress host: String) -> CGFloat {
            let jump = RouteHop(name: "jump-box", endpoint: SSHEndpoint(host: host, port: 56645, username: "tester"))
            let inner = RouteHop(name: "inner-app", endpoint: SSHEndpoint(host: "inner", username: "tester"))
            let summary = HostSummary(id: "a", name: "inner-app", address: "tester@inner", symbol: .terminal, color: .green)
            let card = ConnectingCard(
                summary: summary, progress: ConnectProgress(hops: [jump, inner], phase: .authenticating, activeHop: 1),
                title: "Connecting", onCancel: {}
            ).environment(\.localizer, Localizer(language: .russian))
            return NSHostingView(rootView: card).fittingSize.height
        }
        #expect(height(jumpAddress: "bastion-eu-west-1.internal.example.com") > height(jumpAddress: "b") + 8)
    }

    @Test(arguments: [TerminalStyle.night, TerminalStyle.day])
    func findMatchesReadInThePrismPalettes(palette: TermosTerminal.TerminalAnsiPalette) {
        func luminance(_ color: UInt32) -> Double {
            func linear(_ shift: UInt32) -> Double {
                let value = Double((color >> shift) & 0xFF) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
        }
        func contrast(_ a: UInt32, _ b: UInt32) -> Double {
            let (x, y) = (luminance(a), luminance(b))
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        #expect(contrast(palette.currentMatchText, palette.currentMatch) >= 6)
        #expect(contrast(palette.searchMatchText, palette.searchMatch) >= 4.5)
        #expect(contrast(palette.selectionText, palette.selection) >= 4.5)
        #expect(contrast(palette.currentMatch, palette.searchMatch) >= 1.8)
        #expect(contrast(palette.currentMatch, palette.background) >= 1.8)
        #expect(palette.searchMatch != palette.background)
    }

    @Test(arguments: PrismAccent.allCases)
    func terminalSelectionStaysReadableUnderEveryAccent(accent: PrismAccent) {
        for dark in [false, true] {
            let palette = TerminalStyle.palette(for: .automatic, isDark: dark, accent: accent)
            let violet = TerminalStyle.palette(for: .automatic, isDark: dark)
            func luminance(_ color: UInt32) -> Double {
                PrismRGBA(hex: color).relativeLuminance
            }
            let (text, fill) = (luminance(palette.selectionText), luminance(palette.selection))
            #expect((max(text, fill) + 0.05) / (min(text, fill) + 0.05) >= 4.5)
            #expect(palette.background == violet.background)
            #expect((palette.selection == violet.selection) == (accent == .violet))
        }
    }

    @Test func openTerminalsFollowTheAccent() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "a")
        let window = WindowModel(environment: environment)
        let handle = window.openSession(.host(host.id))
        environment.sessions.isDark = false
        let violet = handle.terminal.appearance.palette.selection
        environment.settings.accent = .green
        #expect(await eventually { handle.terminal.appearance.palette.selection != violet })
        let green = handle.terminal.appearance.palette.selection
        environment.settings.accent = .system
        environment.sessions.systemAccent = PrismRGBA(hex: 0xFF3B30)
        #expect(await eventually { ![violet, green].contains(handle.terminal.appearance.palette.selection) })
    }

    @Test func settingsAndHostOverridesStyleTerminals() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "a")
        let window = WindowModel(environment: environment)
        let handle = window.openSession(.host(host.id))
        environment.sessions.isDark = false
        #expect(handle.terminal.appearance.palette.name == "Prism Day")
        environment.settings.defaultPalette = .night
        #expect(await eventually { handle.terminal.appearance.palette.name == "Prism Night" })
        environment.settings.fontSize = 16
        environment.settings.cursorBlink = false
        environment.settings.clipboardWritePolicy = .deny
        #expect(await eventually { handle.terminal.appearance.fontSize == 16 })
        #expect(handle.terminal.appearance.cursor == .steadyBlock)
        #expect(handle.terminal.policy.clipboardWrite == .deny)
        var edit = HostEdit(host)
        edit.paletteID = TerminalPaletteChoice.day.identifier
        edit.fontSize = 18
        _ = try await environment.hosts.update(host.id, edit)
        await environment.library.reload()
        #expect(await eventually { handle.terminal.appearance.palette.name == "Prism Day" })
        #expect(handle.terminal.appearance.fontSize == 18)
        environment.sessions.zoom(handle.id, by: 2)
        #expect(handle.terminal.appearance.fontSize == 20)
        environment.sessions.zoom(handle.id, by: 0)
        #expect(handle.terminal.appearance.fontSize == 18)
        environment.sessions.zoom(handle.id, by: 100)
        #expect(handle.terminal.appearance.fontSize == TerminalAppearance.fontSizeRange.upperBound)
        environment.sessions.zoom(handle.id, by: 0)
        #expect(handle.terminal.appearance.backgroundOpacity == 0)
        // Zoom asked for inside the terminal goes through the same state, survives a
        // restyle and counts for the menu.
        handle.terminal.zoomIn()
        handle.terminal.zoomIn()
        handle.terminal.zoomIn()
        #expect(handle.zoom == 3)
        environment.settings.cursorBlink.toggle()
        #expect(await eventually { handle.terminal.appearance.cursor == (environment.settings.cursorBlink ? .blinkingBlock : .steadyBlock) })
        #expect(handle.terminal.appearance.fontSize == 21)
        environment.sessions.zoom(handle.id, by: 1)
        #expect(handle.terminal.appearance.fontSize == 22)
        handle.terminal.zoomOut()
        #expect(handle.terminal.appearance.fontSize == 21)
        handle.terminal.resetZoom()
        #expect(handle.terminal.appearance.fontSize == 18)
        environment.sessions.zoom(handle.id, by: 4)
        environment.sessions.zoom(handle.id, by: 0)
        #expect(handle.terminal.appearance.fontSize == 18)
        await environment.sessions.shutdown(deadline: .seconds(1))
    }

    @Test func everyTabFollowsDragsFromTheStart() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api-eu-1")
        let window = WindowModel(environment: environment)
        let handles = (0..<3).map { _ in window.openSession(.host(host.id)) }
        for handle in handles {
            #expect(handle.terminal.dropDelegate === handle.drop)
        }
        await environment.sessions.shutdown(deadline: .seconds(1))
    }

    @Test func findPutsKeyboardFocusInTheFieldEveryTime() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api-eu-1")
        let handle = WindowModel(environment: environment).openSession(.host(host.id))
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 640, height: 80), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let fieldHasFocus = { (window.firstResponder as? NSText)?.delegate is NSTextField }
        handle.showFind()
        window.contentView = NSHostingView(rootView: FindBar(handle: handle).environment(\.localizer, Localizer(language: .english)))
        #expect(await eventually { fieldHasFocus() })
        window.makeFirstResponder(nil)
        #expect(!fieldHasFocus())
        handle.showFind()
        #expect(handle.findRequest == 2)
        #expect(await eventually { fieldHasFocus() })
        await environment.sessions.shutdown(deadline: .seconds(1))
    }

    /// Terminal text seen through the scrim of a dark card is no louder than through the scrim
    /// of a light one, and both stay well under the 4.5:1 of the card's own text.
    @Test func theScrimQuietsTerminalTextUnderACard() {
        func dimmedContrast(isDark: Bool, strength: Scrim.Strength) -> Double {
            let appearance: PrismAppearance = isDark ? .dark : .light
            let scrim = PrismColorToken.background.rgba(in: appearance).withAlpha(Scrim.opacity(strength, isDark: isDark))
            let behind = scrim.composited(over: PrismColorToken.terminalBackground.rgba(in: appearance))
            let text = scrim.composited(over: PrismColorToken.terminalForeground.rgba(in: appearance))
            return text.contrastRatio(with: behind)
        }
        let light = dimmedContrast(isDark: false, strength: .modal)
        let dark = dimmedContrast(isDark: true, strength: .modal)
        #expect(dark <= light, "dark \(dark), light \(light)")
        #expect(light < 3)
        #expect(dimmedContrast(isDark: true, strength: .soft) <= dimmedContrast(isDark: false, strength: .soft) * 1.5)
    }

    @Test func failedInputNoticeReturnsAfterDismissal() {
        let broker = TerminalSecurityBroker()
        #expect(!broker.inputFailureDismissed)
        broker.dismissInputFailure()
        #expect(broker.inputFailureDismissed)
        broker.terminalInputFailed(SSHError.connectionLost)
        #expect(!broker.inputFailureDismissed)
    }

    @Test func paletteMappingKeepsSixteenLegibleColors() {
        for (palette, dark) in [(TerminalStyle.night, true), (TerminalStyle.day, false)] {
            #expect(palette.ansi.count == 16)
            #expect(palette.isLight == !dark)
            #expect(Set(palette.ansi).count == 16)
            #expect(!palette.ansi.contains(palette.background))
            // ANSI bright black carries dim text and session markers.
            #expect(contrastRatio(palette.ansi[8], palette.background) >= 4.5)
        }
    }

    private func contrastRatio(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ color: UInt32) -> Double {
            func channel(_ shift: UInt32) -> Double {
                let value = Double((color >> shift) & 0xFF) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test func securityBrokerWaitsForTheAnswer() async {
        let broker = TerminalSecurityBroker()
        async let allowed = broker.confirmPaste(text: "rm -rf /tmp/x\n")
        #expect(await eventually { broker.question == .paste("rm -rf /tmp/x\n") })
        broker.answer(true)
        #expect(await allowed)
        #expect(broker.question == nil)
        async let refused = broker.confirmLinkOpen(url: URL(string: "https://example.com")!)
        #expect(await eventually { broker.question != nil })
        broker.answer(false)
        #expect(await refused == false)
        broker.terminalRequestRefused(.pasteTooLarge(maximumBytes: 1024))
        #expect(broker.refusal == .pasteTooLarge(maximumBytes: 1024))
        broker.dismissRefusal()
        #expect(broker.refusal == nil)
    }

    @Test(arguments: [AppLanguage.english, .russian])
    func errorsAndStatesHaveText(language: AppLanguage) {
        let l = Localizer(language: language)
        let endpoint = SSHEndpoint(host: "h", port: 22, username: "u")
        let errors: [SSHError] = [
            .connectionRefused(endpoint: endpoint), .timedOut(endpoint: endpoint), .dnsFailure(host: "h"),
            .authenticationFailed(endpoint: endpoint), .missingTool(path: "x"), .keyLoadFailed(.wrongPassphrase),
            .agentUnavailable, .hostKeyRejected(endpoint: endpoint), .hostKeyChanged(endpoint: endpoint),
            .invalidTrustStore, .trustChangedDuringConnect, .execQueueFull, .forwardFailed(.localPortInUse),
            .sessionFailed, .connectionLost, .cancelled, .unknown(text: "x"),
            .connectionClosed(endpoint: endpoint), .networkUnreachable(endpoint: endpoint),
            .tooManyAuthenticationFailures(endpoint: endpoint),
            .authenticationMethodsUnsupported(endpoint: endpoint, offered: []),
            .authenticationMethodsUnsupported(endpoint: endpoint, offered: ["publickey"]),
            .proxyFailed(jump: endpoint, target: SSHEndpoint(host: "db", username: "u")),
            .localPortInUse(port: 5601, holder: nil),
        ]
        for error in errors {
            #expect(l.message(for: error) != l(.errorUnexpected), "\(error)")
        }
        let failures: [SessionFailure] = [.hostNotFound, .jumpLoop, .secretsUnavailable, .secretAccessDenied, .reconnectGaveUp(.connectionLost)]
        for failure in failures {
            #expect(l.message(for: failure) != l(.errorUnexpected), "\(failure)")
        }
        let port = l.message(for: ForwardFailure.rule(id: UUID(), reason: .localPortInUse, port: 5601))
        #expect(port.contains("5601"))
        let holder = SSHPortHolder(pid: 4242, processName: "postgres")
        let held = l.message(for: ForwardFailure.rule(id: UUID(), reason: .localPortInUse, port: 5601, holder: holder))
        #expect(held.contains("5601") && held.contains("postgres") && held.contains("4242"))
        #expect(l.message(for: SSHError.localPortInUse(port: 5601, holder: holder)) == held)
        #expect(l.message(for: SSHError.localPortInUse(port: 5601, holder: nil)).contains("5601"))
        #expect(l.message(for: SessionFailure.ssh(.proxyFailed(jump: endpoint, target: SSHEndpoint(host: "db", username: "u")))).contains("db"))
        #expect(l.message(for: SSHError.authenticationMethodsUnsupported(endpoint: endpoint, offered: ["publickey", "x-custom"])).contains("x-custom"))
        let now = Date()
        let reconnecting = SessionStatusText(.reconnecting(attempt: 2, nextRetry: now.addingTimeInterval(3)), localizer: l, now: now)
        #expect(reconnecting.status == .connecting)
        #expect(reconnecting.text.contains("3"))
        let remote = ForwardStatusText(.active(ports: [UUID(): 40123], since: now), kind: .remote, enabled: true, localizer: l)
        #expect(remote.detail?.contains("40123") == true)
        let local = ForwardStatusText(.active(ports: [UUID(): 15432], since: now), kind: .local, enabled: true, localizer: l)
        #expect(local.detail == nil)
    }
}

@MainActor
@Suite("Terminal drops")
struct TerminalDropTests {
    @Test func hoverFollowsTheDragAndTheOptionKey() {
        let target = TerminalDropTarget()
        var option = false
        target.optionIsHeld = { option }
        let urls = [URL(fileURLWithPath: "/tmp/a"), URL(fileURLWithPath: "/tmp/b")]
        #expect(target.terminalDragEntered(urls) == .copy)
        #expect(target.hover == TerminalDropTarget.Hover(count: 2, usesBrowserFolder: false))
        option = true
        _ = target.terminalDragUpdated(urls)
        #expect(target.hover?.usesBrowserFolder == true)
        target.terminalDragExited()
        #expect(target.hover == nil)
    }

    @Test func dropsGoToTheShellFolderThenFilesThenHome() {
        let files: SFTPPath = "/srv/www"
        let home: SFTPPath = "/home/tester"
        typealias Destination = TerminalDropTarget.Destination
        let destination = TerminalDropTarget.destination
        #expect(destination(false, nil, nil, nil) == Destination(path: ".", isBrowserFolder: false))
        #expect(destination(false, nil, nil, home) == Destination(path: home, isBrowserFolder: false))
        #expect(destination(false, files, nil, home) == Destination(path: files, isBrowserFolder: true))
        #expect(destination(true, files, nil, home) == Destination(path: files, isBrowserFolder: true))
        #expect(destination(false, files, "/var/log", home) == Destination(path: "/var/log", isBrowserFolder: false))
        #expect(destination(true, files, "/var/log", home) == Destination(path: files, isBrowserFolder: true))
        #expect(destination(true, nil, "/var/log", home) == Destination(path: "/var/log", isBrowserFolder: false))
    }

    @Test func dropHandsTheItemsOverOnce() {
        let target = TerminalDropTarget()
        var dropped: [[URL]] = []
        target.onDrop = { dropped.append($0) }
        let urls = [URL(fileURLWithPath: "/tmp/a")]
        _ = target.terminalDragEntered(urls)
        #expect(target.terminalPerformDrop(urls))
        #expect(dropped == [urls])
        #expect(target.hover == nil)
        #expect(!target.terminalPerformDrop([]))
        target.accepts = { false }
        #expect(target.terminalDragEntered(urls) == [])
        #expect(target.hover == nil)
        #expect(!target.terminalPerformDrop(urls))
        #expect(dropped.count == 1)
    }
}
