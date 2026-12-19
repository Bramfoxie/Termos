import SwiftUI
import TermosDesign
import TermosStore

/// The saved secrets of a key or a password, each with show and copy.
struct SecretRows: View {
    enum Content {
        case key(KeySnapshot)
        /// The password of a host or of a saved password, named for the authentication prompt.
        case password(name: String)
    }

    let content: Content
    @Bindable var reveal: SecretRevealModel
    @Environment(\.localizer) private var l

    var body: some View {
        switch content {
        case .key(let key):
            if key.hasPrivateKey {
                row(.privateKey, title: keyTitle(key), systemImage: "key", concealed: key.publicKeyFingerprint ?? l(.secretKeySaved))
            }
            if key.hasPassphrase {
                row(.passphrase, title: l(.secretPassphrase), systemImage: "lock", concealed: nil)
            }
        case .password:
            row(.password, title: l(.secretPassword), systemImage: "lock", concealed: nil)
        }
    }

    private var name: String {
        switch content {
        case .key(let key): key.name
        case .password(let name): name
        }
    }

    private func keyTitle(_ key: KeySnapshot) -> String {
        key.keyType.map { l(.secretKeyTitle, $0) } ?? l(.secretPrivateKey)
    }

    @ViewBuilder
    private func row(_ secret: SecretRevealModel.Secret, title: String, systemImage: String, concealed: String?) -> some View {
        field(secret, title: title, systemImage: systemImage, concealed: concealed)
        if reveal.state(secret) == .failed(.accessDenied) {
            Button { Task { await reveal.reveal(secret, reason: l(.secretRevealReason, name)) } } label: { Text(verbatim: l(.commonTryAgain)) }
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
            onToggleReveal: { Task { await reveal.toggle(secret, reason: l(.secretRevealReason, name)) } },
            onCopy: { Task { await reveal.copy(secret, reason: l(.secretCopyReason, name)) } }
        )
        .disabled(reveal.state(secret) == .authenticating)
    }

    private func footnote(_ secret: SecretRevealModel.Secret) -> String? {
        reveal.note(for: secret, localizer: l)
    }
}

extension SecretRevealModel {
    /// The line under a secret field: copied, shown, or why the secret could not be read.
    func note(for secret: Secret, localizer l: Localizer) -> String? {
        switch state(secret) {
        case .hidden, .authenticating:
            return lastCopied == secret ? l(.secretCopiedNote) : nil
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
