import SwiftUI
import TermosDesign

/// The offer to type the saved password at a sudo prompt: click it, or press Tab.
struct SudoFillPill: View {
    var login: String
    var tint: HostColor
    var onFill: () -> Void
    var onDismiss: () -> Void

    @Environment(\.localizer) private var l

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onFill) {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tint.color)
                    Text(verbatim: l(.sudoFillTitle, login))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    KeyHint("Tab")
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: l(.sudoFillTitle, login)))
            .accessibilityHint(Text(verbatim: l(.sudoFillFill)))
            Rectangle().fill(PrismColorToken.hairlineStrong).frame(width: 0.5, height: 18)
            PrismIconButton(
                systemImage: "xmark", accessibilityLabel: l(.sudoFillDismiss), style: .toolbar, diameter: 24, action: onDismiss)
        }
        .padding(.leading, 14)
        .padding(.trailing, 5)
        .frame(height: 34)
        .prismGlass(in: Capsule(), level: .strong)
        .frame(maxWidth: 560)
        .accessibilityElement(children: .contain)
    }
}
