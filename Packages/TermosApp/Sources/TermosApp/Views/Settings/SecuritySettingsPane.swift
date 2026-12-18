import SwiftUI
import TermosDesign
import TermosStore

struct SecuritySettingsPane: View {
    let environment: AppEnvironment
    @State private var model: IdentitiesViewModel
    @State private var actions: LibraryActions
    @State private var editor: IdentityEditorModel?
    @State private var pendingDeletion: IdentitySnapshot?
    @Environment(\.localizer) private var l

    init(environment: AppEnvironment) {
        self.environment = environment
        _model = State(initialValue: IdentitiesViewModel(environment: environment))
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
                    identitiesSection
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
            IdentityEditorSheet(editor: editor) { _ in self.editor = nil }
        }
        .alert(
            Text(verbatim: pendingDeletion.map { l(.deleteIdentityTitle, $0.name) } ?? ""),
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            presenting: pendingDeletion
        ) { identity in
            Button(role: .destructive) {
                Task { await actions.deleteIdentity(identity.id) }
            } label: { Text(verbatim: l(.commonDelete)) }
            Button(role: .cancel) {} label: { Text(verbatim: l(.commonCancel)) }
        } message: { identity in
            Text(verbatim: deletionMessage(identity))
        }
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
                l(.securityIdentitiesFigure, model.identities.count),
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

    private var identitiesSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                GroupLabel(l(.securityIdentities))
                Spacer()
                Button { editor = IdentityEditorModel(new: environment) } label: {
                    Label { Text(verbatim: l(.securityAddIdentity)) } icon: { Image(systemName: "plus") }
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
                if model.identities.isEmpty {
                    PanelEmptyState(systemImage: "person.badge.key", title: l(.securityNoIdentitiesTitle), message: l(.securityNoIdentitiesMessage))
                        .padding(12)
                }
                ForEach(model.identities) { identity in
                    identityRow(identity)
                }
            }
            Text(verbatim: l(.securityIdentitiesNote))
                .font(.system(size: 11.5))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, 4)
        }
        .padding(.bottom, 22)
    }

    private func identityRow(_ identity: IdentitySnapshot) -> some View {
        let hosts = model.hosts(using: identity.id)
        let detail = [identity.username.isEmpty ? nil : identity.username, l.identityKindName(identity.kind), l(.identityHostsCount, hosts.count)]
            .compactMap { $0 }
            .joined(separator: " \u{00B7} ")
        return HStack(spacing: 12) {
            HostTile(symbol: identity.kind == .agent ? .system("person.badge.key") : identity.kind == .key ? .system("key") : .system("lock"), color: identity.kind == .key ? .indigo : identity.kind == .password ? .blue : .teal, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: identity.name)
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
            PrismIconButton(systemImage: "pencil", accessibilityLabel: l(.identityEditNamed, identity.name), diameter: 26) {
                editor = IdentityEditorModel(editing: identity, environment: environment)
            }
            PrismIconButton(systemImage: "trash", accessibilityLabel: l(.identityDeleteNamed, identity.name), diameter: 26) {
                pendingDeletion = identity
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { editor = IdentityEditorModel(editing: identity, environment: environment) }
        .contextMenu {
            Button { editor = IdentityEditorModel(editing: identity, environment: environment) } label: { Text(verbatim: l(.identityEdit)) }
            Divider()
            Button(role: .destructive) { pendingDeletion = identity } label: { Text(verbatim: l(.identityDelete)) }
        }
        .accessibilityElement(children: .contain)
    }

    private func valueText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(PrismTextStyle.body.font)
            .foregroundStyle(PrismColorToken.inkSecondary)
            .fixedSize()
    }

    private func deletionMessage(_ identity: IdentitySnapshot) -> String {
        let hosts = model.hosts(using: identity.id)
        if hosts.isEmpty { return l(.deleteIdentityMessage) }
        let names = hosts.map(\.label).formatted(.list(type: .and).locale(l.locale))
        return l(.deleteIdentityMessageHosts, hosts.count) + "\n" + names
    }
}
