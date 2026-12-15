import SwiftUI

/// How thick a glass surface is. Each level maps to a fill token.
public enum GlassLevel: String, CaseIterable, Sendable {
    /// White 56 percent in light: sidebar, cards, inactive tab capsules.
    case regular
    /// White 74 percent in light: quick connect field, buttons, sudo hint.
    case strong
    /// White 90 percent in light: selected segment and toolbar thumb.
    case bright
    /// Near opaque: sheets, alerts, popovers.
    case sheet

    public var fill: PrismColorToken {
        switch self {
        case .regular: .glassFill
        case .strong: .glassStrong
        case .bright: .glassBright
        case .sheet: .sheetFill
        }
    }

    public var blur: PrismBlur {
        self == .sheet ? .sheet : .bar
    }
}

/// What draws the blur behind a glass surface.
public enum GlassBacking: String, CaseIterable, Sendable {
    /// System Liquid Glass (`glassEffect`), with refraction and specular highlights.
    case liquid
    /// A system material under the token fill. Closest to the flat glass of the mockup.
    case frosted
}

extension EnvironmentValues {
    /// The backing used by every Prism glass surface below this point.
    @Entry public var prismGlassBacking: GlassBacking = .frosted
}

struct GlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    var shape: S
    var level: GlassLevel
    var shadow: PrismShadow.Kind?
    var tint: PrismRGBA?
    var tintAmount: Double
    var rim: Bool
    var interactive: Bool

    @Environment(\.prismAppearance) private var appearance
    @Environment(\.prismGlassBacking) private var backing

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if let shadow {
                        OuterShadow(shape: shape, kind: shadow)
                    }
                    backingView
                    if let tint {
                        shape.fill(tint.withAlpha(tintAmount).color)
                    }
                }
            }
            .overlay {
                ZStack {
                    if rim {
                        shape.strokeBorder(rimGradient, lineWidth: 1)
                    }
                    shape
                        .inset(by: -0.25)
                        .stroke(hairline.color, lineWidth: 0.5)
                }
                .allowsHitTesting(false)
            }
    }

    @ViewBuilder private var backingView: some View {
        let fill = level.fill.rgba(in: appearance)
        if appearance.reduceTransparency || fill.isOpaque {
            shape.fill(fill.color)
        } else {
            switch backing {
            case .liquid:
                Color.clear
                    .glassEffect(.regular.tint(fill.withAlpha(fill.alpha * 0.7).color).interactive(interactive), in: shape)
            case .frosted:
                shape
                    .fill(level == .sheet ? .thinMaterial : .ultraThinMaterial)
                    .overlay { shape.fill(fill.color) }
            }
        }
    }

    private var hairline: PrismRGBA {
        if let tint {
            return tint.withAlpha(0.55)
        }
        return PrismShadow.recipe(shadow ?? .glass, in: appearance).hairline
    }

    private var rimGradient: LinearGradient {
        let a = PrismColorToken.rimHighlight.rgba(in: appearance).color
        let b = PrismColorToken.rimSoft.rgba(in: appearance).color
        // CSS 165 degrees: from the top, slightly left, to the bottom, slightly right.
        return LinearGradient(
            stops: [
                .init(color: a, location: 0),
                .init(color: b, location: 0.28),
                .init(color: .clear, location: 0.55),
                .init(color: b, location: 0.85),
                .init(color: a, location: 1),
            ],
            startPoint: UnitPoint(x: 0.37, y: 0),
            endPoint: UnitPoint(x: 0.63, y: 1)
        )
    }
}

/// A drop shadow drawn only outside `shape`, like a CSS outer box-shadow, so it never
/// darkens a translucent surface from below.
struct OuterShadow<S: InsettableShape>: View {
    var shape: S
    var kind: PrismShadow.Kind

    var body: some View {
        shape
            .fill(Color.black)
            .prismShadow(kind)
            .mask {
                ZStack {
                    Rectangle().padding(-160)
                    shape.blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

extension View {
    /// Puts the content on Prism glass: blur, token fill, rim light, hairline and shadow.
    ///
    /// - Parameters:
    ///   - tint: a color mixed into the glass, as on the active tab capsule.
    ///   - tintAmount: opacity of the tint layer, 0...1.
    ///   - interactive: lets Liquid Glass react to the pointer; ignored by the frosted backing.
    public func prismGlass<S: InsettableShape>(
        in shape: S,
        level: GlassLevel = .regular,
        shadow: PrismShadow.Kind? = .glass,
        tint: PrismRGBA? = nil,
        tintAmount: Double = 0.26,
        rim: Bool = true,
        interactive: Bool = false
    ) -> some View {
        modifier(
            GlassSurfaceModifier(
                shape: shape,
                level: level,
                shadow: shadow,
                tint: tint,
                tintAmount: tintAmount,
                rim: rim,
                interactive: interactive
            )
        )
    }
}

/// A glass panel set into the window corners, such as the sidebar, concentric with the window.
public struct GlassPanel<Content: View>: View {
    var padding: CGFloat
    var content: Content

    public init(padding: CGFloat = PrismSpacing.s16, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    public var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.windowPanel, style: .continuous))
            .containerShape(RoundedRectangle(cornerRadius: PrismRadius.windowPanel, style: .continuous))
    }
}

/// A glass card with the 16 point card radius. `wash` adds the host colored light in the
/// top leading corner, as on pinned host cards.
public struct GlassCard<Content: View>: View {
    var padding: CGFloat
    var wash: HostColor?
    var content: Content

    public init(padding: CGFloat = PrismSpacing.s16, wash: HostColor? = nil, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.wash = wash
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
        content
            .padding(padding)
            .background {
                if let wash {
                    CornerWash(color: wash)
                        .clipShape(shape)
                        .allowsHitTesting(false)
                }
            }
            .prismGlass(in: shape)
            .containerShape(shape)
    }
}

/// A capsule of glass: toolbar groups, tab capsules, status pills.
public struct GlassCapsule<Content: View>: View {
    var level: GlassLevel
    var tint: HostColor?
    var horizontalPadding: CGFloat
    var height: CGFloat?
    var content: Content

    public init(
        level: GlassLevel = .regular,
        tint: HostColor? = nil,
        horizontalPadding: CGFloat = PrismSpacing.s12,
        height: CGFloat? = 36,
        @ViewBuilder content: () -> Content
    ) {
        self.level = level
        self.tint = tint
        self.horizontalPadding = horizontalPadding
        self.height = height
        self.content = content()
    }

    public var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .prismGlass(in: Capsule(), level: tint == nil ? level : .strong, tint: tint?.rgba)
    }
}

/// A sheet of thick glass with the 24 point sheet radius and the floating shadow.
public struct GlassSheet<Content: View>: View {
    var cornerRadius: CGFloat
    var content: Content

    public init(cornerRadius: CGFloat = PrismRadius.sheet, @ViewBuilder content: () -> Content) {
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .clipShape(shape)
            .prismGlass(in: shape, level: .sheet, shadow: .float)
            .containerShape(shape)
    }
}

/// The host colored light in the top leading corner of a card.
struct CornerWash: View {
    var color: HostColor
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: 0, y: 0)
            let radius: CGFloat = 220
            context.scaleBy(x: 1, y: 140 / 220)
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: color.wash(appearance.isDark ? 0.24 : 0.22), location: 0),
                        .init(color: color.wash(0), location: 0.7),
                    ]),
                    center: center,
                    startRadius: 0,
                    endRadius: radius
                )
            )
        }
    }
}
