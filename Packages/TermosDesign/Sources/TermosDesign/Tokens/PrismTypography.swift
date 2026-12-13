import SwiftUI

/// Text styles of the Prism direction. The system font switches to SF Pro Display above
/// 20 points on its own; monospaced styles use SF Mono.
public enum PrismTextStyle: String, CaseIterable, Sendable {
    /// 32 bold, screen titles.
    case title
    /// 22 bold, the name in a host sheet.
    case sheetTitle
    /// 17 bold, sheet headers.
    case heading
    /// 15 semibold, section heads on home and alert titles.
    case sectionHead
    /// 14 semibold, panel heads.
    case panelHead
    /// 13.5 semibold, card titles.
    case cardTitle
    /// 13.5 medium, sidebar items.
    case sidebarItem
    /// 13 regular, body text.
    case body
    /// 13 semibold, emphasized body text and button labels.
    case bodyEmphasis
    /// 12.5 regular.
    case callout
    /// 12 regular, secondary lines.
    case caption
    /// 12 semibold, status words.
    case status
    /// 11.5 semibold uppercase, the date above the home title.
    case overline
    /// 11 semibold uppercase, labels above form groups.
    case groupLabel
    /// 11 semibold, sidebar section titles.
    case sidebarSection
    /// 13 SF Mono, addresses in fields and terminal text.
    case mono
    /// 12 SF Mono, addresses in lists.
    case monoSmall
    /// 11 SF Mono, routes and transfer details.
    case monoCaption

    public var size: CGFloat {
        switch self {
        case .title: 32
        case .sheetTitle: 22
        case .heading: 17
        case .sectionHead: 15
        case .panelHead: 14
        case .cardTitle, .sidebarItem: 13.5
        case .body, .bodyEmphasis, .mono: 13
        case .callout: 12.5
        case .caption, .status, .monoSmall: 12
        case .overline: 11.5
        case .groupLabel, .sidebarSection, .monoCaption: 11
        }
    }

    public var weight: Font.Weight {
        switch self {
        case .title, .sheetTitle, .heading: .bold
        case .sectionHead, .panelHead, .cardTitle, .bodyEmphasis, .status, .overline, .groupLabel, .sidebarSection: .semibold
        case .sidebarItem: .medium
        case .body, .callout, .caption, .mono, .monoSmall, .monoCaption: .regular
        }
    }

    public var isMonospaced: Bool {
        switch self {
        case .mono, .monoSmall, .monoCaption: true
        default: false
        }
    }

    public var isUppercase: Bool {
        switch self {
        case .overline, .groupLabel: true
        default: false
        }
    }

    /// Tracking in points.
    public var tracking: CGFloat {
        switch self {
        case .title: -0.8
        case .sheetTitle: -0.44
        case .sectionHead: -0.08
        case .cardTitle: -0.1
        case .overline: 0.7
        case .groupLabel, .sidebarSection: 0.44
        default: 0
        }
    }

    public var font: Font {
        .system(size: size, weight: weight, design: isMonospaced ? .monospaced : .default)
    }
}

extension View {
    /// Applies font, tracking and case of a Prism text style.
    public func prismText(_ style: PrismTextStyle) -> some View {
        font(style.font)
            .tracking(style.tracking)
            .textCase(style.isUppercase ? .uppercase : nil)
    }
}
