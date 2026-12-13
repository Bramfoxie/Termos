import SwiftUI
import TermosDesign
import TermosStore

struct HostEditorSheet: View {
    enum Tab: Hashable { case general, advanced }

    @Bindable var editor: HostEditorModel
    @Bindable var window: WindowModel
    @State private var tab = Tab.general
    @State private var identitySheet: IdentityEditorModel?
    @State private var confirmDelete = false
    @State private var reveal: SecretRevealModel?
    @Environment(\.localizer) private var l
    @Environment(\.prismAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss

    private var environment: AppEnvironment { window.environment }
    private var library: Library { environment.library }

    var body: some View {
        HStack(spacing: 0) {
            identityColumn.frame(width: 300)
            Rectangle().fill(PrismColorToken.hairline).frame(width: 0.5)
            formColumn
        }
        .frame(width: 980, height: 680)
        .background(PrismColorToken.sheetFill)
        .sheet(item: $identitySheet) { model in
            IdentityEditorSheet(editor: model) { saved in
                if let saved { editor.identityID = saved.id }
                identitySheet = nil
            }
        }
        .alert(Text(verbatim: l(.deleteHostTitle, editor.label)), isPresented: $confirmDelete) {
            Button(role: .destructive) {
                Task {
                    if await window.actions.deleteHost(editor.hostID) { dismiss() }
                }
            } label: { Text(verbatim: l(.commonDelete)) }
            Button(role: .cancel) {} label: { Text(verbatim: l(.commonCancel)) }
        } message: {
            Text(verbatim: l(.deleteHostMessage))
        }
        .onChange(of: editor.identityID, initial: true) { _, identity in
            reveal?.hideAll()
            reveal = identity.map { SecretRevealModel(identity: $0, environment: environment) }
        }
        .onDisappear { reveal?.hideAll() }
    }

    private var summary: HostSummary {
        HostSummary(
            id: editor.hostID.uuidString,
            name: editor.label.isEmpty ? l(.hostEditorUntitled) : editor.label,
            address: Presentation.address(host: editor.hostname.isEmpty ? "host" : editor.hostname, port: Int(editor.portText) ?? 22, user: editor.effectiveUsername),
            symbol: editor.symbol,
            color: editor.color
        )
    }

    private var identityColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) {
                    HostTile(symbol: editor.symbol, color: editor.color, size: 96)
                    Text(verbatim: summary.name)
                        .prismText(.sheetTitle)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(1)
                        .padding(.top, 20)
                    Text(verbatim: summary.address)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.top, 3)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
                GroupLabel(l(.hostEditorColor)).padding(.top, 26).padding(.bottom, 4)
                ColorSwatchPicker(selection: $editor.color, colors: Presentation.selectableColors, spacing: 4, colorName: l.colorName)
                GroupLabel(l(.hostEditorSymbol)).padding(.top, 18).padding(.bottom, 4)
                SymbolPickerGrid(selection: $editor.symbol, tint: editor.color, columns: 6, symbolName: l.symbolName)
                GroupLabel(l(.hostEditorPreview)).padding(.top, 18).padding(.bottom, 8)
                HostAppearancePreview(host: summary, lines: previewLines)
                    .frame(height: 112)
                Text(verbatim: l(.hostEditorPreviewNote))
                    .font(.system(size: 12))
                    .lineSpacing(2)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
                    .padding(.horizontal, 4)
            }
            .padding(EdgeInsets(top: 24, leading: 24, bottom: 20, trailing: 24))
        }
        .scrollIndicators(.never)
        .background {
            LinearGradient(colors: [editor.color.wash(0.2), editor.color.wash(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.55))
                .accessibilityHidden(true)
        }
    }

    private var previewLines: [AttributedString] {
        let palette = TerminalPalette.resolved(for: previewAppearance)
        let user = editor.effectiveUsername.isEmpty ? "user" : editor.effectiveUsername
        let name = editor.label.isEmpty ? "host" : editor.label
        let command = editor.startupCommand.isEmpty ? "uptime" : editor.startupCommand
        return [
            .colored([("\(user)@\(name)", palette.green), (":", palette.foreground), ("~", palette.blue), ("$ \(command)", palette.foreground)]),
        ]
    }

    private var previewAppearance: PrismAppearance {
        switch editor.palette ?? environment.settings.defaultPalette {
        case .night: .dark
        case .day: .light
        case .automatic: appearance
        }
    }

    private var formColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                Text(verbatim: editor.isNew ? l(.hostEditorNewTitle) : l(.hostEditorEditTitle))
                    .prismText(.heading)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                PrismSegmentedControl(selection: $tab, segments: [
                    PrismSegment(Tab.general, title: l(.hostEditorTabGeneral)),
                    PrismSegment(Tab.advanced, title: l(.hostEditorTabAdvanced)),
                ])
                .fixedSize()
                Spacer()
            }
            .padding(.horizontal, 24)
            .frame(height: 60)
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            ScrollView {
                Group {
                    switch tab {
                    case .general: generalTab
                    case .advanced: advancedTab
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            if let error = editor.error(.general) {
                Banner(.error, title: l(error))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            footer
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !editor.isNew {
                Button { confirmDelete = true } label: { Text(verbatim: l(.hostDelete)) }
                    .buttonStyle(.prismDestructive)
            }
            Spacer()
            Button { dismiss() } label: { Text(verbatim: l(.commonCancel)) }
                .buttonStyle(.prismSecondary)
                .keyboardShortcut(.cancelAction)
            Button {
                Task {
                    if await editor.save() != nil { dismiss() } else { focusFirstError() }
                }
            } label: { Text(verbatim: l(.commonSave)) }
                .buttonStyle(.prismPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(editor.isSaving)
        }
        .padding(.horizontal, 24)
        .frame(height: 64)
    }

    private func focusFirstError() {
        if editor.error(.username) != nil { tab = .advanced }
        if [HostEditorModel.Field.name, .address, .port, .jumpHost, .fontSize].contains(where: { editor.error($0) != nil }) {
            tab = .general
        }
    }

    private var generalTab: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                GroupLabel(l(.hostEditorConnection)).padding(.bottom, 8)
                PrismGroup {
                    FormRow(l(.hostEditorName), labelWidth: 84) {
                        PrismTextField(nil, text: $editor.label, prompt: "api-eu-1", error: editor.error(.name).map { l($0) }, labelWidth: nil)
                            .accessibilityLabel(Text(verbatim: l(.hostEditorName)))
                    }
                    FormRow(l(.hostEditorAddress), labelWidth: 84) {
                        PrismTextField(nil, text: $editor.hostname, prompt: "10.0.4.12", error: editor.error(.address).map { l($0) }, monospaced: true, labelWidth: nil)
                            .accessibilityLabel(Text(verbatim: l(.hostEditorAddress)))
                        PrismTextField(nil, text: $editor.portText, prompt: "22", monospaced: true, labelWidth: nil)
                            .frame(width: 64)
                            .accessibilityLabel(Text(verbatim: l(.hostEditorPort)))
                    }
                    if editor.error(.port) != nil {
                        inlineError(l(.storeErrorInvalidPort))
                    }
                    FormRow(l(.hostEditorJumpHost), labelWidth: 84) {
                        jumpHostMenu
                    }
                    if let error = editor.error(.jumpHost) {
                        inlineError(l(error))
                    }
                    FormRow(l(.hostEditorFolder), labelWidth: 84) {
                        folderMenu
                    }
                }
                GroupLabel(l(.hostEditorLogin)).padding(.top, 22).padding(.bottom, 8)
                loginGroup
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 0) {
                GroupLabel(l(.hostEditorTerminal)).padding(.bottom, 8)
                terminalGroup
                GroupLabel(l(.hostEditorStartupCommand)).padding(.top, 22).padding(.bottom, 8)
                PrismGroup {
                    HStack(spacing: 10) {
                        PromptGlyph()
                            .stroke(PrismColorToken.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                        TextField(text: $editor.startupCommand, prompt: Text(verbatim: l(.hostEditorStartupPrompt)).foregroundStyle(PrismColorToken.inkTertiary)) {
                            Text(verbatim: l(.hostEditorStartupCommand))
                        }
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                }
                GroupLabel(l(.hostEditorAI)).padding(.top, 22).padding(.bottom, 8)
                aiGroup
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func inlineError(_ text: String) -> some View {
        HStack(spacing: 6) {
            StatusGlyph(status: .failed, diameter: 8)
            Text(verbatim: text).font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(PrismColorToken.statusBadText)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var jumpHostMenu: some View {
        let selected = library.host(editor.jumpHostID)
        return PrismMenuField(accessibilityLabel: l(.hostEditorJumpHost)) {
            Button { editor.jumpHostID = nil } label: { Text(verbatim: l(.hostEditorNoJumpHost)) }
            Divider()
            ForEach(editor.jumpHostCandidates) { host in
                Button { editor.jumpHostID = host.id } label: { Text(verbatim: host.label) }
            }
        } label: {
            HStack(spacing: 8) {
                if let selected {
                    let item = Presentation.summary(for: selected, library: library)
                    HostTile(symbol: item.symbol, color: item.color, size: 20)
                    Text(verbatim: selected.label)
                } else {
                    Text(verbatim: l(.hostEditorNoJumpHost)).foregroundStyle(PrismColorToken.inkSecondary)
                }
            }
        }
    }

    private var folderMenu: some View {
        let selected = library.folder(editor.folderID)
        return PrismMenuField(accessibilityLabel: l(.hostEditorFolder)) {
            Button { editor.folderID = nil } label: { Text(verbatim: l(.hostNoFolder)) }
            Divider()
            ForEach(library.hostFolders) { folder in
                Button { editor.folderID = folder.id } label: { Text(verbatim: folder.name) }
            }
        } label: {
            HStack(spacing: 8) {
                if let selected {
                    FolderBadge(symbol: .system(selected.symbol), color: Presentation.folderColor(selected), size: 18)
                    Text(verbatim: selected.name)
                } else {
                    Text(verbatim: l(.hostNoFolder)).foregroundStyle(PrismColorToken.inkSecondary)
                }
            }
        }
    }

    private var loginGroup: some View {
        let identity = library.identity(editor.identityID)
        return PrismGroup {
            HStack(spacing: 12) {
                HostTile(symbol: identity?.kind == .agent ? .system("person.badge.key") : .person, color: identity == nil ? .slate : .indigo, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: identity?.name ?? l(.hostEditorNoIdentity))
                        .font(PrismTextStyle.bodyEmphasis.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: identity.map(identityDetail) ?? l(.hostEditorNoIdentityDetail))
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                }
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Menu {
                    ForEach(library.identities) { item in
                        Button { editor.identityID = item.id } label: {
                            Text(verbatim: item.username.isEmpty ? item.name : "\(item.name) (\(item.username))")
                        }
                    }
                    if !library.identities.isEmpty { Divider() }
                    Button { identitySheet = IdentityEditorModel(new: environment, suggestedName: editor.effectiveUsername) } label: {
                        Text(verbatim: l(.identityNew))
                    }
                    if let identity {
                        Button { identitySheet = IdentityEditorModel(editing: identity, environment: environment) } label: {
                            Text(verbatim: l(.identityEditNamed, identity.name))
                        }
                        Divider()
                        Button { editor.identityID = nil } label: { Text(verbatim: l(.hostEditorRemoveIdentity)) }
                    }
                } label: {
                    Text(verbatim: identity == nil ? l(.hostEditorChooseIdentity) : l(.hostEditorChangeIdentity))
                }
                .menuStyle(.button)
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            if let identity, let reveal {
                SecretRows(identity: identity, reveal: reveal)
            }
        }
    }

    private func identityDetail(_ identity: IdentitySnapshot) -> String {
        let count = library.hosts(using: identity.id).count
        return l(.identityHostsCount, count) + " \u{00B7} " + l.identityKindName(identity.kind)
    }

    private var terminalGroup: some View {
        let settings = environment.settings
        return PrismGroup {
            FormRow(l(.hostEditorFont), labelWidth: 84) {
                PrismMenuField(accessibilityLabel: l(.hostEditorFont)) {
                    Button { editor.fontFamily = nil } label: { Text(verbatim: l(.hostEditorDefaultValue, settings.fontFamily)) }
                    Divider()
                    ForEach(FontCatalog.monospacedFamilies, id: \.self) { family in
                        Button { editor.fontFamily = family } label: { Text(verbatim: family) }
                    }
                } label: {
                    Text(verbatim: editor.fontFamily ?? settings.fontFamily)
                        .lineLimit(1)
                        .foregroundStyle(editor.fontFamily == nil ? PrismColorToken.inkSecondary : PrismColorToken.inkPrimary)
                }
                PrismTextField(nil, text: $editor.fontSizeText, prompt: HostEditorModel.format(size: settings.fontSize), labelWidth: nil)
                    .frame(width: 64)
                    .accessibilityLabel(Text(verbatim: l(.hostEditorFontSize)))
            }
            if editor.error(.fontSize) != nil {
                inlineError(l(.storeErrorInvalidFontSize))
            }
            FormRow(l(.hostEditorPalette), labelWidth: 84) {
                HStack(spacing: 8) {
                    TerminalPaletteSwatch(palette: .night, isSelected: editor.palette == .night, accessibilityLabel: l(.paletteNight)) {
                        editor.palette = editor.palette == .night ? nil : .night
                    }
                    TerminalPaletteSwatch(palette: .day, isSelected: editor.palette == .day, accessibilityLabel: l(.paletteDay)) {
                        editor.palette = editor.palette == .day ? nil : .day
                    }
                }
                .padding(.vertical, 4)
            }
            HStack(spacing: 8) {
                Text(verbatim: paletteDescription)
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if editor.palette != nil {
                    Button { editor.palette = nil } label: { Text(verbatim: l(.hostEditorUseDefault)) }
                        .buttonStyle(.prismLink)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var paletteDescription: String {
        let choice = editor.palette ?? environment.settings.defaultPalette
        let text: String = switch choice {
        case .automatic: l(.paletteAutomaticDescription)
        case .night: l(.paletteNightDescription)
        case .day: l(.paletteDayDescription)
        }
        return editor.palette == nil ? l(.hostEditorFromSettings, text) : text
    }

    private var aiGroup: some View {
        PrismGroup {
            VStack(alignment: .leading, spacing: 0) {
                ToggleRow(l(.hostEditorAIVisible), systemImage: "sparkles", isOn: $editor.aiVisible)
                // ToggleRow does not wrap its subtitle, so this text is set below it.
                Text(verbatim: l(.hostEditorAIVisibleDetail))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 40)
                    .padding(.trailing, 12)
                    .padding(.bottom, 10)
            }
            if editor.aiVisible {
                VStack(alignment: .leading, spacing: 10) {
                    PrismSegmentedControl(
                        selection: $editor.aiConfirmation,
                        segments: [
                            PrismSegment(HostCommandConfirmation.followDefault, title: l(.aiPolicyShortDefault), accessibilityLabel: l(.aiPolicyDefault)),
                            PrismSegment(HostCommandConfirmation.alwaysConfirm, title: l(.aiPolicyShortConfirm), accessibilityLabel: l(.aiPolicyConfirm)),
                            PrismSegment(HostCommandConfirmation.neverConfirm, title: l(.aiPolicyShortAutoRun), accessibilityLabel: l(.aiPolicyAutoRun)),
                        ],
                        fillsWidth: true
                    )
                    Text(verbatim: aiPolicyNote)
                        .font(.system(size: 12))
                        .lineSpacing(2)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: l(.agentShowTabs))
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    PrismSegmentedControl(
                        selection: $editor.aiTab,
                        segments: [
                            PrismSegment(HostAITabVisibility.followDefault, title: l(.aiPolicyShortDefault), accessibilityLabel: l(.aiPolicyDefault)),
                            PrismSegment(HostAITabVisibility.on, title: l(.agentTabShow)),
                            PrismSegment(HostAITabVisibility.off, title: l(.agentTabHide)),
                        ],
                        fillsWidth: true
                    )
                    Text(verbatim: aiTabNote)
                        .font(.system(size: 12))
                        .lineSpacing(2)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
            }
        }
    }

    private var aiTabNote: String {
        let shows = switch editor.aiTab {
        case .followDefault: environment.settings.aiShowsTabs
        case .on: true
        case .off: false
        }
        return shows ? l(.agentTabShowNote) : l(.agentTabHideNote)
    }

    private var aiPolicyNote: String {
        let effective: AICommandConfirmation = switch editor.aiConfirmation {
        case .followDefault: environment.settings.aiConfirmation
        case .alwaysConfirm: .confirmEach
        case .neverConfirm: .autoRun
        }
        return effective == .confirmEach ? l(.aiPolicyConfirmNote) : l(.aiPolicyAutoRunNote)
    }

    private var advancedTab: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                GroupLabel(l(.hostEditorUserOverride)).padding(.bottom, 8)
                PrismGroup {
                    FormRow(l(.hostEditorUser), labelWidth: 84) {
                        PrismTextField(nil, text: $editor.usernameOverride, prompt: library.identity(editor.identityID)?.username ?? "root", error: editor.error(.username).map { l($0) }, monospaced: true, labelWidth: nil)
                            .accessibilityLabel(Text(verbatim: l(.hostEditorUser)))
                    }
                }
                Text(verbatim: l(.hostEditorUserOverrideNote))
                    .font(.system(size: 12))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .padding(.horizontal, 4)
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 0) {
                GroupLabel(l(.hostEditorDetails)).padding(.bottom, 8)
                if let host = library.host(editor.hostID) {
                    PrismGroup {
                        KeyValueRow(l(.hostEditorDetectedOS), value: host.detectedOS.isEmpty ? l(.hostEditorNotDetected) : host.detectedOS, keyWidth: 120)
                        KeyValueRow(l(.hostEditorCreated), value: host.createdAt.formatted(.dateTime.day().month().year().hour().minute().locale(l.locale)), keyWidth: 120)
                        KeyValueRow(l(.hostEditorLastConnected), value: host.lastConnectedAt.map { $0.formatted(.dateTime.day().month().year().hour().minute().locale(l.locale)) } ?? l(.hostNeverConnected), keyWidth: 120)
                    }
                } else {
                    PrismGroup {
                        KeyValueRow(l(.hostEditorDetectedOS), value: l(.hostEditorDetectedOnConnect), keyWidth: 120)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

struct SecretRows: View {
    let identity: IdentitySnapshot
    @Bindable var reveal: SecretRevealModel
    @Environment(\.localizer) private var l

    var body: some View {
        if identity.kind == .password, identity.hasSecret {
            row(.password, title: l(.secretPassword), systemImage: "lock", concealed: nil)
        }
        if identity.kind == .key, identity.hasSecret {
            row(.privateKey, title: keyTitle, systemImage: "key", concealed: identity.publicKeyFingerprint ?? l(.secretKeySaved))
        }
        if identity.kind == .key, identity.hasPassphrase {
            row(.passphrase, title: l(.secretPassphrase), systemImage: "lock", concealed: nil)
        }
        if identity.kind == .agent {
            KeyValueRow(l(.secretAgent), value: l(.secretAgentDetail))
        }
    }

    private var keyTitle: String {
        identity.keyType.map { l(.secretKeyTitle, $0) } ?? l(.secretPrivateKey)
    }

    @ViewBuilder
    private func row(_ secret: SecretRevealModel.Secret, title: String, systemImage: String, concealed: String?) -> some View {
        field(secret, title: title, systemImage: systemImage, concealed: concealed)
        if reveal.state(secret) == .failed(.accessDenied) {
            Button { Task { await reveal.reveal(secret, reason: l(.secretRevealReason, identity.name)) } } label: { Text(verbatim: l(.commonTryAgain)) }
                .buttonStyle(.prismLink)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
    }

    private func field(_ secret: SecretRevealModel.Secret, title: String, systemImage: String, concealed: String?) -> some View {
        SecretField(
            title,
            systemImage: systemImage,
            value: .constant(reveal.revealedValue(secret) ?? "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}"),
            isRevealed: reveal.isRevealed(secret),
            concealedText: concealed,
            footnote: footnote(secret),
            labels: SecretField.Labels(reveal: l(.secretReveal), hide: l(.secretHide), copy: l(.secretCopy)),
            onToggleReveal: { Task { await reveal.toggle(secret, reason: l(.secretRevealReason, identity.name)) } },
            onCopy: { Task { await reveal.copy(secret, reason: l(.secretCopyReason, identity.name)) } }
        )
        .disabled(reveal.state(secret) == .authenticating)
    }

    private func footnote(_ secret: SecretRevealModel.Secret) -> String? {
        switch reveal.state(secret) {
        case .hidden, .authenticating:
            return reveal.lastCopied == secret ? l(.secretCopiedNote) : nil
        case .revealed:
            return l(.secretRevealedNote)
        case .failed(let failure):
            switch failure {
            case .authenticationUnavailable: return l(.secretFailureNoAuth)
            case .authenticationFailed: return l(.secretFailureAuth)
            case .missing: return l(.storeErrorSecretMissing)
            case .accessDenied: return l(.storeErrorSecretAccessDenied)
            case .storeUnavailable: return l(.storeErrorSecretStoreUnavailable)
            case .readFailed: return l(.storeErrorSecretReadFailed)
            }
        }
    }
}

enum FontCatalog {
    @MainActor static let monospacedFamilies: [String] = {
        let manager = NSFontManager.shared
        let families = manager.availableFontFamilies.filter { family in
            guard let font = NSFont(name: family, size: 13) ?? manager.font(withFamily: family, traits: [], weight: 5, size: 13) else { return false }
            return font.isFixedPitch
        }
        var result = ["SF Mono"]
        for family in families.sorted() where family != "SF Mono" && !family.hasPrefix(".") {
            result.append(family)
        }
        return result
    }()

    /// SF Mono is not installed as a named family; apps reach it only through the monospaced system design.
    @MainActor static func font(family: String, size: Double) -> Font {
        if family == AppSettings.defaultFontFamily || NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) == nil {
            return .system(size: size, design: .monospaced)
        }
        return .custom(family, size: size)
    }
}
