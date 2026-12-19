import SwiftUI

/// An elliptical radial light: `color` at the center fading to clear at `fade` of the radius.
struct LightBlob: Sendable {
    var color: PrismRGBA
    /// Center as a fraction of the canvas size; may lie outside 0...1.
    var center: UnitPoint
    var radiusX: CGFloat
    var radiusY: CGFloat
    var fade: CGFloat

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let point = CGPoint(x: center.x * size.width, y: center.y * size.height)
        var layer = context
        layer.translateBy(x: point.x, y: point.y)
        layer.scaleBy(x: 1, y: radiusY / radiusX)
        layer.fill(
            Path(ellipseIn: CGRect(x: -radiusX, y: -radiusX, width: radiusX * 2, height: radiusX * 2)),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: color.color, location: 0),
                    .init(color: color.withAlpha(0).color, location: fade),
                ]),
                center: .zero,
                startRadius: 0,
                endRadius: radiusX
            )
        )
    }
}

/// The host colored light across the top of a screen. One to three colors spread from left
/// to right; home uses the colors of the live sessions.
public struct AmbientWash: View {
    /// Nil for the accent light, which then has `count` sources.
    var colors: [PrismRGBA]?
    var count: Int
    var intensity: Double

    @Environment(\.prismAppearance) private var appearance

    /// - Parameter intensity: multiplies the light, 0...1.
    public init(colors: [HostColor], intensity: Double = 1) {
        self.colors = colors.prefix(3).map(\.rgba)
        self.count = self.colors?.count ?? 0
        self.intensity = intensity
    }

    /// Light in the accent color, laid out like `count` host colors.
    public init(accentLights count: Int, intensity: Double = 1) {
        self.colors = nil
        self.count = min(max(count, 1), 3)
        self.intensity = intensity
    }

    public var body: some View {
        Canvas { context, size in
            for blob in blobs {
                blob.draw(in: &context, size: size)
            }
        }
        .opacity(Self.opacity(in: appearance))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static let peakOpacity = 0.58

    static func opacity(in appearance: PrismAppearance) -> Double {
        if appearance.increasedContrast || appearance.reduceTransparency { return 0 }
        return appearance.isDark ? 1 : 0.88
    }

    private var blobs: [LightBlob] {
        let accent = appearance.accent.lightSource(systemColor: appearance.systemAccent)
        let colors = colors ?? Array(repeating: accent, count: count)
        let layouts: [(UnitPoint, CGFloat, CGFloat, Double)] = switch colors.count {
        case 1: [(UnitPoint(x: 0.5, y: -0.08), 720, 380, Self.peakOpacity)]
        case 2: [(UnitPoint(x: 0.25, y: -0.06), 560, 340, Self.peakOpacity), (UnitPoint(x: 0.75, y: -0.08), 560, 340, 0.50)]
        default: [
            (UnitPoint(x: 0.18, y: -0.06), 520, 340, Self.peakOpacity),
            (UnitPoint(x: 0.52, y: -0.1), 560, 360, 0.50),
            (UnitPoint(x: 0.86, y: -0.08), 520, 300, 0.48),
        ]
        }
        return zip(colors, layouts).map { color, layout in
            LightBlob(
                color: color.withAlpha(layout.3 * intensity),
                center: layout.0,
                radiusX: layout.1,
                radiusY: layout.2,
                fade: 0.82
            )
        }
    }
}

/// The glow of the host color along the top edge of the terminal.
public struct HostGlow: View {
    var color: HostColor
    var intensity: Double

    @Environment(\.prismAppearance) private var appearance

    /// - Parameter intensity: multiplies the glow, 0...1; the appearance settings expose it
    ///   as glow strength.
    public init(color: HostColor, intensity: Double = 1) {
        self.color = color
        self.intensity = intensity
    }

    public var body: some View {
        Canvas { context, size in
            let blobs = [
                LightBlob(color: tone.withAlpha(0.62 * intensity), center: UnitPoint(x: 0.5, y: -60 / size.height), radiusX: 900, radiusY: 300, fade: 0.72),
                LightBlob(color: tone.withAlpha(0.40 * intensity), center: UnitPoint(x: 0.1, y: -40 / size.height), radiusX: 500, radiusY: 240, fade: 0.7),
                LightBlob(color: tone.withAlpha(0.30 * intensity), center: UnitPoint(x: 0.9, y: -40 / size.height), radiusX: 500, radiusY: 240, fade: 0.7),
            ]
            for blob in blobs {
                blob.draw(in: &context, size: size)
            }
        }
        .frame(maxHeight: 420)
        .frame(maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // The light appearance boosts saturation by 1.3 so the glow reads over the pale terminal.
    private var tone: PrismRGBA {
        guard !appearance.isDark else { return color.rgba }
        let c = color.rgba
        let gray = 0.2126 * c.red + 0.7152 * c.green + 0.0722 * c.blue
        func boost(_ v: Double) -> Double { min(1, max(0, gray + (v - gray) * 1.3)) }
        return PrismRGBA(red: boost(c.red), green: boost(c.green), blue: boost(c.blue))
    }
}
