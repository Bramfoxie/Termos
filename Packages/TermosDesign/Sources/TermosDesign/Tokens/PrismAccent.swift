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

    func base(systemColor: PrismRGBA?) -> PrismRGBA {
        switch self {
        case .violet: PrismRGBA(hex: 0x8B5CF6)
        case .blue: PrismRGBA(hex: 0x2977D8)
        case .teal: PrismRGBA(hex: 0x008D90)
        case .green: PrismRGBA(hex: 0x339342)
        case .orange: PrismRGBA(hex: 0xE0711D)
        case .pink: PrismRGBA(hex: 0xD54689)
        case .graphite: PrismRGBA(hex: 0x727272)
        case .system: systemColor ?? PrismAccent.blue.base(systemColor: nil)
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

    func harmonized(with tint: PrismRGBA) -> PrismRGBA {
        let chroma = max(red, green, blue) - min(red, green, blue)
        let tintChroma = max(tint.red, tint.green, tint.blue) - min(tint.red, tint.green, tint.blue)
        let gray = PrismRGBA(red: 0.5, green: 0.5, blue: 0.5)
        let strength = min(1, chroma / max(tintChroma, 0.01))
        return tinted(with: gray.mixed(with: tint, amount: strength))
    }
}
