import SwiftUI

/// The glossy squircle of a host: its color with its symbol in white.
///
/// `size` is clamped to 20...96 points. Without `accessibilityLabel` the tile is decorative and
/// hidden from VoiceOver, because the host name is next to it in every layout.
public struct HostTile: View {
    public static let sizeRange: ClosedRange<CGFloat> = 20...96

    var symbol: HostSymbol
    var color: HostColor
    var size: CGFloat
    var accessibilityLabel: String?

    public init(symbol: HostSymbol, color: HostColor, size: CGFloat = 44, accessibilityLabel: String? = nil) {
        self.symbol = symbol
        self.color = color
        self.size = min(max(size, Self.sizeRange.lowerBound), Self.sizeRange.upperBound)
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.tile(size), style: .continuous)
        ZStack {
            shape
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: color.tileHighlight.color, location: 0),
                            .init(color: color.color, location: 0.55),
                            .init(color: color.tileShade.color, location: 1),
                        ],
                        center: UnitPoint(x: 0.3, y: 0),
                        startRadius: 0,
                        endRadius: size * 1.08
                    )
                    .shadow(.inner(color: .white.opacity(0.55), radius: 0, x: 0, y: max(1, size / 44)))
                    .shadow(.inner(color: .black.opacity(0.18), radius: 1, x: 0, y: -1))
                )
                .shadow(color: color.wash(0.5), radius: size * 0.1, y: size * 0.12)
            HostSymbolImage(symbol, size: size * 0.52, weight: size < 30 ? .bold : .semibold)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.18), radius: 0.5, y: 1)
        }
        .frame(width: size, height: size)
        .prismDisabledAppearance()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(.isImage)
        .accessibilityHidden(accessibilityLabel == nil)
    }
}

/// The square badge of an app or agent, drawn on the brand gradient.
public struct BrandMark: View {
    public enum Glyph: Hashable, Sendable {
        /// The `>_` prompt of the Termos mark.
        case prompt
        case system(String)
    }

    var size: CGFloat
    var glyph: Glyph

    public init(size: CGFloat = 28, glyph: Glyph = .prompt) {
        self.size = size
        self.glyph = glyph
    }

    public var body: some View {
        let radius = size * (size >= 60 ? 0.24 : 0.29)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            shape
                .fill(
                    PrismGradient.brand
                        .shadow(.inner(color: .white.opacity(0.5), radius: 0, x: 0, y: max(1, size / 40)))
                        .shadow(.inner(color: .black.opacity(0.2), radius: 1.5, x: 0, y: -1))
                )
                .shadow(color: PrismGradient.brandStops[1].withAlpha(0.45).color, radius: size * 0.14, y: size * 0.14)
            switch glyph {
            case .prompt:
                PromptGlyph()
                    .stroke(.white, style: StrokeStyle(lineWidth: max(1.6, size * 0.075), lineCap: .round, lineJoin: .round))
                    .frame(width: size * 0.6, height: size * 0.6)
            case .system(let name):
                Image(systemName: name)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The `>_` prompt of the Termos mark on the 24 point grid.
public struct PromptGlyph: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 5 * s, y: rect.minY + 7 * s))
        path.addLine(to: CGPoint(x: rect.minX + 10 * s, y: rect.minY + 12 * s))
        path.addLine(to: CGPoint(x: rect.minX + 5 * s, y: rect.minY + 17 * s))
        path.move(to: CGPoint(x: rect.minX + 12.5 * s, y: rect.minY + 17.5 * s))
        path.addLine(to: CGPoint(x: rect.minX + 19 * s, y: rect.minY + 17.5 * s))
        return path
    }
}
