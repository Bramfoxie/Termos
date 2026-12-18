import AppKit
import ObjectiveC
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
}
