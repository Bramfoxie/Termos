import SwiftUI

/// A nil `color` takes the accent, for things that have no color of their own.
///
/// `size` is clamped to 20...96 points. Without `accessibilityLabel` the tile is decorative and
/// hidden from VoiceOver, because the host name is next to it in every layout.
public struct HostTile: View {
    public static let sizeRange: ClosedRange<CGFloat> = 20...96

    var symbol: HostSymbol
    var color: HostColor?
    var size: CGFloat
    var accessibilityLabel: String?

    public init(symbol: HostSymbol, color: HostColor?, size: CGFloat = 44, accessibilityLabel: String? = nil) {
        self.symbol = symbol
        self.color = color
        self.size = min(max(size, Self.sizeRange.lowerBound), Self.sizeRange.upperBound)
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        SymbolTile(symbol: symbol, color: color, size: size)
        .prismDisabledAppearance()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(.isImage)
        .accessibilityHidden(accessibilityLabel == nil)
    }
}

struct SymbolTile: View {
    var symbol: HostSymbol
    var color: HostColor?
    var size: CGFloat
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        let tile = color?.rgba ?? appearance.accent.lightSource(systemColor: appearance.systemAccent)
        let shape = RoundedRectangle(cornerRadius: PrismRadius.tile(size), style: .continuous)
        ZStack {
            shape.fill(tile.color)
            HostSymbolImage(symbol, size: size * 0.52, weight: size < PrismControlSize.regular.height ? .bold : .semibold)
                .foregroundStyle(tile.contrastingInk.color)
        }
        .frame(width: size, height: size)
    }
}

/// The square badge of an app or agent.
public struct BrandMark: View {
    public enum Glyph: Hashable, Sendable {
        /// The `>_` prompt of the Termos mark.
        case prompt
        case system(String)
    }

    var size: CGFloat
    var glyph: Glyph
    var tileColor: PrismRGBA?

    public init(size: CGFloat = 28, glyph: Glyph = .prompt, tileColor: PrismRGBA? = nil) {
        self.size = size
        self.glyph = glyph
        self.tileColor = tileColor
    }

    public var body: some View {
        let radius = PrismRadius.tile(size)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let ink = tileColor?.contrastingInk.color ?? .white
        ZStack {
            if let tileColor {
                shape.fill(tileColor.color)
            } else {
                shape.fill(markGradient)
            }
            switch glyph {
            case .prompt:
                PromptGlyph()
                    .stroke(ink, style: StrokeStyle(lineWidth: max(1.6, size * 0.075), lineCap: .round, lineJoin: .round))
                    .frame(width: size * 0.6, height: size * 0.6)
            case .system(let name):
                Image(systemName: name)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(ink)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var markGradient: LinearGradient {
        let black = PrismRGBA(hex: 0x000000)
        let colors = PrismGradient.brandStops.map { $0.mixed(with: black, amount: 0.36).color }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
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
