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
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel(l(.identityEditorDetails)).padding(.bottom, 8)
                    PrismGroup {
                        FormRow(l(.identityEditorName), labelWidth: 96) {
                            PrismTextField(nil, text: $editor.name, prompt: l(.identityEditorNamePrompt), error: editor.error(.name).map { l($0) }, labelWidth: nil)
                                .accessibilityLabel(Text(verbatim: l(.identityEditorName)))
                        }
                        FormRow(l(.identityEditorUser), labelWidth: 96) {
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
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            footer
        }
        .frame(width: 520, height: 640)
        .background(PrismColorToken.sheetFill)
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

    private var header: some View {
        HStack(spacing: 14) {
            HostTile(symbol: editor.kind == .agent ? .system("person.badge.key") : .person, color: .indigo, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: editor.isNew ? l(.identityEditorNewTitle) : l(.identityEditorEditTitle))
                    .prismText(.sheetTitle)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: l(.identityEditorSubtitle))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(height: 76)
    }

    private var passwordSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $editor.asksEveryTime) {
                Text(verbatim: l(.identityEditorAskEveryTime)).font(PrismTextStyle.callout.font)
            }
            .toggleStyle(.checkbox)
            .padding(.bottom, 4)
            if editor.asksEveryTime {
                Text(verbatim: l(.identityEditorAskEveryTimeNote))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                passwordField
            }
            if let error = editor.error(.password) { errorLine(l(error)) }
        }
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 6) {
            PrismGroup {
                HStack(spacing: 12) {
                    Image(systemName: "lock")
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    SecureField(text: $editor.password, prompt: Text(verbatim: editor.hasSavedSecret ? l(.identityEditorPasswordKeep) : l(.identityEditorPasswordPrompt)).foregroundStyle(PrismColorToken.inkTertiary)) {
                        Text(verbatim: l(.secretPassword))
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, design: .monospaced))
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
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
                        color: .green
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
                    TextEditor(text: $pastedKey)
                        .font(.system(size: 11.5, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 120)
                        .background(PrismColorToken.field, in: RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous))
                        .overlay(alignment: .topLeading) {
                            if pastedKey.isEmpty {
                                Text(verbatim: editor.hasSavedSecret ? l(.identityEditorKeyKeep) : l(.identityEditorKeyPrompt))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(PrismColorToken.inkTertiary)
                                    .padding(13)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
                                .strokeBorder(editor.error(.key) == nil ? AnyShapeStyle(PrismColorToken.hairline) : AnyShapeStyle(PrismColorToken.statusBadRing), lineWidth: editor.error(.key) == nil ? 0.5 : 1.5)
                        }
                        .accessibilityLabel(Text(verbatim: l(.identityEditorKeyPaste)))
                        .onChange(of: pastedKey) { _, text in
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.hasPrefix("-----BEGIN"), trimmed.contains("-----END") {
                                Task { await editor.importKey(text: text) }
                            }
                        }
                    if let error = editor.error(.key) { errorLine(l(error)) }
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
                HStack(spacing: 12) {
                    Image(systemName: "lock")
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    SecureField(text: $editor.passphrase, prompt: Text(verbatim: editor.hasSavedPassphrase && !required ? l(.identityEditorPassphraseKeep) : l(.identityEditorPassphrasePrompt)).foregroundStyle(PrismColorToken.inkTertiary)) {
                        Text(verbatim: l(.secretPassphrase))
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, design: .monospaced))
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
                if !required, editor.original?.hasPassphrase == true {
                    ToggleRow(l(.identityEditorPassphraseRemove), isOn: $editor.removePassphrase)
                }
            }
            if let error = editor.error(.passphrase) { errorLine(l(error)) }
            Text(verbatim: l(.identityEditorPassphraseNote))
                .font(.system(size: 11.5))
                .foregroundStyle(PrismColorToken.inkTertiary)
        }
    }

    private var agentSection: some View {
        PrismGroup {
            SummaryRow(l(.secretAgent), detail: l(.identityEditorAgentNote), systemImage: "person.badge.key", color: .teal) { EmptyView() }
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

    private func errorLine(_ text: String) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.circle.fill") }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(PrismColorToken.statusBadText)
    }

    private var footer: some View {
        HStack(spacing: 10) {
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
        .padding(.horizontal, 24)
        .frame(height: 64)
    }
}
