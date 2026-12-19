import SwiftUI
import TermosDesign
import TermosStore

struct HostEditorSheet: View {
    @Bindable var editor: HostEditorModel
    @Bindable var window: WindowModel
    @State private var keySheet: KeyEditorModel?
    @State private var reveal: SecretRevealModel?
    @State private var showsTypedPassword = false
    @FocusState private var menuFocused: Bool
    @Environment(\.localizer) private var l
    @Environment(\.prismAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings

    private var environment: AppEnvironment { window.environment }
    private var library: Library { environment.library }

    private let fieldWidth: CGFloat = 280

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar.frame(width: 212)
                PrismHairline(.vertical)
                pane
            }
            .frame(maxHeight: .infinity)
            PrismHairline()
            HStack(spacing: PrismSpacing.s8) { footer }
                .padding(.horizontal, PrismSpacing.s24)
                .frame(height: 64)
        }
        .background(PrismColorToken.sheetFill)
        .frame(width: 860, height: 640)
        .sheet(item: $keySheet) { model in
            KeyEditorSheet(editor: model) { saved in
                if let saved {
                    editor.keyID = saved.id
                    editor.authMethod = .key
                }
                keySheet = nil
            }
        }
        .onAppear {
            if !editor.isNew { reveal = SecretRevealModel(owner: .host(editor.hostID), environment: environment) }
        }
        .onDisappear { reveal?.hideAll() }
    }


    private var summary: HostSummary {
        HostSummary(
            id: editor.hostID.uuidString,
            name: editor.label.isEmpty ? l(.hostEditorUntitled) : editor.label,
            address: Presentation.address(host: editor.hostname.isEmpty ? "host" : editor.hostname, port: Int(editor.portText) ?? 22, user: editor.username),
            symbol: editor.symbol,
            color: editor.color
        )
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: PrismSpacing.s12) {
                HostTile(symbol: editor.symbol, color: editor.color, size: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: summary.name)
                        .prismText(.bodyEmphasis)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    if !editor.hostname.isEmpty {
                        Text(verbatim: summary.address)
                            .prismText(.caption)
                            .foregroundStyle(PrismColorToken.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 14)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(HostEditorModel.Tab.allCases, id: \.self) { tab in
                    SidebarRow(
                        title(of: tab), icon: .symbol(symbol(of: tab)),
                        trailing: editor.hasErrors(on: tab) ? .attention("!") : .none,
                        isSelected: editor.tab == tab
                    ) { editor.tab = tab }
                    .focusable(false)
                    .prismFocusRing(menuFocused && editor.tab == tab, in: RoundedRectangle(cornerRadius: PrismRadius.sidebarItem, style: .continuous))
                }
            }
            // One focus stop behind the rows: rows inside a focused view would all read
            // isFocused as true and each draw a focus ring.
            .background {
                Color.clear
                    .focusable()
                    .focused($menuFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.upArrow) { editor.moveTab(by: -1); return .handled }
                    .onKeyPress(.downArrow) { editor.moveTab(by: 1); return .handled }
            }
            .accessibilityElement(children: .contain)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }

    private func title(of tab: HostEditorModel.Tab) -> String {
        switch tab {
        case .general: l(.hostEditorTabGeneral)
        case .login: l(.hostEditorLogin)
        case .appearance: l(.hostEditorAppearance)
        case .terminal: l(.hostEditorTabTerminal)
        case .ai: l(.hostEditorTabAI)
        case .advanced: l(.hostEditorTabAdvanced)
        }
    }

    private func symbol(of tab: HostEditorModel.Tab) -> String {
        switch tab {
        case .general: "server.rack"
        case .login: "person.badge.key"
        case .appearance: "paintpalette"
        case .terminal: "terminal"
        case .ai: "sparkles"
        case .advanced: "gearshape"
        }
    }


    private var pane: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsTitle(title: title(of: editor.tab))
                    switch editor.tab {
                    case .general: generalPane
                    case .login: loginPane
                    case .appearance: appearancePane
                    case .terminal: terminalPane
                    case .ai: aiPane
                    case .advanced: advancedPane
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 22)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(editor.tab)
            if let error = editor.error(.general) {
                Banner(.error, title: l(error))
                    .padding(.horizontal, 28)
                    .padding(.bottom, 10)
            }
            if editor.endpointChangedElsewhere {
                Banner(.warning, title: l(.hostEditorEndpointChanged))
                    .padding(.horizontal, 28)
                    .padding(.bottom, 10)
            }
        }
    }

    private func field(
        _ title: String, text: Binding<String>, prompt: String, error: StoreError?, monospaced: Bool = false,
        isSecure: Bool = false
    ) -> some View {
        PrismTextField(nil, text: text, prompt: prompt, error: error.map { l($0) }, monospaced: monospaced, labelWidth: nil, isSecure: isSecure)
            .frame(width: fieldWidth)
            .accessibilityLabel(Text(verbatim: title))
    }

    private func inlineError(_ text: String) -> some View {
        HStack(spacing: 6) {
            StatusGlyph(status: .failed, diameter: 8)
            Text(verbatim: text).font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(PrismColorToken.statusBadText)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }


    private var generalPane: some View {
        SettingsSection(title: l(.hostEditorConnection)) {
            SettingsRow(title: l(.hostEditorName), subtitle: l(.hostEditorNameNote)) {
                field(l(.hostEditorName), text: $editor.label, prompt: "api-eu-1", error: editor.error(.name))
            }
            SettingsRow(title: l(.hostEditorAddress), subtitle: l(.hostEditorAddressNote)) {
                HStack(spacing: PrismSpacing.s8) {
                    PrismTextField(nil, text: $editor.hostname, prompt: "10.0.4.12", error: editor.error(.address).map { l($0) }, monospaced: true, labelWidth: nil)
                        .accessibilityLabel(Text(verbatim: l(.hostEditorAddress)))
                    PrismTextField(nil, text: $editor.portText, prompt: "22", monospaced: true, labelWidth: nil)
                        .frame(width: 64)
                        .accessibilityLabel(Text(verbatim: l(.hostEditorPort)))
                }
                .frame(width: fieldWidth)
            }
            if editor.error(.port) != nil {
                inlineError(l(.storeErrorInvalidPort))
            }
            SettingsRow(title: l(.hostEditorJumpHost), subtitle: l(.hostEditorJumpHostNote)) {
                jumpHostMenu.frame(width: fieldWidth)
            }
            if let error = editor.error(.jumpHost) {
                inlineError(l(error))
            }
            SettingsRow(title: l(.hostEditorFolder)) {
                folderMenu.frame(width: fieldWidth)
            }
            if !editor.sections.isEmpty {
                SettingsRow(title: l(.hostEditorSection)) {
                    sectionMenu.frame(width: fieldWidth)
                }
            }
            if let error = editor.error(.folder) {
                inlineError(l(error))
            }
        }
    }

    private var sectionMenu: some View {
        let selected = editor.sections.first { $0.id == editor.sectionID }
        return PrismMenuField(accessibilityLabel: l(.hostEditorSection)) {
            Button { editor.sectionID = nil } label: { Text(verbatim: l(.hostNoSection)) }
            Divider()
            ForEach(editor.sections) { section in
                Button { editor.sectionID = section.id } label: { Text(verbatim: section.title) }
            }
        } label: {
            if let selected {
                Text(verbatim: selected.title)
            } else {
                Text(verbatim: l(.hostNoSection)).foregroundStyle(PrismColorToken.inkSecondary)
            }
        }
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


    private var loginPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(title: l(.hostEditorLogin)) {
                SettingsRow(title: l(.hostEditorUser), subtitle: l(.hostEditorUserNote)) {
                    field(l(.hostEditorUser), text: $editor.username, prompt: "root", error: editor.error(.username), monospaced: true)
                }
                SettingsRow(title: l(.hostEditorMethod), subtitle: methodNote) {
                    methodMenu.frame(width: fieldWidth)
                }
            }
            switch editor.authMethod {
            case .password: passwordSection
            case .key: keySection
            case .ask, .agent: EmptyView()
            }
        }
    }

    private var methodNote: String {
        switch editor.authMethod {
        case .ask: l(.hostEditorMethodAskNote)
        case .password: l(.hostEditorMethodPasswordNote)
        case .key: l(.hostEditorMethodKeyNote)
        case .agent: l(.hostEditorMethodAgentNote)
        }
    }

    private var methodMenu: some View {
        PrismMenuField(accessibilityLabel: l(.hostEditorMethod)) {
            ForEach(HostAuthMethod.allCases, id: \.self) { method in
                Button { editor.authMethod = method } label: { Text(verbatim: l.authMethodName(method)) }
            }
        } label: {
            Label {
                Text(verbatim: l.authMethodName(editor.authMethod))
            } icon: {
                Image(systemName: methodSymbol(editor.authMethod))
                    .foregroundStyle(PrismColorToken.accent)
            }
        }
    }

    private func methodSymbol(_ method: HostAuthMethod) -> String {
        switch method {
        case .ask: "questionmark.circle"
        case .password: "lock"
        case .key: "key"
        case .agent: "person.badge.key"
        }
    }

    private var storageNote: String {
        switch environment.secretStatus {
        case .keychain: l(.secretStorageKeychain)
        case .loginKeychain: l(.secretStorageLoginKeychain)
        case .temporary: l(.secretStorageMemory)
        }
    }

    private var passwordSection: some View {
        SettingsSection(title: l(.hostEditorPassword), note: storageNote) {
            SettingsRow(title: l(.hostEditorPassword), subtitle: passwordNote) {
                passwordControl.frame(width: fieldWidth)
            }
            if let error = editor.error(.password) {
                inlineError(l(error))
            }
            if editor.hasSavedPassword || editor.isRemovingSavedPassword || passwordFootnote != nil {
                HStack(spacing: PrismSpacing.s12) {
                    if let passwordFootnote {
                        Text(verbatim: passwordFootnote)
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if reveal?.state(.password) == .failed(.accessDenied) {
                        Button { Task { await reveal?.reveal(.password, reason: l(.secretRevealReason, editor.label)) } } label: {
                            Text(verbatim: l(.commonTryAgain))
                        }
                        .buttonStyle(.prismLink)
                    }
                    Spacer(minLength: 0)
                    if editor.isRemovingSavedPassword {
                        Button { editor.removesSavedPassword = false } label: { Text(verbatim: l(.hostEditorPasswordRemoveUndo)) }
                            .buttonStyle(.prismSecondary)
                    } else if editor.hasSavedPassword {
                        Button {
                            reveal?.hideAll()
                            showsTypedPassword = false
                            editor.newPassword = ""
                            editor.removesSavedPassword = true
                        } label: { Text(verbatim: l(.hostEditorPasswordRemove)) }
                            .buttonStyle(.prismDestructive)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
    }

    private var passwordNote: String {
        if editor.isRemovingSavedPassword { return l(.hostEditorPasswordRemoved) }
        if editor.hasSavedPassword { return l(.hostEditorPasswordReplaceNote) }
        return editor.isCopyWithoutPassword ? l(.hostEditorPasswordNotCopied) : l(.hostEditorPasswordNone)
    }

    private var revealedPassword: String? { reveal?.revealedValue(.password) }

    /// The saved password while it is revealed and nothing is typed, otherwise the typed one.
    private var passwordText: Binding<String> {
        Binding(
            get: { editor.newPassword.isEmpty ? (revealedPassword ?? "") : editor.newPassword },
            set: { editor.newPassword = $0 == revealedPassword ? "" : $0 }
        )
    }

    private var passwordControl: some View {
        let typed = !editor.newPassword.isEmpty
        let shown = typed ? showsTypedPassword : revealedPassword != nil
        return HStack(spacing: PrismSpacing.s8) {
            PrismTextField(
                nil, text: passwordText,
                prompt: editor.hasSavedPassword ? String(repeating: "\u{2022}", count: 10) : l(.hostEditorPasswordPrompt),
                error: editor.error(.password).map { l($0) }, monospaced: true, labelWidth: nil,
                isSecure: !shown, showsErrorText: false
            )
            .accessibilityLabel(Text(verbatim: l(.hostEditorPassword)))
            if typed || editor.hasSavedPassword {
                PrismIconButton(
                    systemImage: shown ? "eye.slash" : "eye",
                    accessibilityLabel: shown ? l(.secretHide) : l(.secretReveal),
                    isActive: shown
                ) {
                    if typed {
                        showsTypedPassword.toggle()
                    } else {
                        Task { await reveal?.toggle(.password, reason: l(.secretRevealReason, editor.label)) }
                    }
                }
                .disabled(reveal?.state(.password) == .authenticating)
            }
            if editor.hasSavedPassword, !typed {
                PrismIconButton(systemImage: "doc.on.doc", accessibilityLabel: l(.secretCopy)) {
                    Task { await reveal?.copy(.password, reason: l(.secretCopyReason, editor.label)) }
                }
                .disabled(reveal?.state(.password) == .authenticating)
            }
        }
    }

    private var passwordFootnote: String? {
        guard editor.hasSavedPassword, editor.newPassword.isEmpty, let reveal else { return nil }
        return reveal.note(for: .password, localizer: l)
    }

    private var keySection: some View {
        let key = library.key(editor.keyID)
        return SettingsSection(title: l(.hostEditorKey)) {
            SettingsRow(title: l(.hostEditorKey), subtitle: key.map(keyDetail) ?? l(.hostEditorKeyNone)) {
                keyMenu(key).frame(width: fieldWidth)
            }
            if let error = editor.error(.key) {
                inlineError(l(error))
            }
            HStack(spacing: PrismSpacing.s16) {
                Spacer()
                Button { keySheet = KeyEditorModel(new: environment, suggestedName: editor.label) } label: {
                    Label { Text(verbatim: l(.hostEditorKeyNew)) } icon: { Image(systemName: "plus") }
                }
                .buttonStyle(.prismLink)
                Button { environment.settingsNavigation.open(.security) { openSettings() } } label: {
                    Text(verbatim: l(.hostEditorKeyManage))
                }
                .buttonStyle(.prismLink)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private func keyMenu(_ key: KeySnapshot?) -> some View {
        PrismMenuField(accessibilityLabel: l(.hostEditorKey)) {
            ForEach(library.keys) { item in
                Button { editor.keyID = item.id } label: { Text(verbatim: item.name) }
            }
        } label: {
            Text(verbatim: key?.name ?? l(.hostEditorKeyNone))
                .lineLimit(1)
                .foregroundStyle(key == nil ? PrismColorToken.inkSecondary : PrismColorToken.inkPrimary)
        }
    }

    private func keyDetail(_ key: KeySnapshot) -> String {
        let count = library.hosts(using: key.id).count
        return [key.keyType, l(.keyHostsCount, count)].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }


    private var appearancePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(title: l(.hostEditorColor)) {
                ColorSwatchPicker(selection: $editor.color, colors: Presentation.selectableColors, columns: 10, colorName: l.colorName)
                    .padding(12)
            }
            SettingsSection(title: l(.hostEditorSymbol)) {
                SymbolPickerGrid(selection: $editor.symbol, tint: editor.color, columns: 10, symbolName: l.symbolName)
                    .padding(12)
            }
            SettingsSection(title: l(.hostEditorPreview), note: l(.hostEditorPreviewNote)) {
                HostAppearancePreview(host: summary, lines: previewLines)
                    .environment(\.colorScheme, previewAppearance.colorScheme)
                    .frame(height: 112)
                    .padding(12)
            }
        }
    }

    private var previewLines: [AttributedString] {
        let palette = TerminalPalette.resolved(for: previewAppearance)
        let user = editor.username.isEmpty ? "user" : editor.username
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


    private var terminalPane: some View {
        let settings = environment.settings
        return VStack(alignment: .leading, spacing: 0) {
            SettingsSection(title: l(.hostEditorFont)) {
                SettingsRow(title: l(.hostEditorFont), subtitle: editor.fontFamily == nil ? l(.hostEditorDefaultValue, settings.fontFamily) : nil) {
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
                    .frame(width: fieldWidth)
                }
                SettingsRow(title: l(.hostEditorFontSize), subtitle: editor.fontSizeText.isEmpty ? l(.hostEditorDefaultValue, HostEditorModel.format(size: settings.fontSize)) : nil) {
                    PrismTextField(nil, text: $editor.fontSizeText, prompt: HostEditorModel.format(size: settings.fontSize), labelWidth: nil)
                        .frame(width: 72)
                        .accessibilityLabel(Text(verbatim: l(.hostEditorFontSize)))
                }
                if editor.error(.fontSize) != nil {
                    inlineError(l(.storeErrorInvalidFontSize))
                }
            }
            SettingsSection(title: l(.hostEditorPalette)) {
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
                .padding(12)
            }
            SettingsSection(title: l(.hostEditorStartupCommand), note: l(.hostEditorStartupPrompt)) {
                PrismTextField(nil, text: $editor.startupCommand, prompt: "tmux attach", monospaced: true)
                    .accessibilityLabel(Text(verbatim: l(.hostEditorStartupCommand)))
                    .padding(12)
            }
        }
    }


    private var aiPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(title: l(.hostEditorTabAI)) {
                SettingsRow(title: l(.hostEditorAIVisible), subtitle: l(.hostEditorAIVisibleDetail), systemImage: "sparkles") {
                    Toggle("", isOn: $editor.aiVisible)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel(Text(verbatim: l(.hostEditorAIVisible)))
                }
            }
            if editor.aiVisible {
                SettingsSection(title: l(.aiConfirmationDefault), note: aiPolicyNote) {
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
                    .padding(12)
                }
                SettingsSection(title: l(.agentShowTabs), note: aiTabNote) {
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
                    .padding(12)
                }
            }
        }
    }

    private var aiTabNote: String {
        AIPresentation.hostTabNote(editor.aiTab, default: environment.settings.aiShowsTabs, localizer: l)
    }

    private var aiPolicyNote: String {
        AIPresentation.hostConfirmationNote(editor.aiConfirmation, default: environment.settings.aiConfirmation, localizer: l)
    }


    private var advancedPane: some View {
        SettingsSection(title: l(.hostEditorDetails)) {
            if let host = library.host(editor.hostID) {
                SettingsRow(title: l(.hostEditorDetectedOS)) {
                    value(host.detectedOS.isEmpty ? l(.hostEditorNotDetected) : host.detectedOS)
                }
                SettingsRow(title: l(.hostEditorCreated)) {
                    value(host.createdAt.formatted(.dateTime.day().month().year().hour().minute().locale(l.locale)))
                }
                SettingsRow(title: l(.hostEditorLastConnected)) {
                    value(host.lastConnectedAt.map { $0.formatted(.dateTime.day().month().year().hour().minute().locale(l.locale)) } ?? l(.hostNeverConnected))
                }
            } else {
                SettingsRow(title: l(.hostEditorDetectedOS)) { value(l(.hostEditorDetectedOnConnect)) }
            }
        }
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text)
            .font(PrismTextStyle.body.font)
            .foregroundStyle(PrismColorToken.inkSecondary)
            .textSelection(.enabled)
    }


    @ViewBuilder
    private var footer: some View {
        if !editor.isNew, let host = library.host(editor.hostID) {
            Button {
                dismiss()
                window.pendingDeletion = .host(host)
            } label: { Text(verbatim: l(.commonDelete)) }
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
}
