import SwiftUI
import TermosDesign
import TermosSession

/// A question a connection asks: a host key to trust, or a secret to type.
///
/// Shared by terminal tabs and forwards. `onAnswer` receives `.reject` for Cancel.
struct SessionPromptCard: View {
    var prompt: SessionPrompt
    var host: HostSummary
    /// The previous secret of this kind was rejected.
    var secretRejected: Bool
    var onAnswer: (PromptAnswer) -> Void

    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        switch prompt {
        case .hostKeyUnknown(let hop, let keyType, let fingerprint):
            HostKeyCard(
                variant: .unknown,
                title: l(.hostKeyUnknownTitle),
                message: l(.hostKeyUnknownMessage, hop.name),
                fingerprint: HostKeyCard.Fingerprint(caption: l(.hostKeyFingerprint, keyType), value: fingerprint),
                details: [hop.address],
                copyLabel: l(.hostKeyCopy),
                onCopy: { environment?.clipboard.copy(fingerprint) },
                actions: [
                    HostKeyCard.Action(l(.hostKeyTrust), role: .primary) { onAnswer(.trust) },
                    HostKeyCard.Action(l(.commonCancel), role: .secondary) { onAnswer(.reject) },
                ])
        case .hostKeyChanged(let hop, let keyType, let old, let new):
            HostKeyCard(
                variant: .changed,
                title: l(.hostKeyChangedTitle, hop.name),
                message: l(.hostKeyChangedMessage),
                fingerprint: HostKeyCard.Fingerprint(caption: l(.hostKeyOfferedNow), value: new),
                trustedFingerprint: old.map { HostKeyCard.Fingerprint(caption: l(.hostKeyTrustedBefore), value: $0) },
                details: [hop.address, keyType],
                copyLabel: l(.hostKeyCopy),
                onCopy: { environment?.clipboard.copy(new) },
                actions: [
                    // Return closes; replacing the key takes a deliberate click.
                    HostKeyCard.Action(l(.commonClose), role: .primary) { onAnswer(.reject) },
                    HostKeyCard.Action(l(.hostKeyReplace), role: .destructive) { onAnswer(.trust) },
                ])
        case .password(let hop, let canSave, let attempt):
            SecretPromptCard(
                host: host,
                title: l(.promptPasswordTitle, hop.name),
                message: attempt > 1
                    ? l(.promptPasswordRejectedAttempt, String(attempt))
                    : (secretRejected ? l(.promptPasswordRejected) : l(.promptPasswordMessage, hop.address)),
                isWarning: secretRejected || attempt > 1,
                fieldLabel: l(.secretPassword),
                saveLabel: canSave ? l(.promptSavePassword) : nil,
                confirmTitle: l(.promptConnect),
                onAnswer: onAnswer)
                .id(String(describing: prompt))
        case .passphrase(let hop, let key, let canSave, let fingerprint):
            SecretPromptCard(
                host: host,
                title: l(.promptPassphraseTitle),
                message: secretRejected
                    ? l(.promptPassphraseRejected)
                    : (key.isEmpty ? l(.promptPassphraseMessageHop, hop?.name ?? host.name) : l(.promptPassphraseMessage, key)),
                detail: fingerprint.map { l(.promptPassphraseFingerprint, $0) },
                isWarning: secretRejected,
                fieldLabel: l(.secretPassphrase),
                saveLabel: canSave ? l(.promptSavePassphrase) : nil,
                confirmTitle: l(.promptConnect),
                onAnswer: onAnswer)
                .id(String(describing: prompt))
        case .keyboardInteractive(let hop, _, let text):
            SecretPromptCard(
                host: host,
                title: l(.promptKbdTitle, hop.name),
                message: text,
                isWarning: false,
                fieldLabel: l(.promptResponse),
                saveLabel: nil,
                confirmTitle: l(.promptContinue),
                onAnswer: onAnswer)
                .id(String(describing: prompt))
        case .other(let text):
            SecretPromptCard(
                host: host,
                title: l(.promptOtherTitle),
                message: text,
                isWarning: false,
                fieldLabel: l(.promptResponse),
                saveLabel: nil,
                confirmTitle: l(.promptContinue),
                onAnswer: onAnswer)
                .id(String(describing: prompt))
        }
    }
}

/// A card that asks for one secret. The typed value lives only in this view until sent.
private struct SecretPromptCard: View {
    var host: HostSummary
    var title: String
    var message: String
    /// A technical line under the message, such as a key fingerprint.
    var detail: String? = nil
    var isWarning: Bool
    var fieldLabel: String
    var saveLabel: String?
    var confirmTitle: String
    var onAnswer: (PromptAnswer) -> Void

    @State private var value = ""
    @State private var save = false
    @FocusState private var focused: Bool
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(spacing: 0) {
            HostTile(symbol: host.symbol, color: host.color, size: 56)
                .statusRing(.connecting, tileSize: 56)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: message)
                .font(PrismTextStyle.callout.font)
                .foregroundStyle(isWarning ? PrismColorToken.statusBadText : PrismColorToken.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            if let detail {
                Text(verbatim: detail)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.top, 6)
            }
            PrismTextField(nil, text: $value, prompt: fieldLabel, labelWidth: nil, isSecure: true, focus: $focused)
                .onSubmit(send)
                .accessibilityLabel(Text(verbatim: fieldLabel))
                .padding(.top, 16)
            if let saveLabel {
                Toggle(isOn: $save) { Text(verbatim: saveLabel).font(PrismTextStyle.callout.font) }
                    .toggleStyle(PrismSwitchToggleStyle())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10)
            }
            VStack(spacing: 8) {
                Button(action: send) { Text(verbatim: confirmTitle) }
                    .buttonStyle(.prism(.primary, fullWidth: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(value.isEmpty)
                Button { onAnswer(.reject) } label: { Text(verbatim: l(.commonCancel)) }
                    .buttonStyle(.prism(.secondary, fullWidth: true))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 18)
        }
        .padding(24)
        .frame(width: 400)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
        .onAppear { focused = true }
    }

    private func send() {
        guard !value.isEmpty else { return }
        let secret = value
        value = ""
        onAnswer(.secret(secret, save: save))
    }
}
