import AppKit
import SwiftUI
import TermosDesign
import TermosSession
import TermosStore
import TermosTerminal
import Testing

@testable import TermosApp

@MainActor
@Suite("Sudo fill pill", .removesDefaultsSuites)
struct SudoFillPillTests {
    private func size(_ language: AppLanguage, login: String) -> CGSize {
        let view = SudoFillPill(login: login, tint: .coral, onFill: {}, onDismiss: {})
            .environment(\.localizer, Localizer(language: language))
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test(arguments: [AppLanguage.english, .russian])
    func pillKeepsItsHeightAndStaysNarrow(_ language: AppLanguage) {
        let normal = size(language, login: "deploy@api-eu-1")
        #expect(normal.height == 34)
        #expect(normal.width > 200 && normal.width <= 560)
        let long = size(language, login: String(repeating: "very-long-name", count: 12) + "@host")
        #expect(long.height == 34)
        #expect(long.width <= 560)
    }

    @Test func everyTabGetsAnOfferThatLeavesTabAloneWithoutPrompt() async throws {
        let environment = try await makeEnvironment(transport: HangingTransport())
        let host = try await addHost(environment, label: "api-eu-1")
        let window = WindowModel(environment: environment)
        let handle = window.openSession(.host(host.id))
        #expect(handle.sudoFill.current == nil)
        #expect(handle.terminal.onTab?() == false)
        window.requestClose(handle.id)
        window.confirmTabClose()
        #expect(handle.terminal.onTab == nil)
        await environment.sessions.shutdown(deadline: .seconds(1))
    }
}
