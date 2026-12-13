import SwiftUI

/// Corner radii, concentric with the 26 point window radius.
public enum PrismRadius {
    public static let window: CGFloat = 26
    public static let alert: CGFloat = 26
    public static let sheet: CGFloat = 24
    public static let popover: CGFloat = 20
    public static let hero: CGFloat = 20
    public static let panel: CGFloat = 18
    public static let card: CGFloat = 16
    public static let preview: CGFloat = 14
    public static let group: CGFloat = 12
    public static let symbolCell: CGFloat = 11
    public static let sidebarItem: CGFloat = 10
    public static let field: CGFloat = 9
    public static let keyHint: CGFloat = 6

    /// Radius of a host tile of side `size`.
    public static func tile(_ size: CGFloat) -> CGFloat { size * 0.28 }
}

/// The spacing scale. Layouts use only these values.
public enum PrismSpacing {
    public static let s4: CGFloat = 4
    public static let s8: CGFloat = 8
    public static let s12: CGFloat = 12
    public static let s16: CGFloat = 16
    public static let s24: CGFloat = 24
    public static let s32: CGFloat = 32
    public static let s40: CGFloat = 40
    public static let s48: CGFloat = 48

    public static let scale: [CGFloat] = [s4, s8, s12, s16, s24, s32, s40, s48]
}

/// Control heights.
public enum PrismControlSize: CaseIterable, Sendable {
    case small
    case regular
    case large

    public var height: CGFloat {
        switch self {
        case .small: 26
        case .regular: 30
        case .large: 36
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .small: 10
        case .regular: 14
        case .large: 18
        }
    }

    var fontSize: CGFloat {
        switch self {
        case .small: 12
        case .regular: 13
        case .large: 14
        }
    }
}
