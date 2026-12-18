import SwiftUI
import TermosDesign
import TermosStore

struct AIServerSection: View {
    let model: AIAccessModel
    @State private var portText = ""
    @State private var confirmRotate = false
    @Environment(\.localizer) private var l

    var body: some View {
        let settings = model.settings
        let state = model.serverState
        SettingsSection(title: l(.aiServer), note: l(.agentServerNote)) {
            HStack(spacing: 12) {
                StatusGlyph(status: glyph(state), diameter: 9)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(verbatim: AIPresentation.serverText(state, enabled: settings.aiEnabled, port: settings.aiPort, localizer: l))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if state == .failed(.tokenAccessDenied) {
                    Button { Task { await model.retryServer() } } label: { Text(verbatim: l(.commonTryAgain)) }
                        .buttonStyle(.prism(.secondary, size: .small))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 40)
            SettingsRow(title: l(.agentAddress), systemImage: "link") {
                Text(verbatim: model.endpoint)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .textSelection(.enabled)
            }
            SettingsRow(title: l(.aiPort), systemImage: "network") {
                PrismTextField(nil, text: $portText, prompt: String(AppSettings.defaultAIPort), monospaced: true, labelWidth: nil)
                    .frame(width: 90)
                    .accessibilityLabel(Text(verbatim: l(.aiPort)))
                    .onSubmit(commitPort)
            }
            AITokenRow(model: model, onRotate: { confirmRotate = true })
        }
        .onAppear { portText = String(settings.aiPort) }
        .onDisappear(perform: commitPort)
        .alert(Text(verbatim: l(.aiRegenerateTitle)), isPresented: $confirmRotate) {
            Button(role: .destructive) { Task { await model.rotateToken() } } label: { Text(verbatim: l(.aiRegenerate)) }
            Button(role: .cancel) {} label: { Text(verbatim: l(.commonCancel)) }
        } message: {
            Text(verbatim: l(.aiRegenerateMessage))
        }
    }

    private func glyph(_ state: AIServerState) -> ConnectionStatus {
        switch state {
        case .stopped: .idle
        case .starting: .connecting
        case .running: .connected
        case .failed: .failed
        }
    }

    private func commitPort() {
        if let value = Int(portText.filter(\.isNumber)) {
            Task { await model.setPort(value) }
        }
        portText = String(model.settings.aiPort)
    }
}

/// The token, concealed until the owner confirms, with copy and a new token.
struct AITokenRow: View {
    let model: AIAccessModel
    var onRotate: () -> Void
    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: "key")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: l(.aiToken))
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: model.revealedToken ?? concealedText)
                        .font(model.revealedToken == nil ? PrismTextStyle.caption.font : PrismTextStyle.monoCaption.font)
                        .foregroundStyle(model.revealedToken == nil ? PrismColorToken.inkTertiary : PrismColorToken.inkPrimary)
                        .textSelection(.enabled)
                        .lineLimit(model.revealedToken == nil ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Button { Task { await model.toggleToken(reason: l(.agentTokenRevealReason)) } } label: {
                    Text(verbatim: model.revealedToken == nil ? l(.secretReveal) : l(.secretHide))
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
                .disabled(model.token == .authenticating)
                Button { Task { await model.copyToken(reason: l(.agentTokenCopyReason)) } } label: {
                    Label { Text(verbatim: l(.secretCopy)) } icon: { Image(systemName: "doc.on.doc") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
                .disabled(model.token == .authenticating)
                Button(action: onRotate) {
                    Label { Text(verbatim: l(.aiRegenerate)) } icon: { Image(systemName: "arrow.triangle.2.circlepath") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .fixedSize()
            }
            if let note {
                HStack {
                    Text(verbatim: note.text)
                        .prismText(.caption)
                        .foregroundStyle(note.isError ? PrismColorToken.statusBadText : PrismColorToken.inkTertiary)
                    if model.token == .failed(.accessDenied) {
                        Button { Task { await model.toggleToken(reason: l(.agentTokenRevealReason)) } } label: { Text(verbatim: l(.commonTryAgain)) }
                            .buttonStyle(.prismLink)
                    }
                }
                .padding(.leading, 28)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    private var concealedText: String {
        switch environment?.secretStatus ?? .keychain {
        case .keychain: l(.aiTokenConcealed)
        case .loginKeychain: l(.aiTokenConcealedLogin)
        case .temporary: l(.agentTokenInMemory)
        }
    }

    private var note: (text: String, isError: Bool)? {
        switch model.token {
        case .failed(.authenticationUnavailable): return (l(.secretFailureNoAuth), true)
        case .failed(.authenticationFailed): return (l(.secretFailureAuth), true)
        case .failed(.storeUnavailable): return (l(.aiTokenUnavailable), true)
        case .failed(.accessDenied): return (l(.aiTokenAccessDenied), true)
        case .revealed: return (l(.secretRevealedNote), false)
        case .hidden, .authenticating:
            if model.lastCopied == .token, environment?.clipboard.pendingClear == true { return (l(.secretCopiedNote), false) }
            return nil
        }
    }
}

struct AIClientSection: View {
    @Bindable var model: AIAccessModel
    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        SettingsSection(title: l(.agentClientsTitle), note: l(.agentClientsNote)) {
            VStack(alignment: .leading, spacing: 10) {
                PrismSegmentedControl(
                    selection: $model.client,
                    segments: AIClientKind.allCases.map { PrismSegment($0, title: $0.title) }
                )
                .fixedSize()
                Text(verbatim: model.snippet(for: model.client))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PrismColorToken.terminalForeground)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(PrismColorToken.terminalBackground, in: RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous))
                    .accessibilityLabel(Text(verbatim: l(.agentSnippetLabel, model.client.title)))
                HStack {
                    Text(verbatim: model.client == .claudeCode ? l(.menuTerminal) : model.client.location)
                        .font(PrismTextStyle.monoCaption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                    Spacer()
                    if case .snippet(let copied) = model.lastCopied, copied == model.client, environment?.clipboard.pendingClear == true {
                        Text(verbatim: l(.aiCopied))
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.statusOkText)
                    }
                    Button { Task { await model.copySnippet(model.client, reason: l(.agentTokenCopyReason)) } } label: {
                        Label { Text(verbatim: l(.secretCopy)) } icon: { Image(systemName: "doc.on.doc") }
                    }
                    .buttonStyle(.prism(.secondary, size: .small))
                    .fixedSize()
                    .disabled(model.token == .authenticating)
                }
            }
            .padding(12)
        }
    }
}

struct AIDefaultsSection: View {
    @Bindable var settings: AppSettings
    @Environment(\.localizer) private var l

    var body: some View {
        SettingsSection(title: l(.aiDefaults)) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: l(.aiConfirmationDefault))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                PrismSegmentedControl(selection: $settings.aiConfirmation, segments: [
                    PrismSegment(AICommandConfirmation.confirmEach, title: l(.aiPolicyConfirm)),
                    PrismSegment(AICommandConfirmation.autoRun, title: l(.aiPolicyAutoRun)),
                ])
                .fixedSize()
                Text(verbatim: AIPresentation.defaultConfirmationNote(localizer: l))
                    .font(PrismTextStyle.caption.font)
                    .lineSpacing(2)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(PrismSpacing.s12)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: l(.agentShowTabs))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                PrismSegmentedControl(selection: $settings.aiShowsTabs, segments: [
                    PrismSegment(true, title: l(.agentTabShow)),
                    PrismSegment(false, title: l(.agentTabHide)),
                ])
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.agentShowTabs)))
                Text(verbatim: AIPresentation.defaultTabNote(showsTabs: settings.aiShowsTabs, localizer: l))
                    .font(PrismTextStyle.caption.font)
                    .lineSpacing(2)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(PrismSpacing.s12)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: l(.aiCloseBehavior))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                PrismSegmentedControl(selection: $settings.aiCloseBehavior, segments: [
                    PrismSegment(AICloseBehavior.ask, title: l(.aiCloseAsk)),
                    PrismSegment(AICloseBehavior.keepAlive, title: l(.aiCloseKeep)),
                    PrismSegment(AICloseBehavior.disconnect, title: l(.aiCloseDisconnect)),
                ])
                .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(PrismSpacing.s12)
        }
    }
}
