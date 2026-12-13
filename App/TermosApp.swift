import SwiftUI
import TermosApp

@main
struct TermosMain: App {
    @NSApplicationDelegateAdaptor private var delegate: TermosAppDelegate

    var body: some Scene {
        TermosScenes(environment: delegate.environment)
    }
}
