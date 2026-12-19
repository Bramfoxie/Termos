import SwiftUI

public enum PrismAccent: String, CaseIterable, Identifiable, Sendable {
    case violet
    case blue
    case teal
    case green
    case orange
    case pink
    case graphite
    case system

    public var id: Self { self }

    /// The color of the accent as a light source, for washes and decorative tiles.
    public func lightSource(systemColor: PrismRGBA?) -> PrismRGBA {
        switch self {
        case .violet: HostColor.violet.rgba
        case .blue: PrismRGBA(hex: 0x3B82F6)
        case .teal: PrismRGBA(hex: 0x14B8A6)
        case .green: PrismRGBA(hex: 0x22C55E)
        case .orange: PrismRGBA(hex: 0xF97316)
        case .pink: PrismRGBA(hex: 0xEC4899)
        case .graphite: PrismRGBA(hex: 0x8B8D96)
        case .system: systemColor ?? PrismAccent.blue.lightSource(systemColor: nil)
        }
    }

    public func swatch(in appearance: PrismAppearance) -> PrismRGBA {
        var sample = appearance
        sample.accent = self
        return PrismColorToken.accent.rgba(in: sample)
    }
}

extension PrismRGBA {
    func tinted(with tint: PrismRGBA) -> PrismRGBA {
        let target = relativeLuminance
        // Match the reference luminance so the palette keeps its contrast in both appearances.
        let endpoint = tint.relativeLuminance > target ? PrismRGBA(hex: 0) : PrismRGBA(hex: 0xFFFFFF)
        let ascending = endpoint.red == 1
        var low = 0.0
        var high = 1.0
        for _ in 0..<18 {
            let amount = (low + high) / 2
            let luminance = tint.mixed(with: endpoint, amount: amount).relativeLuminance
            if (luminance < target) == ascending {
                low = amount
            } else {
                high = amount
            }
        }
        return tint.mixed(with: endpoint, amount: (low + high) / 2).withAlpha(alpha)
    }
}
