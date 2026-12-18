import SwiftUI

struct ControlChrome<Outline: InsettableShape>: ViewModifier {
    var shape: Outline
    var flags: InteractionFlags
    var solid: PrismColorToken?
    var hasError: Bool
    var neutralFill: PrismColorToken = .field
    var disabledOutline: PrismColorToken = .disabledOutline

    @Environment(\.prismAppearance) private var appearance

    func body(content: Content) -> some View {
        content
            .background(shape.fill(fill(in: appearance).color))
            .overlay {
                ZStack {
                    shape.strokeBorder(outline, lineWidth: PrismStroke.outline)
                    if solid == nil && flags.isEnabled {
                        shape.inset(by: PrismStroke.outline)
                            .strokeBorder(PrismGlassRim(), lineWidth: 0.75)
                    }
                }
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
        let token: PrismColorToken = flags.isPressed ? .controlPressed : flags.isHovered ? .controlHover : neutralFill
        return token.rgba(in: appearance)
    }

    var outline: PrismColorToken {
        guard flags.isEnabled else { return disabledOutline }
        if hasError { return .statusBadText }
        return solid ?? .controlOutline
    }
}

extension View {
    func controlChrome(
        size: PrismControlSize, flags: InteractionFlags, solid: PrismColorToken? = nil, error: Bool = false,
        neutralFill: PrismColorToken = .field
    ) -> some View {
        modifier(ControlChrome(shape: size.shape, flags: flags, solid: solid, hasError: error, neutralFill: neutralFill))
    }
}
