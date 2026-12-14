import AppKit
import SwiftUI
import Testing

@testable import TermosApp

@MainActor
@Suite("Auxiliary windows", .removesDefaultsSuites)
struct AuxiliaryWindowTests {
    private func window(_ frame: CGRect) -> NSWindow {
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func settingsWindowMovesToTheActiveSpace() async throws {
        let environment = try await makeEnvironment()
        let window = window(CGRect(x: 0, y: 0, width: 940, height: 680))
        #expect(!window.collectionBehavior.contains(.moveToActiveSpace))
        let host = NSHostingView(rootView: SettingsWindow(environment: environment)
            .environment(\.localizer, Localizer(language: .english)))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(window.collectionBehavior.contains(.moveToActiveSpace))
        window.contentView = nil
    }

    @Test func configureReplacesJoiningAllSpaces() {
        let window = window(CGRect(x: 0, y: 0, width: 200, height: 100))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        AuxiliaryWindowPlacer.configure(window)
        #expect(window.collectionBehavior.contains(.moveToActiveSpace))
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(!window.collectionBehavior.contains(.canJoinAllSpaces))
    }

    @Test func placementIsDueAfterClosingOrBeingLeftOnAnotherSpace() {
        var placement = AuxiliaryWindowPlacer.Placement()
        var answers: [Bool] = []
        answers.append(placement.windowBecameKey())
        answers.append(placement.windowBecameKey())
        placement.activeSpaceChanged(windowIsOnActiveSpace: true)
        answers.append(placement.windowBecameKey())
        placement.activeSpaceChanged(windowIsOnActiveSpace: false)
        answers.append(placement.windowBecameKey())
        placement.windowClosed()
        answers.append(placement.windowBecameKey())
        answers.append(placement.windowBecameKey())
        #expect(answers == [true, false, false, true, true, false])
    }

    @Test func originCentersOnTheAnchorInsideTheVisibleFrame() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 940, height: 680)
        let centered = AuxiliaryWindowPlacer.origin(
            for: size, centeredOn: CGRect(x: 200, y: 100, width: 1000, height: 700), within: visible)
        #expect(centered == CGPoint(x: 230, y: 110))
        let clamped = AuxiliaryWindowPlacer.origin(
            for: size, centeredOn: CGRect(x: 1100, y: 600, width: 400, height: 300), within: visible)
        #expect(clamped == CGPoint(x: 500, y: 220))
    }

    @Test func shownWindowIsCenteredOnItsAnchorOnlyWhenPlacementIsDue() {
        let anchor = window(CGRect(x: 300, y: 200, width: 1000, height: 700))
        let settings = window(CGRect(x: 2000, y: 1500, width: 400, height: 300))
        let notifications = NotificationCenter()
        let placer = AuxiliaryWindowPlacer(anchor: { _ in anchor })
        placer.attach(settings, notifications: notifications, workspace: NotificationCenter())
        let center = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)

        notifications.post(name: NSWindow.didBecomeKeyNotification, object: settings)
        #expect(CGPoint(x: settings.frame.midX, y: settings.frame.midY) == center)

        settings.setFrameOrigin(CGPoint(x: 10, y: 10))
        notifications.post(name: NSWindow.didBecomeKeyNotification, object: settings)
        #expect(settings.frame.origin == CGPoint(x: 10, y: 10))

        notifications.post(name: NSWindow.didBecomeKeyNotification, object: anchor)
        notifications.post(name: NSWindow.willCloseNotification, object: settings)
        notifications.post(name: NSWindow.didBecomeKeyNotification, object: settings)
        #expect(CGPoint(x: settings.frame.midX, y: settings.frame.midY) == center)
        #expect(settings.collectionBehavior.contains(.moveToActiveSpace))
    }
}
