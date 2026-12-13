import SwiftUI
import TermosApp

@main
struct TermosMain: App {
    @State private var environment = AppEnvironment.live(launch: LaunchOptions(arguments: CommandLine.arguments))

    var body: some Scene {
        TermosScenes(environment: environment)
    }
}
