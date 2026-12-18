import SwiftUI
import TermosDesign
import TermosStore
import UniformTypeIdentifiers

struct IdentityEditorSheet: View {
    @Bindable var editor: IdentityEditorModel
    let onDone: (IdentitySnapshot?) -> Void

    @State private var pastedKey = ""
    @State private var isImportingFile = false
    @State private var reveal: SecretRevealModel?
    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        EditorLayout(
            title: editor.isNew ? l(.identityEditorNewTitle) : l(.identityEditorEditTitle),
            subtitle: l(.identityEditorSubtitle)
        ) {
            HostTile(symbol: editor.kind == .agent ? .system("person.badge.key") : .person, color: .indigo, size: 40)
        } form: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel(l(.identityEditorDetails)).padding(.bottom, 8)
                    PrismGroup {
                        FormRow(l(.identityEditorName), labelWidth: EditorMetrics.labelWidth) {
                            PrismTextField(nil, text: $editor.name, prompt: l(.identityEditorNamePrompt), error: editor.error(.name).map { l($0) }, labelWidth: nil)
                                .accessibilityLabel(Text(verbatim: l(.identityEditorName)))
                        }
                        FormRow(l(.identityEditorUser), labelWidth: EditorMetrics.labelWidth) {
                            PrismTextField(nil, text: $editor.username, prompt: "deploy", error: editor.error(.username).map { l($0) }, monospaced: true, labelWidth: nil)
                                .accessibilityLabel(Text(verbatim: l(.identityEditorUser)))
                        }
                    }
                    GroupLabel(l(.identityEditorMethod)).padding(.top, 20).padding(.bottom, 8)
                    PrismSegmentedControl(selection: $editor.kind, segments: [
                        PrismSegment(IdentityKind.key, title: l(.identityKindKey), systemImage: "key"),
                        PrismSegment(IdentityKind.password, title: l(.identityKindPassword), systemImage: "lock"),
                        PrismSegment(IdentityKind.agent, title: l(.identityKindAgent), systemImage: "person.badge.key"),
                    ], fillsWidth: true)
                    Group {
                        switch editor.kind {
                        case .password: passwordSection
                        case .key: keySection
                        case .agent: agentSection
                        }
                    }
                    .padding(.top, 14)
                    if editor.kind != .agent, !(editor.kind == .password && editor.asksEveryTime) {
                        Text(verbatim: storageNote)
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                    }
                    if let original = editor.original, let reveal, original.kind == editor.kind, original.hasSecret || original.hasPassphrase {
                        GroupLabel(l(.identityEditorSaved)).padding(.top, 20).padding(.bottom, 8)
                        PrismGroup { SecretRows(identity: original, reveal: reveal) }
                    }
                    if !editor.isNew {
                        usage.padding(.top, 20)
                    }
                    if let error = editor.error(.general) {
                        Banner(.error, title: l(error)).padding(.top, 16)
                    }
                }
                .padding(24)
            }
        } footer: {
            footer
        }
        .frame(width: 540, height: 640)
        .fileImporter(isPresented: $isImportingFile, allowedContentTypes: [.data, .item], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                await editor.importKey(from: url)
            }
        }
        .onAppear {
            if let original = editor.original, let environment {
                reveal = SecretRevealModel(identity: original.id, environment: environment)
            }
        }
        .onDisappear { reveal?.hideAll() }
    }

    private var storageNote: String {
        switch environment?.secretStatus ?? .keychain {
        case .keychain: l(.identityEditorStorageKeychain)
        case .loginKeychain: l(.identityEditorStorageLoginKeychain)
        case .temporary: l(.identityEditorStorageMemory)
        }
    }

    private var passwordSection: some View {
        PrismGroup {
            ToggleRow(
                l(.identityEditorAskEveryTime),
                subtitle: editor.asksEveryTime ? l(.identityEditorAskEveryTimeNote) : nil,
                isOn: $editor.asksEveryTime
            )
            if !editor.asksEveryTime {
                FormRow(l(.secretPassword), labelWidth: EditorMetrics.labelWidth) {
                    PrismTextField(
                        nil, text: $editor.password,
                        prompt: editor.hasSavedSecret ? l(.identityEditorPasswordKeep) : l(.identityEditorPasswordPrompt),
                        error: editor.error(.password).map { l($0) },
                        monospaced: true, isSecure: true
                    )
                    .accessibilityLabel(Text(verbatim: l(.secretPassword)))
                }
            }
        }
    }

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch editor.keyState {
            case .imported(let info):
                PrismGroup {
                    SummaryRow(
                        l(.identityEditorKeyReady, info.keyType),
                        detail: info.fingerprint,
                        systemImage: "key.fill",
                        color: .green,
                        horizontalPadding: PrismSpacing.s12
                    ) {
                        Button { editor.clearImportedKey(); pastedKey = "" } label: { Text(verbatim: l(.identityEditorKeyReplace)) }
                            .buttonStyle(.prism(.secondary, size: .small))
                    }
                }
                if info.isEncrypted {
                    passphraseField(required: true)
                }
            case .importing:
                PrismGroup {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: l(.identityEditorKeyChecking)).foregroundStyle(PrismColorToken.inkSecondary)
                        Spacer()
                    }
                    .padding(12)
                }
            case .empty, .failed:
                VStack(alignment: .leading, spacing: 6) {
                    PrismTextArea(
                        text: $pastedKey,
                        prompt: editor.hasSavedSecret ? l(.identityEditorKeyKeep) : l(.identityEditorKeyPrompt),
                        accessibilityLabel: l(.identityEditorKeyPaste),
                        error: editor.error(.key).map { l($0) },
                        monospaced: true
                    )
                        .onChange(of: pastedKey) { _, text in
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.hasPrefix("-----BEGIN"), trimmed.contains("-----END") {
                                Task { await editor.importKey(text: text) }
                            }
                        }
                    HStack(spacing: 8) {
                        Button { isImportingFile = true } label: {
                            Label { Text(verbatim: l(.identityEditorKeyChoose)) } icon: { Image(systemName: "folder") }
                        }
                        .buttonStyle(.prism(.secondary, size: .small))
                        if !pastedKey.isEmpty {
                            Button { Task { await editor.importKey(text: pastedKey) } } label: { Text(verbatim: l(.identityEditorKeyCheck)) }
                                .buttonStyle(.prism(.secondary, size: .small))
                        }
                        Spacer()
                        Text(verbatim: l(.identityEditorKeyTypes))
                            .font(.system(size: 11.5))
                            .foregroundStyle(PrismColorToken.inkTertiary)
                    }
                }
                if editor.hasSavedSecret, editor.original?.hasPassphrase == true {
                    passphraseField(required: false)
                }
            }
        }
    }

    private func passphraseField(required: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PrismGroup {
                FormRow(l(.secretPassphrase), labelWidth: EditorMetrics.labelWidth) {
                    PrismTextField(
                        nil, text: $editor.passphrase,
                        prompt: editor.hasSavedPassphrase && !required ? l(.identityEditorPassphraseKeep) : l(.identityEditorPassphrasePrompt),
                        error: editor.error(.passphrase).map { l($0) },
                        monospaced: true, isSecure: true
                    )
                    .accessibilityLabel(Text(verbatim: l(.secretPassphrase)))
                }
                if !required, editor.original?.hasPassphrase == true {
                    ToggleRow(l(.identityEditorPassphraseRemove), isOn: $editor.removePassphrase)
                }
            }
            Text(verbatim: l(.identityEditorPassphraseNote))
                .font(.system(size: 11.5))
                .foregroundStyle(PrismColorToken.inkTertiary)
        }
    }

    private var agentSection: some View {
        PrismGroup {
            SummaryRow(l(.secretAgent), detail: l(.identityEditorAgentNote), systemImage: "person.badge.key", color: .teal, detailLineLimit: 2, horizontalPadding: PrismSpacing.s12) { EmptyView() }
        }
    }

    private var usage: some View {
        let hosts = editor.hostsUsingIdentity
        return VStack(alignment: .leading, spacing: 8) {
            GroupLabel(l(.identityHostsCount, hosts.count))
            if !hosts.isEmpty {
                Text(verbatim: hosts.map(\.label).formatted(.list(type: .and).locale(l.locale)))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        Spacer()
        Button { onDone(nil) } label: { Text(verbatim: l(.commonCancel)) }
            .buttonStyle(.prismSecondary)
            .keyboardShortcut(.cancelAction)
        Button {
            Task {
                if let saved = await editor.save() { onDone(saved) }
            }
        } label: { Text(verbatim: editor.isNew ? l(.commonCreate) : l(.commonSave)) }
            .buttonStyle(.prismPrimary)
            .keyboardShortcut(.defaultAction)
            .disabled(editor.isSaving || editor.keyState == .importing)
    }
}
