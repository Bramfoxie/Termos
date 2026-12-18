import SwiftUI

struct ControlChrome: ViewModifier {
    var shape: RoundedRectangle
    var flags: InteractionFlags
    var solid: PrismColorToken?
    var hasError: Bool

    @Environment(\.prismAppearance) private var appearance

    func body(content: Content) -> some View {
        content
            .background(shape.fill(fill(in: appearance).color))
            .overlay {
                shape.strokeBorder(outline, lineWidth: PrismStroke.outline)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .prismFocusRing(flags.isFocused, in: shape)
    }

    func fill(in appearance: PrismAppearance) -> PrismRGBA {
        guard flags.isEnabled else { return PrismColorToken.disabledFill.rgba(in: appearance) }
        if let solid {
            let base = solid.rgba(in: appearance)
            let ink = PrismColorToken.onAccent.rgba(in: appearance)
            let amount = flags.isPressed ? 0.10 : flags.isHovered ? 0.06 : 0
            return base.mixed(with: ink, amount: amount)
        }
        let token: PrismColorToken = flags.isPressed ? .controlPressed : flags.isHovered ? .controlHover : .field
        return token.rgba(in: appearance)
    }

    var outline: PrismColorToken {
        guard flags.isEnabled else { return .disabledOutline }
        if hasError { return .statusBadText }
        return solid ?? .controlOutline
    }
}

extension View {
    func controlChrome(
        size: PrismControlSize, flags: InteractionFlags, solid: PrismColorToken? = nil, error: Bool = false
    ) -> some View {
        modifier(ControlChrome(shape: size.shape, flags: flags, solid: solid, hasError: error))
    }
}
