import SwiftUI

/// How thick a glass surface is. Each level maps to a fill token.
public enum GlassLevel: String, CaseIterable, Sendable {
    /// Glass for in-page groups, cards and panels.
    case surface
    /// Sidebar and inactive tab capsules.
    case regular
    /// Active tab capsules and bars.
    case strong
    /// High-opacity glass for overlays.
    case bright
    /// Near opaque: sheets, alerts, popovers.
    case sheet

    public var fill: PrismColorToken {
        switch self {
        case .surface: .glassSurface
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
                }
            }
            .overlay {
                ZStack {
                    shape.strokeBorder(PrismColorToken.surfaceOutline, lineWidth: 0.5)
                    if rim {
                        shape.inset(by: 0.5).strokeBorder(PrismGlassRim(), lineWidth: 1)
                    }
                }
                .allowsHitTesting(false)
            }
    }

    @ViewBuilder private var backingView: some View {
        let fill = level.fill.rgba(in: appearance)
        if appearance.reduceTransparency || fill.isOpaque {
            shape.fill(fill.color)
        } else {
            ZStack {
                switch backing {
                case .liquid:
                    Color.clear.glassEffect(.clear.interactive(interactive), in: shape)
                case .frosted:
                    shape.fill(level == .sheet ? .thinMaterial : .ultraThinMaterial)
                        .opacity(level == .surface ? 0.72 : 1)
                }
                if let tint {
                    shape.fill(tint.withAlpha(tintAmount).color)
                }
                if level == .surface {
                    shape.fill(
                        LinearGradient(
                            colors: [fill.withAlpha(min(fill.alpha + 0.10, 1)).color, fill.color],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                } else {
                    shape.fill(fill.color)
                }
            }
        }
    }
}

struct PrismGlassRim: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> LinearGradient {
        let appearance = environment.prismAppearance
        let highlight = PrismColorToken.rimHighlight.color(in: appearance)
        let secondary = PrismColorToken.rimSoft.color(in: appearance)
        return LinearGradient(
            stops: [
                .init(color: highlight, location: 0),
                .init(color: secondary, location: 0.28),
                .init(color: .clear, location: 0.67),
                .init(color: secondary, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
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
                    Rectangle().padding(kind == .contact ? -12 : -160)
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
        level: GlassLevel = .surface,
        shadow: PrismShadow.Kind? = nil,
        tint: PrismRGBA? = nil,
        tintAmount: Double = 0.14,
        rim: Bool = true,
        interactive: Bool = false
    ) -> some View {
        modifier(
            GlassSurfaceModifier(
                shape: shape,
                level: level,
                shadow: shadow ?? (level == .surface ? .contact : nil),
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
            .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.windowPanel, style: .continuous), level: .regular, shadow: .contact)
            .containerShape(RoundedRectangle(cornerRadius: PrismRadius.windowPanel, style: .continuous))
    }
}

/// `wash` adds host color to the top leading corner of the card.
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

    static func opacity(in appearance: PrismAppearance) -> Double {
        if appearance.increasedContrast || appearance.reduceTransparency { return 0 }
        return 0.08
    }

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: 0, y: 0)
            let radius: CGFloat = 220
            context.scaleBy(x: 1, y: 140 / 220)
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: color.wash(Self.opacity(in: appearance)), location: 0),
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
