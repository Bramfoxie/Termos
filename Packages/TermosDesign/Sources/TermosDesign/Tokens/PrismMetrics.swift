import SwiftUI

/// Corner radii.
///
/// A shape set into a window corner is concentric with it: its radius is the window radius
/// minus its inset. SwiftUI offers no window container shape on macOS 26, so
/// `ConcentricRectangle` resolves to square corners in a window and these values stand in.
public enum PrismRadius {
    /// The corner of a macOS 26 window with a toolbar, continuous; measured in screenshots of
    /// the main and settings windows.
    public static let window: CGFloat = 16
    /// The inset of a glass panel floating in the window, such as the sidebar.
    public static let windowPanelInset: CGFloat = 8
    /// The radius of a glass panel at `windowPanelInset` from the window corner.
    public static let windowPanel: CGFloat = concentric(window, inset: windowPanelInset)
    public static let alert: CGFloat = 26
    public static let sheet: CGFloat = 24
    public static let popover: CGFloat = 20
    public static let hero: CGFloat = 20
    public static let panel: CGFloat = 18
    public static let card: CGFloat = 16
    /// The gap between a row highlight of a glass list and the list edge or the separators.
    public static let listRowInset: CGFloat = 4
    /// A row highlight of a glass list, concentric with the card around the list.
    public static let listRow: CGFloat = concentric(card, inset: listRowInset)
    public static let preview: CGFloat = 14
    public static let group: CGFloat = 12
    public static let symbolCell: CGFloat = 11
    /// A row inside a window panel: no rounder than the panel around it.
    public static let sidebarItem: CGFloat = 6
    public static let field: CGFloat = 9
    public static let keyHint: CGFloat = 6

    /// The radius of a shape inset by `inset` inside a shape of radius `outer`.
    public static func concentric(_ outer: CGFloat, inset: CGFloat) -> CGFloat { max(outer - inset, 0) }

    /// Radius of a host tile of side `size`.
    public static func tile(_ size: CGFloat) -> CGFloat { size * 0.28 }
}

/// Placement of the main window parts. The sidebar, the top bar and the content keep one
/// gap from the window edge and from each other.
public enum PrismWindowLayout {
    public static let gap: CGFloat = PrismRadius.windowPanelInset
    /// The sidebar header row and the top bar. At `gap` from the top, a row of this height is
    /// centered on the window buttons, which a unified toolbar puts 19 points from the top.
    public static let barHeight: CGFloat = PrismControlSize.large.height
    /// The control size of the top bar.
    public static let barControl: PrismControlSize = .large
    /// The height of a sidebar item, the same in the expanded and the collapsed sidebar.
    public static let sidebarRow: CGFloat = 32
    /// The space between two sidebar items, the same in the expanded and the collapsed sidebar.
    public static let sidebarRowSpacing: CGFloat = 2
    /// The inset of a sidebar row from the sides of the expanded sidebar.
    public static let sidebarRowInset: CGFloat = 10
    /// The side of the icon of a sidebar item.
    public static let sidebarIcon: CGFloat = 22
    /// The inset of the icon from the leading edge of a sidebar row, the same as from its top
    /// and bottom, so the icon is in the middle of a square at the start of the row.
    public static let sidebarRowPadding: CGFloat = (sidebarRow - sidebarIcon) / 2
    /// The inset of the content from the trailing edge of a sidebar row.
    public static let sidebarRowTrailing: CGFloat = 10
    /// The distance from the leading edge of the sidebar to the middle of its icons.
    public static let sidebarIconAxis: CGFloat = sidebarRowInset + sidebarRowPadding + sidebarIcon / 2
    /// A collapsed sidebar item and its selection are a square of the row height.
    public static let railItem: CGFloat = sidebarRow
    /// The side of the logo tile on top of the collapsed sidebar.
    public static let railLogo: CGFloat = sidebarIcon
    /// The inset of the logo tile from the top and both sides of the collapsed sidebar, and
    /// from the divider under it.
    public static let railLogoInset: CGFloat = sidebarRowInset + sidebarRowPadding
    /// The collapsed sidebar keeps the icons and the leading edge of the selection where the
    /// expanded sidebar has them and is symmetric around them.
    public static let railWidth: CGFloat = 2 * sidebarIconAxis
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

    var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .small: PrismSpacing.s8
        case .regular: PrismSpacing.s12
        case .large: PrismSpacing.s16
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

enum PrismStroke {
    static let outline: CGFloat = 1
    static let focus: CGFloat = 2
}
