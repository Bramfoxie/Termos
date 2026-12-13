import SwiftUI
import TermosDesign

struct TerminalScreen: View {
    @State private var tabs = Sample.tabs()
    @State private var selection: String? = "api-eu-1"

    var body: some View {
        MockFrame(windowFill: .terminalBackground) {
            ZStack(alignment: .topLeading) {
                HostGlow(color: .coral)
                terminalArea
                    .padding(.top, 56 + 16)
                    .padding(.leading, 28)
                TerminalStatusPill(items: ["deploy@10.0.4.12", "Ubuntu 24.04", "23 ms", "132 \u{00D7} 38"])
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 14)
                TrafficLights()
                    .padding(.leading, 20)
                    .padding(.top, 20)
                HStack(spacing: 8) {
                    TabStrip(
                        tabs: tabs,
                        selection: $selection,
                        labels: Sample.tabLabels,
                        onHome: {},
                        onNewTab: {},
                        onClose: { id in tabs.removeAll { $0.id == id } },
                        onMove: { from, to in
                            guard let source = tabs.firstIndex(where: { $0.id == from }),
                                  let target = tabs.firstIndex(where: { $0.id == to }) else { return }
                            tabs.move(fromOffsets: IndexSet(integer: source), toOffset: target > source ? target + 1 : target)
                        }
                    )
                    Spacer(minLength: 16)
                    ToolbarGroup {
                        PrismIconButton(systemImage: "arrow.left.arrow.right", accessibilityLabel: "Forwards", style: .toolbar, action: {})
                        PrismIconButton(systemImage: "arrow.up.arrow.down", accessibilityLabel: "Transfers", style: .toolbar, action: {})
                        PrismIconButton(systemImage: "sparkles", accessibilityLabel: "AI access", style: .toolbar, action: {})
                        PrismIconButton(systemImage: "sidebar.right", accessibilityLabel: "Inspector", style: .toolbar, action: {})
                    }
                }
                .padding(.leading, 84)
                .padding(.trailing, 16)
                .padding(.top, 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// Placeholder for the terminal view, which TermosTerminal renders.
    private var terminalArea: some View {
        VStack(alignment: .leading, spacing: 0) {
            FakeTerminalText(lines: FakeTerminal.session, fontSize: 13, lineHeight: 20)
            HStack(spacing: 0) {
                FakeTerminalText(lines: [[("[sudo] password for deploy: ", .fg)]], fontSize: 13, lineHeight: 20)
                TerminalCursor(color: .coral)
                InlineHintCapsule(
                    systemImage: "key",
                    text: Text(AttributedString("Saved password for ") + boldUser),
                    tint: .coral,
                    keys: ["\u{2325}", "\u{21A9}"],
                    actionTitle: "Fill",
                    dismissKey: "esc",
                    onAction: {}
                )
                .padding(.leading, 14)
            }
            .padding(.top, 6)
        }
    }

    private var boldUser: AttributedString {
        var text = AttributedString("deploy")
        text.font = .system(size: 12.5, weight: .bold)
        return text
    }
}
