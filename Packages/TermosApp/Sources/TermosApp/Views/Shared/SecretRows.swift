import SwiftUI
import TermosDesign
import TermosStore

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
