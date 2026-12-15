import SwiftUI

/// The ten host colors. A host's color is the light source of every screen that shows it.
public enum HostColor: String, CaseIterable, Sendable, Codable, Identifiable {
    case coral
    case orange
    case amber
    case green
    case teal
    case blue
    case indigo
    case violet
    case pink
    case slate

    public var id: String { rawValue }

    public var rgba: PrismRGBA {
        switch self {
        case .coral: PrismRGBA(hex: 0xFF6B57)
        case .orange: PrismRGBA(hex: 0xFB7A35)
        case .amber: PrismRGBA(hex: 0xF59E0B)
        case .green: PrismRGBA(hex: 0x22C55E)
        case .teal: PrismRGBA(hex: 0x14B8A6)
        case .blue: PrismRGBA(hex: 0x3B82F6)
        case .indigo: PrismRGBA(hex: 0x6366F1)
        case .violet: PrismRGBA(hex: 0x8B5CF6)
        case .pink: PrismRGBA(hex: 0xEC4899)
        case .slate: PrismRGBA(hex: 0x64748B)
        }
    }

    public var color: Color { rgba.color }

    /// Top-left highlight of the glossy tile.
    public var tileHighlight: PrismRGBA { rgba.mixed(with: PrismRGBA(hex: 0xFFFFFF), amount: 0.45) }

    /// Bottom shade of the glossy tile.
    public var tileShade: PrismRGBA { rgba.mixed(with: PrismRGBA(hex: 0x000000), amount: 0.22) }

    /// The color at `opacity`, for washes, glows and tinted fills.
    public func wash(_ opacity: Double) -> Color { rgba.withAlpha(opacity).color }

    /// A wash from the top that fades out along a smoothstep curve. A linear fade stops with a
    /// visible crease where it reaches zero; this one meets zero with a flat slope.
    public func fadingWash(_ opacity: Double, endingAt end: UnitPoint) -> LinearGradient {
        let steps = 16
        let stops = (0...steps).map { index in
            let t = Double(index) / Double(steps)
            let smooth = t * t * (3 - 2 * t)
            return Gradient.Stop(color: wash(opacity * (1 - smooth)), location: t)
        }
        return LinearGradient(stops: stops, startPoint: UnitPoint(x: end.x, y: 0), endPoint: end)
    }
}

public enum PrismGradient {
    public static let brandStops: [PrismRGBA] = [
        PrismRGBA(hex: 0xFF7A59),
        PrismRGBA(hex: 0xF0459B),
        PrismRGBA(hex: 0x7357F6),
    ]

    /// The 135 degree coral, pink and violet gradient of the app mark and agent surfaces.
    public static var brand: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: brandStops[0].color, location: 0),
                .init(color: brandStops[1].color, location: 0.48),
                .init(color: brandStops[2].color, location: 1),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// Colors of the agent edge, in order around the angular gradient.
    public static let agentEdgeStops: [PrismRGBA] = [
        PrismRGBA(hex: 0xFF7A59),
        PrismRGBA(hex: 0xF0459B),
        PrismRGBA(hex: 0x7357F6),
        PrismRGBA(hex: 0x3B82F6),
        PrismRGBA(hex: 0x14B8A6),
        PrismRGBA(hex: 0xF5A524),
        PrismRGBA(hex: 0xFF7A59),
    ]
}
