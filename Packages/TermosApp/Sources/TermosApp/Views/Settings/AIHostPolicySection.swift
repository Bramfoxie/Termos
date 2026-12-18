import SwiftUI
import TermosDesign
import TermosStore

/// What agents may do on each host: visibility, confirmation and tab. Hidden hosts are
/// listed too, so they can be switched on here.
struct AIHostPolicySection: View {
    static let searchThreshold = 8
    private static let choiceWidth: CGFloat = 138
    private static let switchWidth: CGFloat = 52

    let environment: AppEnvironment
    let model: AIAccessModel
    @State private var search = ""
    @Environment(\.localizer) private var l
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let hosts = environment.library.hosts
        let shown = Self.matching(hosts, search)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                GroupLabel(l(.agentHostsTitle))
                Spacer()
                if !hosts.isEmpty {
                    Text(verbatim: l(.agentHostsVisibleCount, hosts.filter(\.aiVisible).count, hosts.count))
                        .font(PrismTextStyle.caption.font.monospacedDigit())
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize()
                        .padding(.horizontal, 4)
                }
            }
            .padding(.bottom, 8)
            if hosts.count > Self.searchThreshold {
                PrismSearchField(text: $search, prompt: l(.agentHostsSearchPrompt), clearLabel: l(.commonClear))
                    .padding(.bottom, 8)
            }
            list(hosts: hosts, shown: shown)
            if let error = model.policyError {
                note(error, color: PrismColorToken.statusBadText)
            }
            note(l(.agentHostsNote), color: PrismColorToken.inkTertiary)
        }
        .padding(.bottom, 22)
    }

    static func matching(_ hosts: [HostSnapshot], _ search: String) -> [HostSnapshot] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return hosts }
        return hosts.filter { $0.label.localizedStandardContains(query) || $0.hostname.localizedStandardContains(query) }
    }

    private func list(hosts: [HostSnapshot], shown: [HostSnapshot]) -> some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
        return VStack(spacing: 0) {
            if hosts.isEmpty {
                PanelEmptyState(systemImage: "server.rack", title: l(.hostsEmptyTitle), message: l(.agentNoHostsMessage))
                    .padding(12)
            } else if shown.isEmpty {
                PanelEmptyState(systemImage: "magnifyingglass", title: l(.hostsNoMatchTitle), message: l(.hostsNoMatchMessage, search))
                    .padding(12)
            } else {
                columnHeader
                LazyVStack(spacing: 0) {
                    ForEach(shown) { host in
                        hairline
                        row(host)
                    }
                }
            }
        }
        .background(shape.fill(PrismColorToken.field))
        .overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
        .clipShape(shape)
    }

    private var hairline: some View {
        PrismHairline()
    }

    private var columnHeader: some View {
        HStack(spacing: 10) {
            Text(verbatim: l(.agentHostsColumnHost)).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: l(.agentHostsColumnCommands)).frame(width: Self.choiceWidth, alignment: .leading)
            Text(verbatim: l(.agentHostsColumnTab)).frame(width: Self.choiceWidth, alignment: .leading)
            Text(verbatim: l(.agentHostsColumnVisible)).frame(width: Self.switchWidth, alignment: .trailing)
        }
        .font(PrismTextStyle.caption.font)
        .foregroundStyle(PrismColorToken.inkTertiary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .accessibilityHidden(true)
    }

    private func row(_ host: HostSnapshot) -> some View {
        let summary = Presentation.summary(for: host, library: environment.library)
        return HStack(spacing: 10) {
            Button { edit(host.id) } label: {
                HStack(spacing: 10) {
                    HostTile(symbol: summary.symbol, color: summary.color, size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: host.label)
                            .font(PrismTextStyle.bodyEmphasis.font)
                            .foregroundStyle(host.aiVisible ? PrismColorToken.inkPrimary : PrismColorToken.inkTertiary)
                        Text(verbatim: host.hostname)
                            .font(PrismTextStyle.monoCaption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: l(.hostEdit)))
            .frame(maxWidth: .infinity, alignment: .leading)
            confirmationMenu(host)
            tabMenu(host)
            Toggle(isOn: Binding(get: { host.aiVisible }, set: { value in Task { await model.setVisible(value, host: host.id) } })) {
                EmptyView()
            }
            .toggleStyle(PrismSwitchToggleStyle())
            .fixedSize()
            .frame(width: Self.switchWidth, alignment: .trailing)
            .accessibilityLabel(Text(verbatim: l(.agentVisibleToggle, host.label)))
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 46)
        .accessibilityElement(children: .contain)
    }

    private func edit(_ host: UUID) {
        environment.hostEdits.ask(host, mainWindows: environment.sessions.windowIDs) {
            openWindow(id: MainWindowID.value)
        }
    }

    /// A hidden host keeps the column empty, so the switches stay in line.
    @ViewBuilder
    private func confirmationMenu(_ host: HostSnapshot) -> some View {
        choice(visible: host.aiVisible) {
            Menu {
                Picker(selection: Binding(get: { host.aiConfirmation }, set: { value in Task { await model.setConfirmation(value, host: host.id) } })) {
                    ForEach(HostCommandConfirmation.allCases, id: \.self) { value in
                        Text(verbatim: AIPresentation.confirmationName(value, localizer: l)).tag(value)
                    }
                } label: { EmptyView() }
                .pickerStyle(.inline)
            } label: {
                Text(verbatim: AIPresentation.confirmationName(host.aiConfirmation, localizer: l))
            }
            .accessibilityLabel(Text(verbatim: l(.aiConfirmationDefault)))
            .accessibilityValue(Text(verbatim: AIPresentation.confirmationName(host.aiConfirmation, localizer: l)))
        }
    }

    @ViewBuilder
    private func tabMenu(_ host: HostSnapshot) -> some View {
        choice(visible: host.aiVisible) {
            Menu {
                Picker(selection: Binding(get: { host.aiTab }, set: { value in Task { await model.setTab(value, host: host.id) } })) {
                    ForEach(HostAITabVisibility.allCases, id: \.self) { value in
                        Text(verbatim: AIPresentation.tabName(value, localizer: l)).tag(value)
                    }
                } label: { EmptyView() }
                .pickerStyle(.inline)
            } label: {
                Text(verbatim: AIPresentation.tabName(host.aiTab, localizer: l))
            }
            .accessibilityLabel(Text(verbatim: l(.agentShowTabs)))
            .accessibilityValue(Text(verbatim: AIPresentation.tabName(host.aiTab, localizer: l)))
        }
    }

    private func choice(visible: Bool, @ViewBuilder menu: () -> some View) -> some View {
        Group {
            if visible {
                menu()
                    .menuStyle(.button)
                    .buttonStyle(.prism(.secondary, size: .small))
                    .fixedSize()
            } else {
                Color.clear.frame(height: 1)
            }
        }
        .frame(width: Self.choiceWidth, alignment: .leading)
    }

    private func note(_ text: String, color: PrismColorToken) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
            .padding(.horizontal, 4)
    }
}
