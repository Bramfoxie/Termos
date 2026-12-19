import AppKit
import ObjectiveC
import SwiftUI
import Testing
@testable import TermosDesign

@Suite("Confirmation window")
struct ConfirmationWindowTests {
    // Creating an NSWindow crashes the command-line test helper, so the
    // overrides are checked against NSWindow instead of an instance.
    @Test("The confirmation window overrides key and main capability")
    func capabilityOverrides() {
        let keySelector = #selector(getter: NSWindow.canBecomeKey)
        let mainSelector = #selector(getter: NSWindow.canBecomeMain)
        let keyBase = (class_getInstanceMethod(NSWindow.self, keySelector).map { method_getImplementation($0) })
        let mainBase = (class_getInstanceMethod(NSWindow.self, mainSelector).map { method_getImplementation($0) })
        let keyOverride = (class_getInstanceMethod(PrismConfirmationWindow.self, keySelector).map { method_getImplementation($0) })
        let mainOverride = (class_getInstanceMethod(PrismConfirmationWindow.self, mainSelector).map { method_getImplementation($0) })
        #expect(keyOverride != nil && keyOverride != keyBase)
        #expect(mainOverride != nil && mainOverride != mainBase)
    }

    @Test("Command-W and Command-M are swallowed, Command-Q asks for quit, keys pass")
    func keyActions() {
        #expect(PrismConfirmationWindow.keyAction(keyCode: 13, command: true) == .swallow)
        #expect(PrismConfirmationWindow.keyAction(keyCode: 46, command: true) == .swallow)
        #expect(PrismConfirmationWindow.keyAction(keyCode: 12, command: true) == .quit)
        #expect(PrismConfirmationWindow.keyAction(keyCode: 12, command: false) == .pass)
        #expect(PrismConfirmationWindow.keyAction(keyCode: 13, command: false) == .pass)
        #expect(PrismConfirmationWindow.keyAction(keyCode: 36, command: true) == .pass)
        #expect(PrismConfirmationWindow.keyAction(keyCode: 53, command: true) == .pass)
    }

    @Test("The confirmation root paints nothing outside the window corners")
    @MainActor func cornersAreClipped() {
        let root = PrismConfirmationWindowRoot(
            card: PrismConfirmationCard(title: "Delete?", actions: []),
            colorScheme: .light,
            accent: .violet,
            systemAccent: nil,
            reduceTransparencyOverride: nil,
            increasedContrastOverride: nil
        )
        let renderer = ImageRenderer(content: root)
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(width: 240, height: 180)
        let image = renderer.cgImage!
        let provider = image.dataProvider!
        let data = provider.data! as Data
        let bytesPerPixel = image.bitsPerPixel / 8
        func alpha(x: Int, y: Int) -> UInt8 {
            // CGImage rows run top to bottom here; y counts from the top row.
            data[(y * image.bytesPerRow) + x * bytesPerPixel + 3]
        }
        let right = image.width - 1
        let bottom = image.height - 1
        #expect(alpha(x: 0, y: 0) == 0)
        #expect(alpha(x: right, y: 0) == 0)
        #expect(alpha(x: 0, y: bottom) == 0)
        #expect(alpha(x: right, y: bottom) == 0)
        #expect(alpha(x: image.width / 2, y: image.height / 2) > 0)
    }

    @Test("The confirmation root draws with the accent it is given")
    @MainActor func rootFollowsTheAccent() {
        func pixels(_ accent: PrismAccent) -> Data {
            let root = PrismConfirmationWindowRoot(
                card: PrismConfirmationCard(title: "Delete?", actions: []),
                colorScheme: .light,
                accent: accent,
                systemAccent: nil,
                reduceTransparencyOverride: nil,
                increasedContrastOverride: nil
            )
            let renderer = ImageRenderer(content: root)
            renderer.scale = 1
            renderer.proposedSize = ProposedViewSize(width: 240, height: 180)
            return renderer.cgImage!.dataProvider!.data! as Data
        }
        #expect(pixels(.green) != pixels(.violet))
    }
}
