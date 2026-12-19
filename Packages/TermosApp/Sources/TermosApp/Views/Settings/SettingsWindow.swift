import SwiftUI
import TermosDesign
import TermosStore

struct SettingsWindow: View {
    let environment: AppEnvironment
    @State private var search = ""
    @State private var placer = AuxiliaryWindowPlacer()
    @Environment(\.localizer) private var l

    private var pane: SettingsPane {
        get { environment.settingsNavigation.pane }
        nonmutating set { environment.settingsNavigation.pane = newValue }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 220)
            if SettingsNavigation.showsStoreProblem(for: pane, status: environment.recordStatus) {
                StoreUnavailableView(model: StoreUnavailableModel(status: environment.recordStatus))
            } else if pane == .backup, let service = environment.backup {
                BackupSettingsPane(
                    operations: .live(service: service, library: environment.library), environment: environment
                )
            } else {
                detail
            }
        }
        .frame(width: 940, height: 680)
        .background(AuxiliaryWindowReader(placer: placer))
        .background(WindowBackdrop(colors: [.violet, .teal], intensity: 0.7))
        .navigationTitle(Text(verbatim: l(pane.title)))
        .toolbar { ToolbarSpacer(.flexible) }
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }

    private var detail: some View {
        ScrollView {
            Group {
                switch pane {
                case .general: GeneralSettingsPane(settings: environment.settings)
                case .terminal: TerminalSettingsPane(settings: environment.settings)
                case .forwarding: ForwardingSettingsPane(environment: environment)
                case .aiAccess: AIAccessSettingsPane(environment: environment)
                case .security: SecuritySettingsPane(environment: environment)
                case .backup:
                    SettingsTitle(title: l(.backupTitle))
                    Text(verbatim: l(.backupErrorHostKeyStoreUnavailable))
                case .about: AboutSettingsPane()
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(pane)
    }

    private var visiblePanes: [SettingsPane] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return SettingsPane.allCases }
        return SettingsPane.allCases.filter { pane in
            (l(pane.title) + " " + l(pane.keywords)).localizedStandardContains(query)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            PrismSearchField(text: $search, prompt: l(.settingsSearchPrompt), clearLabel: l(.commonClear))
                .padding(.bottom, 10)
            ForEach(visiblePanes) { item in
                SidebarRow(l(item.title), icon: .symbol(item.systemImage), isSelected: pane == item) {
                    pane = item
                }
            }
            if visiblePanes.isEmpty {
                Text(verbatim: l(.settingsSearchEmpty))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 48)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.windowPanel, style: .continuous), level: .strong, shadow: .contact)
        .padding(PrismRadius.windowPanelInset)
        .ignoresSafeArea(.container, edges: .top)
        .onSubmit(of: .search) { if let first = visiblePanes.first { pane = first } }
    }
}

struct SettingsTitle<Trailing: View>: View {
    var title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center) {
            Text(verbatim: title)
                .prismText(.title)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing
        }
        .padding(.bottom, 22)
    }
}

extension SettingsTitle where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

struct SettingsSection<Content: View>: View {
    var title: String
    var note: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupLabel(title).padding(.bottom, 8)
            PrismGroup { content }
            if let note {
                Text(verbatim: note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.bottom, 22)
    }
}

struct SettingsHero<Trailing: View>: View {
    var systemImage: String
    /// Nil follows the accent.
    var colors: [HostColor]?
    var title: String
    var message: String
    /// Each figure is a counted phrase such as "20 secrets"; its first word is drawn large.
    var figures: [String] = []
    @ViewBuilder var trailing: Trailing
    @Environment(\.prismAppearance) private var appearance

    private var tile: (fill: [Color], glyph: Color) {
        if let colors { return (colors.map(\.color), .white) }
        // Violet keeps its two color gradient.
        if appearance.accent == .violet { return ([HostColor.violet.color, HostColor.blue.color], .white) }
        let accent = appearance.accent.lightSource(systemColor: appearance.systemAccent)
        return ([accent.color, accent.color], accent.contrastingInk.color)
    }

    var body: some View {
        GlassCard(padding: 22) {
            HStack(spacing: 20) {
                Image(systemName: systemImage)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(tile.glyph)
                    .frame(width: 64, height: 64)
                    .background {
                        RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous)
                            .fill(LinearGradient(colors: tile.fill, startPoint: .topLeading, endPoint: .bottomTrailing))
                    }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .prismText(.sectionHead)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: message)
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                ForEach(Array(figures.enumerated()), id: \.offset) { _, phrase in
                    let figure = Self.split(phrase)
                    HStack(spacing: 20) {
                        PrismHairline(.vertical).frame(height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: figure.value)
                                .font(.system(size: 22, weight: .bold).monospacedDigit())
                                .foregroundStyle(PrismColorToken.inkPrimary)
                            Text(verbatim: figure.label)
                                .font(PrismTextStyle.caption.font)
                                .foregroundStyle(PrismColorToken.inkSecondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                trailing
            }
        }
        .padding(.bottom, 24)
    }

    private static func split(_ phrase: String) -> (value: String, label: String) {
        guard let space = phrase.firstIndex(of: " ") else { return (phrase, "") }
        return (String(phrase[..<space]), String(phrase[phrase.index(after: space)...]))
    }
}

extension SettingsHero where Trailing == EmptyView {
    init(systemImage: String, colors: [HostColor]?, title: String, message: String, figures: [String]) {
        self.init(systemImage: systemImage, colors: colors, title: title, message: message, figures: figures) { EmptyView() }
    }
}

struct SettingsRow<Control: View>: View {
    var title: String
    var subtitle: String?
    var systemImage: String?
    @ViewBuilder var control: Control

    var body: some View {
        HStack(spacing: 12) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    Text(verbatim: subtitle)
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
        .accessibilityElement(children: .contain)
    }
}
