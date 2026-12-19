import SwiftUI

/// The accent color of the app. It has two roles: a vivid fill that carries its own label,
/// and an ink for text and icons on the window and glass surfaces.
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

    /// The fill of an accent other than violet, whose values are in the color table.
    func fill(isDark: Bool, systemColor: PrismRGBA?) -> PrismRGBA {
        switch self {
        case .violet: PrismRGBA(hex: isDark ? 0xB5A4FF : 0x5033CF)
        case .blue: PrismRGBA(hex: isDark ? 0x409CFF : 0x0A6FF0)
        case .teal: PrismRGBA(hex: isDark ? 0x2DD4CF : 0x0FC2C0)
        case .green: PrismRGBA(hex: isDark ? 0x30D158 : 0x34C759)
        case .orange: PrismRGBA(hex: isDark ? 0xFF9F1F : 0xFF8A00)
        case .pink: PrismRGBA(hex: isDark ? 0xFF6BB0 : 0xFF4FA0)
        case .graphite: PrismRGBA(hex: isDark ? 0xA9ABB3 : 0x62646C)
        case .system: lightSource(systemColor: systemColor).labelable
        }
    }

    /// The ink of an accent with fixed colors. The system accent derives its ink from
    /// the macOS color instead.
    var ink: PrismColorEntry? {
        func entry(_ light: UInt32, _ dark: UInt32, _ lightContrast: UInt32, _ darkContrast: UInt32) -> PrismColorEntry {
            PrismColorEntry(
                light: PrismRGBA(hex: light), dark: PrismRGBA(hex: dark),
                lightContrast: PrismRGBA(hex: lightContrast), darkContrast: PrismRGBA(hex: darkContrast))
        }
        return switch self {
        case .violet, .system: nil
        case .blue: entry(0x004FB5, 0x8DBEFF, 0x00479F, 0xAFD0FF)
        case .teal: entry(0x005D62, 0x5FE3DF, 0x004F54, 0x8CF0EC)
        case .green: entry(0x056324, 0x6EE787, 0x04551F, 0x96F2A8)
        case .orange: entry(0x8F3B00, 0xFFB266, 0x7C3300, 0xFFC78F)
        case .pink: entry(0xA30D5E, 0xFF99C8, 0x8C0B51, 0xFFB8D9)
        case .graphite: entry(0x4C4E56, 0xC7C9D1, 0x3B3D44, 0xDADCE2)
        }
    }
}

extension PrismRGBA {
    static let lightLabel = PrismRGBA(hex: 0xFFFFFF)
    static let darkLabel = PrismRGBA(hex: 0x0D0C13)

    /// White where it reads on this fill, near-black otherwise.
    var label: PrismRGBA {
        contrastRatio(with: .lightLabel) >= 4.5 ? .lightLabel : .darkLabel
    }

    /// A few mid tones carry neither label at 4.5:1. They are lightened until one does.
    var labelable: PrismRGBA {
        var color = self
        while color.contrastRatio(with: color.label) < 4.5 {
            color = color.mixed(with: .lightLabel, amount: 0.02)
        }
        return color
    }

    /// This color at the luminance of `self`, in the hue of `tint`.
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
