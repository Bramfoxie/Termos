import SwiftUI
import TermosDesign
import TermosStore

struct HostEditorSheet: View {
    @Bindable var editor: HostEditorModel
    @Bindable var window: WindowModel
    @State private var identitySheet: IdentityEditorModel?
    @State private var confirmDelete = false
    @State private var reveal: SecretRevealModel?
    @Environment(\.localizer) private var l
    @Environment(\.prismAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss

    private var environment: AppEnvironment { window.environment }
    private var library: Library { environment.library }

    var body: some View {
        EditorLayout(
            title: editor.isNew ? l(.hostEditorNewTitle) : l(.hostEditorEditTitle),
            subtitle: summary.address
        ) {
            HostTile(symbol: editor.symbol, color: editor.color, size: 40)
        } form: {
            HStack(spacing: 0) {
                identityColumn.frame(width: 296)
                PrismHairline(.vertical)
                formColumn
            }
        } footer: {
            footer
        }
        .frame(width: 920, height: 680)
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
                GroupLabel(l(.hostEditorColor)).padding(.bottom, PrismSpacing.s4)
                ColorSwatchPicker(selection: $editor.color, colors: Presentation.selectableColors, columns: 5, colorName: l.colorName)
                GroupLabel(l(.hostEditorSymbol)).padding(.top, 18).padding(.bottom, 4)
                SymbolPickerGrid(selection: $editor.symbol, tint: editor.color, columns: 6, symbolName: l.symbolName)
                GroupLabel(l(.hostEditorPreview)).padding(.top, 18).padding(.bottom, 8)
                HostAppearancePreview(host: summary, lines: previewLines)
                    .environment(\.colorScheme, previewAppearance.colorScheme)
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
            PrismSegmentedControl(selection: $editor.tab, segments: [
                PrismSegment(HostEditorModel.Tab.general, title: l(.hostEditorTabGeneral)),
                PrismSegment(HostEditorModel.Tab.terminal, title: l(.hostEditorTabTerminal)),
                PrismSegment(HostEditorModel.Tab.ai, title: l(.hostEditorTabAI)),
                PrismSegment(HostEditorModel.Tab.advanced, title: l(.hostEditorTabAdvanced)),
            ])
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(PrismSpacing.s12)
            .padding(.horizontal, PrismSpacing.s12)
            PrismHairline()
            ScrollView {
                Group {
                    switch editor.tab {
                    case .general: generalTab
                    case .terminal: terminalTab
                    case .ai: aiTab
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
            if editor.endpointChangedElsewhere {
                Banner(.warning, title: l(.hostEditorEndpointChanged))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if !editor.isNew {
            Button { confirmDelete = true } label: { Text(verbatim: l(.commonDelete)) }
                .buttonStyle(.prismDestructive)
        }
        Spacer()
        Button { dismiss() } label: { Text(verbatim: l(.commonCancel)) }
            .buttonStyle(.prismSecondary)
            .keyboardShortcut(.cancelAction)
        Button {
            Task {
                if await editor.save() != nil { dismiss() } else { editor.showFirstError() }
            }
        } label: { Text(verbatim: editor.isNew ? l(.commonCreate) : l(.commonSave)) }
            .buttonStyle(.prismPrimary)
            .keyboardShortcut(.defaultAction)
            .disabled(editor.isSaving)
    }

    private let labelWidth = EditorMetrics.labelWidth

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupLabel(l(.hostEditorConnection)).padding(.bottom, 8)
            PrismGroup {
                FormRow(l(.hostEditorName), labelWidth: labelWidth) {
                    PrismTextField(nil, text: $editor.label, prompt: "api-eu-1", error: editor.error(.name).map { l($0) }, labelWidth: nil)
                        .accessibilityLabel(Text(verbatim: l(.hostEditorName)))
                }
                FormRow(l(.hostEditorAddress), labelWidth: labelWidth) {
                    PrismTextField(nil, text: $editor.hostname, prompt: "10.0.4.12", error: editor.error(.address).map { l($0) }, monospaced: true, labelWidth: nil)
                        .accessibilityLabel(Text(verbatim: l(.hostEditorAddress)))
                    PrismTextField(nil, text: $editor.portText, prompt: "22", monospaced: true, labelWidth: nil)
                        .frame(width: 72)
                        .accessibilityLabel(Text(verbatim: l(.hostEditorPort)))
                }
                if editor.error(.port) != nil {
                    inlineError(l(.storeErrorInvalidPort))
                }
                FormRow(l(.hostEditorJumpHost), labelWidth: labelWidth) {
                    jumpHostMenu
                }
                if let error = editor.error(.jumpHost) {
                    inlineError(l(error))
                }
                FormRow(l(.hostEditorFolder), labelWidth: labelWidth) {
                    folderMenu
                }
            }
            GroupLabel(l(.hostEditorLogin)).padding(.top, 22).padding(.bottom, 8)
            loginGroup
        }
    }

    private var terminalTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupLabel(l(.hostEditorAppearance)).padding(.bottom, 8)
            terminalGroup
            GroupLabel(l(.hostEditorStartupCommand)).padding(.top, 22).padding(.bottom, 8)
            PrismTextField(nil, text: $editor.startupCommand, prompt: l(.hostEditorStartupPrompt), monospaced: true)
                .accessibilityLabel(Text(verbatim: l(.hostEditorStartupCommand)))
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
            FormRow(l(.hostEditorFont), labelWidth: labelWidth) {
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
                    .frame(width: 72)
                    .accessibilityLabel(Text(verbatim: l(.hostEditorFontSize)))
            }
            if editor.error(.fontSize) != nil {
                inlineError(l(.storeErrorInvalidFontSize))
            }
            FormRow(l(.hostEditorPalette), labelWidth: labelWidth) {
                VStack(alignment: .leading, spacing: PrismSpacing.s8) {
                    TerminalPalettePicker(selection: Binding(
                        get: { editor.palette ?? settings.defaultPalette },
                        set: { editor.palette = $0 }
                    ))
                    if editor.palette != nil {
                        Button { editor.palette = nil } label: { Text(verbatim: l(.hostEditorUseDefault)) }
                            .buttonStyle(.prismLink)
                    } else {
                        Text(verbatim: l(.hostEditorDefaultValue, l.paletteName(settings.defaultPalette)))
                            .prismText(.caption)
                            .foregroundStyle(PrismColorToken.inkSecondary)
                    }
                }
                .padding(.vertical, PrismSpacing.s4)
            }
        }
    }

    private var aiTab: some View {
        VStack(alignment: .leading, spacing: 0) {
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
            }
            if editor.aiVisible {
                GroupLabel(l(.aiConfirmationDefault)).padding(.top, 22).padding(.bottom, 8)
                PrismGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        PrismSegmentedControl(
                            selection: $editor.aiConfirmation,
                            segments: [
                                PrismSegment(HostCommandConfirmation.followDefault, title: l(.aiPolicyDefault)),
                                PrismSegment(HostCommandConfirmation.alwaysConfirm, title: l(.aiPolicyConfirm)),
                                PrismSegment(HostCommandConfirmation.neverConfirm, title: l(.aiPolicyAutoRun)),
                            ],
                            fillsWidth: true
                        )
                        .accessibilityLabel(Text(verbatim: l(.aiConfirmationDefault)))
                        note(aiPolicyNote)
                    }
                    .padding(12)
                }
                GroupLabel(l(.agentShowTabs)).padding(.top, 22).padding(.bottom, 8)
                PrismGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        PrismSegmentedControl(
                            selection: $editor.aiTab,
                            segments: [
                                PrismSegment(HostAITabVisibility.followDefault, title: l(.aiPolicyDefault)),
                                PrismSegment(HostAITabVisibility.on, title: l(.agentTabShow)),
                                PrismSegment(HostAITabVisibility.off, title: l(.agentTabHide)),
                            ],
                            fillsWidth: true
                        )
                        .accessibilityLabel(Text(verbatim: l(.agentShowTabs)))
                        note(aiTabNote)
                    }
                    .padding(12)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12))
            .lineSpacing(2)
            .foregroundStyle(PrismColorToken.inkTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var aiTabNote: String {
        AIPresentation.hostTabNote(editor.aiTab, default: environment.settings.aiShowsTabs, localizer: l)
    }

    private var aiPolicyNote: String {
        AIPresentation.hostConfirmationNote(editor.aiConfirmation, default: environment.settings.aiConfirmation, localizer: l)
    }

    private var advancedTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupLabel(l(.hostEditorUserOverride)).padding(.bottom, 8)
            PrismGroup {
                FormRow(l(.hostEditorUser), labelWidth: labelWidth) {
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
            GroupLabel(l(.hostEditorDetails)).padding(.top, 22).padding(.bottom, 8)
            PrismGroup {
                if let host = library.host(editor.hostID) {
                    KeyValueRow(l(.hostEditorDetectedOS), value: host.detectedOS.isEmpty ? l(.hostEditorNotDetected) : host.detectedOS, keyWidth: 160)
                    KeyValueRow(l(.hostEditorCreated), value: host.createdAt.formatted(.dateTime.day().month().year().hour().minute().locale(l.locale)), keyWidth: 160)
                    KeyValueRow(l(.hostEditorLastConnected), value: host.lastConnectedAt.map { $0.formatted(.dateTime.day().month().year().hour().minute().locale(l.locale)) } ?? l(.hostNeverConnected), keyWidth: 160)
                } else {
                    KeyValueRow(l(.hostEditorDetectedOS), value: l(.hostEditorDetectedOnConnect), keyWidth: 160)
                }
            }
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
