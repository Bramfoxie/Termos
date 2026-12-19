import SwiftUI
import TermosDesign
import TermosStore

struct SecuritySettingsPane: View {
    let environment: AppEnvironment
    @State private var model: KeysViewModel
    @State private var actions: LibraryActions
    @State private var editor: KeyEditorModel?
    @State private var pendingDeletion: KeySnapshot?
    @State private var pendingPasswordDeletion: SavedPasswordSnapshot?
    @Environment(\.localizer) private var l

    init(environment: AppEnvironment) {
        self.environment = environment
        _model = State(initialValue: KeysViewModel(environment: environment))
        _actions = State(initialValue: LibraryActions(environment: environment))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsSecurity))
            hero
            if case .temporary(let reason) = model.secretStatus, reason != .isolatedRun {
                Banner(.warning, title: l(.storageSecretsTemporaryTitle), message: reason == .keychainUnavailable ? l(.storageSecretsUnavailableMessage) : l(.storageSecretsFailedMessage))
                    .padding(.bottom, 22)
            }
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 0) {
                    keysSection
                    if !model.savedPasswords.isEmpty {
                        savedPasswordsSection
                    }
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSection(title: l(.securitySecretsHandling)) {
                        SettingsRow(title: l(.securityRevealGate), systemImage: "touchid") { valueText(l(.securityRevealGateValue)) }
                        SettingsRow(title: l(.securityRevealHide), systemImage: "eye.slash") { valueText(l(.securitySeconds, SecretRevealModel.revealDuration.components.seconds)) }
                        SettingsRow(title: l(.securityClipboardClear), systemImage: "doc.on.clipboard") { valueText(l(.securitySeconds, ClipboardGuard.clearDelay.components.seconds)) }
                    }
                    SettingsSection(title: l(.securityHostKeys), note: l(.securityHostKeysNote)) {
                        SummaryRow(
                            l(.securityHostKeysTitle), detail: l(.securityHostKeysDetail),
                            systemImage: "checkmark.shield", color: .green,
                            detailLineLimit: 2, horizontalPadding: PrismSpacing.s12
                        ) { EmptyView() }
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(item: $editor) { editor in
            KeyEditorSheet(editor: editor) { _ in self.editor = nil }
        }
        .prismConfirmation(
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            title: pendingDeletion.map { l(.deleteKeyTitle, $0.name) } ?? "",
            message: pendingDeletion.map { deletionMessage($0) } ?? "",
            details: pendingDeletion.map { model.hosts(using: $0.id).map(\.label) } ?? [],
            actions: [.init(l(.commonDelete), role: .destructive) {
                if let pendingDeletion { Task { await actions.deleteKey(pendingDeletion.id) } }
            }],
            cancelTitle: l(.commonCancel)
        ) { pendingDeletion = nil }
        .prismConfirmation(
            isPresented: Binding(get: { pendingPasswordDeletion != nil }, set: { if !$0 { pendingPasswordDeletion = nil } }),
            title: pendingPasswordDeletion.map { l(.deleteSavedPasswordTitle, $0.name) } ?? "",
            message: l(.deleteSavedPasswordMessage),
            details: [],
            actions: [.init(l(.commonDelete), role: .destructive) {
                if let pendingPasswordDeletion { Task { await actions.deleteSavedPassword(pendingPasswordDeletion.id) } }
            }],
            cancelTitle: l(.commonCancel)
        ) { pendingPasswordDeletion = nil }
        .failureAlert(Binding(get: { actions.failure }, set: { actions.failure = $0 }), localizer: l)
    }

    private var hero: some View {
        let secrets = model.passwordCount + model.keyCount + model.passphraseCount
        let status = model.secretStatus
        let isPersistent = status.isPersistent
        return SettingsHero(
            systemImage: isPersistent ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
            colors: isPersistent ? [.green, .teal] : [.amber, .orange],
            title: heroTitle(status),
            message: heroMessage(status),
            figures: [
                l(.securitySecretsFigure, secrets),
                l(.securityKeysFigure, model.keys.count),
            ]
        )
    }

    private func heroTitle(_ status: SecretStorageStatus) -> String {
        switch status {
        case .keychain: l(.securityHeroKeychainTitle)
        case .loginKeychain: l(.securityHeroLoginKeychainTitle)
        case .temporary: l(.securityHeroTemporaryTitle)
        }
    }

    private func heroMessage(_ status: SecretStorageStatus) -> String {
        switch status {
        case .keychain: l(.securityHeroKeychainMessage)
        case .loginKeychain: l(.securityHeroLoginKeychainMessage)
        case .temporary: l(.securityHeroTemporaryMessage)
        }
    }

    private var storedWhere: String {
        switch model.secretStatus {
        case .keychain: l(.securityStoredKeychain)
        case .loginKeychain: l(.securityStoredLoginKeychain)
        case .temporary: l(.securityStoredMemory)
        }
    }

    private var keysSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                GroupLabel(l(.securityKeys))
                Spacer()
                Button { editor = KeyEditorModel(new: environment) } label: {
                    Label { Text(verbatim: l(.securityAddKey)) } icon: { Image(systemName: "plus") }
                }
                .buttonStyle(.prismLink)
            }
            .padding(.bottom, 8)
            PrismGroup {
                SummaryRow(
                    storedWhere,
                    detail: l(.securitySecretCounts, model.passwordCount, model.keyCount, model.passphraseCount),
                    systemImage: "lock.fill",
                    color: .slate,
                    horizontalPadding: PrismSpacing.s12
                ) { EmptyView() }
                if model.keys.isEmpty {
                    PanelEmptyState(systemImage: "person.badge.key", title: l(.securityNoKeysTitle), message: l(.securityNoKeysMessage))
                        .padding(12)
                }
                ForEach(model.keys) { key in
                    keyRow(key)
                }
            }
            Text(verbatim: l(.securityKeysNote))
                .font(.system(size: 11.5))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, 4)
        }
        .padding(.bottom, 22)
    }

    private func keyRow(_ key: KeySnapshot) -> some View {
        let hosts = model.hosts(using: key.id)
        let detail = [key.keyType, l(.keyHostsCount, hosts.count)]
            .compactMap { $0 }
            .joined(separator: " \u{00B7} ")
        return HStack(spacing: 12) {
            HostTile(symbol: .system("key"), color: .indigo, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: key.name)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                Text(verbatim: detail)
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            PrismIconButton(systemImage: "pencil", accessibilityLabel: l(.keyEditNamed, key.name), diameter: 26) {
                editor = KeyEditorModel(editing: key, environment: environment)
            }
            PrismIconButton(systemImage: "trash", accessibilityLabel: l(.keyDeleteNamed, key.name), diameter: 26) {
                pendingDeletion = key
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { editor = KeyEditorModel(editing: key, environment: environment) }
        .contextMenu {
            Button { editor = KeyEditorModel(editing: key, environment: environment) } label: { Text(verbatim: l(.keyEdit)) }
            Divider()
            Button(role: .destructive) { pendingDeletion = key } label: { Text(verbatim: l(.keyDelete)) }
        }
        .accessibilityElement(children: .contain)
    }

    private var savedPasswordsSection: some View {
        SettingsSection(title: l(.securitySavedPasswords), note: l(.securitySavedPasswordsNote)) {
            ForEach(model.savedPasswords) { entry in
                SavedPasswordRow(entry: entry, environment: environment) { pendingPasswordDeletion = entry }
            }
        }
    }

    private func valueText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(PrismTextStyle.body.font)
            .foregroundStyle(PrismColorToken.inkSecondary)
            .fixedSize()
    }

    private func deletionMessage(_ key: KeySnapshot) -> String {
        let hosts = model.hosts(using: key.id)
        if hosts.isEmpty { return l(.deleteKeyMessage) }
        return l(.deleteKeyMessageHosts, hosts.count)
    }
}

/// A saved password that no host uses, with show, copy and delete.
private struct SavedPasswordRow: View {
    let entry: SavedPasswordSnapshot
    let environment: AppEnvironment
    let onDelete: () -> Void
    @State private var reveal: SecretRevealModel?
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                HostTile(symbol: .system("ellipsis.rectangle"), color: .blue, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: entry.name)
                        .font(PrismTextStyle.bodyEmphasis.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(1)
                    if !entry.username.isEmpty {
                        Text(verbatim: entry.username)
                            .font(PrismTextStyle.caption.font.monospaced())
                            .foregroundStyle(PrismColorToken.inkTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                PrismIconButton(systemImage: "trash", accessibilityLabel: l(.securitySavedPasswordDelete, entry.name), diameter: 26) {
                    onDelete()
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            if entry.hasSecret, let reveal {
                SecretRows(content: .password(name: entry.name), reveal: reveal)
            }
        }
        .accessibilityElement(children: .contain)
        .onAppear { reveal = SecretRevealModel(owner: .savedPassword(entry.id), environment: environment) }
        .onDisappear { reveal?.hideAll() }
    }
}
