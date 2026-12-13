import SwiftUI
import TermosAI
import TermosCore
import TermosSFTP
import TermosSSH
import TermosStore
import TermosTerminal

@main
struct TermosApp: App {
    var body: some Scene {
        WindowGroup {
            Color.clear
                .frame(minWidth: 900, minHeight: 600)
        }
    }
}
