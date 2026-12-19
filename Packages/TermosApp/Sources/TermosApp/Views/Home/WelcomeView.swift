import SwiftUI
import TermosDesign
import TermosStore

/// Home before the first host: the app mark, quick connect and three ways to start.
struct WelcomeView: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        ScreenScaffold {
            TopBar { _ in
                EmptyView()
            } trailing: { presentation in
                NewHostButton(window: window, presentation: presentation)
            }
        } content: {
            ScrollView {
                VStack(spacing: 0) {
                    StorageWarningBanner()
                        .frame(maxWidth: 720)
                        .padding(.bottom, 24)
                    EmptyState(title: l(.welcomeTitle), message: l(.welcomeMessage), mark: .prompt, markSize: 104)
                    QuickConnectView(window: window)
                        .frame(maxWidth: 560)
                        .padding(.top, 32)
                    HStack(alignment: .top, spacing: 16) {
                        startCard(
                            symbol: .rack, color: .coral,
                            title: l(.welcomeAddHostTitle), message: l(.welcomeAddHostMessage),
                            action: l(.toolbarNewHost), primary: true
                        ) { window.newHost() }
                        startCard(
                            symbol: .system("key"), color: .teal,
                            title: l(.welcomeKeysTitle), message: l(.welcomeKeysMessage),
                            action: l(.welcomeKeysAction), primary: false
                        ) { window.newKey() }
                        startCard(
                            symbol: .system("folder"), color: nil,
                            title: l(.welcomeFoldersTitle), message: l(.welcomeFoldersMessage),
                            action: l(.sidebarNewFolder), primary: false
                        ) { window.newFolder() }
                    }
                    .frame(maxWidth: 740)
                    .padding(.top, 40)
                }
                .screenContentInsets(bottom: 40)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func startCard(symbol: HostSymbol, color: HostColor?, title: String, message: String, action: String, primary: Bool, perform: @escaping () -> Void) -> some View {
        GlassCard(padding: 18) {
            VStack(alignment: .leading, spacing: 0) {
                HostTile(symbol: symbol, color: color, size: 36)
                Text(verbatim: title)
                    .prismText(.cardTitle)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .padding(.top, 14)
                Text(verbatim: message)
                    .font(PrismTextStyle.callout.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                Spacer(minLength: 16)
                Button(action: perform) { Text(verbatim: action) }
                    .buttonStyle(.prism(primary ? .primary : .secondary, size: .small))
            }
            .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
        }
    }
}
