import SwiftUI
import TermosDesign
import TermosStore
import UniformTypeIdentifiers

struct KeyEditorSheet: View {
    @Bindable var editor: KeyEditorModel
    let onDone: (KeySnapshot?) -> Void

    @State private var pastedKey = ""
    @State private var isImportingFile = false
    @State private var reveal: SecretRevealModel?
    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        EditorLayout(
            title: editor.isNew ? l(.keyEditorNewTitle) : l(.keyEditorEditTitle),
            subtitle: l(.keyEditorSubtitle)
        ) {
            HostTile(symbol: .system("key"), color: .indigo, size: 40)
        } form: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel(l(.keyEditorDetails)).padding(.bottom, 8)
                    PrismGroup {
                        FormRow(l(.keyEditorName), labelWidth: EditorMetrics.labelWidth) {
                            PrismTextField(nil, text: $editor.name, prompt: l(.keyEditorNamePrompt), error: editor.error(.name).map { l($0) }, labelWidth: nil)
                                .accessibilityLabel(Text(verbatim: l(.keyEditorName)))
                        }
                    }
                    GroupLabel(l(.keyEditorKeyPaste)).padding(.top, 20).padding(.bottom, 8)
                    keySection
                    Text(verbatim: storageNote)
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                    if let original = editor.original, let reveal, original.hasPrivateKey {
                        GroupLabel(l(.keyEditorSaved)).padding(.top, 20).padding(.bottom, 8)
                        PrismGroup { SecretRows(content: .key(original), reveal: reveal) }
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
                reveal = SecretRevealModel(owner: .key(original.id), environment: environment)
            }
        }
        .onDisappear { reveal?.hideAll() }
    }

    private var storageNote: String {
        switch environment?.secretStatus ?? .keychain {
        case .keychain: l(.secretStorageKeychain)
        case .loginKeychain: l(.secretStorageLoginKeychain)
        case .temporary: l(.secretStorageMemory)
        }
    }

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch editor.keyState {
            case .imported(let info):
                PrismGroup {
                    SummaryRow(
                        l(.keyEditorKeyReady, info.keyType),
                        detail: info.fingerprint,
                        systemImage: "key.fill",
                        color: .green,
                        horizontalPadding: PrismSpacing.s12
                    ) {
                        Button { editor.clearImportedKey(); pastedKey = "" } label: { Text(verbatim: l(.keyEditorKeyReplace)) }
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
                        Text(verbatim: l(.keyEditorKeyChecking)).foregroundStyle(PrismColorToken.inkSecondary)
                        Spacer()
                    }
                    .padding(12)
                }
            case .empty, .failed:
                VStack(alignment: .leading, spacing: 6) {
                    PrismTextArea(
                        text: $pastedKey,
                        prompt: editor.hasSavedKey ? l(.keyEditorKeyKeep) : l(.keyEditorKeyPrompt),
                        accessibilityLabel: l(.keyEditorKeyPaste),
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
                            Label { Text(verbatim: l(.keyEditorKeyChoose)) } icon: { Image(systemName: "folder") }
                        }
                        .buttonStyle(.prism(.secondary, size: .small))
                        if !pastedKey.isEmpty {
                            Button { Task { await editor.importKey(text: pastedKey) } } label: { Text(verbatim: l(.keyEditorKeyCheck)) }
                                .buttonStyle(.prism(.secondary, size: .small))
                        }
                        Spacer()
                        Text(verbatim: l(.keyEditorKeyTypes))
                            .font(.system(size: 11.5))
                            .foregroundStyle(PrismColorToken.inkTertiary)
                    }
                }
                if editor.hasSavedKey, editor.original?.hasPassphrase == true {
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
                        prompt: editor.hasSavedPassphrase && !required ? l(.keyEditorPassphraseKeep) : l(.keyEditorPassphrasePrompt),
                        error: editor.error(.passphrase).map { l($0) },
                        monospaced: true, isSecure: true
                    )
                    .accessibilityLabel(Text(verbatim: l(.secretPassphrase)))
                }
                if !required, editor.original?.hasPassphrase == true {
                    ToggleRow(l(.keyEditorPassphraseRemove), isOn: $editor.removePassphrase)
                }
            }
            Text(verbatim: l(.keyEditorPassphraseNote))
                .font(.system(size: 11.5))
                .foregroundStyle(PrismColorToken.inkTertiary)
        }
    }

    private var usage: some View {
        let hosts = editor.hostsUsingKey
        return VStack(alignment: .leading, spacing: 8) {
            GroupLabel(l(.keyHostsCount, hosts.count))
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
