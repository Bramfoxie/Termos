import SwiftUI

/// A row of the floating sidebar.
public struct SidebarRow: View {
    public enum Icon: Hashable, Sendable {
        /// An SF Symbol in the accent color.
        case symbol(String)
        /// A folder: the symbol in its color on a tinted square.
        case folder(HostSymbol, HostColor)
        /// A host tile.
        case host(HostSymbol, HostColor)
    }

    public enum Trailing: Hashable, Sendable {
        case none
        /// A plain count or short note, such as "4 active".
        case count(String)
        /// A green live dot with a count, for running sessions.
        case live(String)
        /// A filled warning badge with a count, for requests that wait for the user.
        case attention(String)
    }

    var title: String
    var icon: Icon
    var trailing: Trailing
    var isSelected: Bool
    var action: () -> Void

    public init(_ title: String, icon: Icon, trailing: Trailing = .none, isSelected: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.trailing = trailing
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                iconView
                Text(verbatim: title)
                    .prismText(.sidebarItem)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                trailingView
            }
        }
        .buttonStyle(SidebarRowStyle(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(accessibilityValue)
        .reportsSidebarItemFrame(title, kind: .row, isSelected: isSelected)
    }

    private var iconView: some View {
        SidebarIcon(icon: icon, size: PrismWindowLayout.sidebarIcon)
    }

    @Environment(\.prismAppearance) private var appearance

    @ViewBuilder private var trailingView: some View {
        switch trailing {
        case .none:
            EmptyView()
        case .count(let text):
            Text(verbatim: text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PrismColorToken.inkTertiary)
        case .live(let text):
            HStack(spacing: 5) {
                Circle()
                    .fill(PrismColorToken.statusOkText)
                    .frame(width: 6, height: 6)
                Text(verbatim: text)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PrismColorToken.statusOkText)
            }
        case .attention(let text):
            Text(verbatim: text)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(PrismColorToken.statusWarnRing.rgba(in: appearance).contrastingInk.color)
                .padding(.horizontal, 6)
                .frame(minWidth: 18, minHeight: 18)
                .background(Capsule().fill(PrismColorToken.statusWarnRing))
        }
    }

    private var accessibilityValue: Text {
        switch trailing {
        case .none: Text(verbatim: "")
        case .count(let text), .live(let text), .attention(let text): Text(verbatim: text)
        }
    }
}

struct SidebarIcon: View {
    var icon: SidebarRow.Icon
    var size: CGFloat

    var body: some View {
        switch icon {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: size * 0.68, weight: .medium))
                .foregroundStyle(PrismColorToken.accent)
                .frame(width: size, height: size)
        case .folder(let symbol, let color):
            FolderBadge(symbol: symbol, color: color, size: size)
        case .host(let symbol, let color):
            HostTile(symbol: symbol, color: color, size: size)
        }
    }
}

/// A square icon button of the collapsed sidebar, with the height and fills of a sidebar row. The title
/// is its tooltip and accessibility label; `badge` draws a live dot or a waiting count on the
/// corner, and a plain count only reaches VoiceOver.
public struct SidebarRailButton: View {
    var title: String
    var icon: SidebarRow.Icon
    var badge: SidebarRow.Trailing
    var isSelected: Bool
    var side: CGFloat
    var action: () -> Void

    public init(
        _ title: String, icon: SidebarRow.Icon, badge: SidebarRow.Trailing = .none, isSelected: Bool = false,
        side: CGFloat = 40, action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.badge = badge
        self.isSelected = isSelected
        self.side = side
        self.action = action
    }

    @Environment(\.prismAppearance) private var appearance

    public var body: some View {
        Button(action: action) {
            SidebarIcon(icon: icon, size: PrismWindowLayout.sidebarIcon)
                .frame(width: side, height: PrismWindowLayout.sidebarRow)
                .overlay(alignment: .topTrailing) { badgeView }
        }
        .buttonStyle(SidebarRowStyle(isSelected: isSelected, side: side))
        .help(Text(verbatim: title))
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(accessibilityValue)
        .reportsSidebarItemFrame(title, kind: .railButton, isSelected: isSelected)
    }

    @ViewBuilder private var badgeView: some View {
        switch badge {
        case .none, .count:
            EmptyView()
        case .live:
            Circle()
                .fill(PrismColorToken.statusOkText)
                .frame(width: 7, height: 7)
                .padding(3)
                .accessibilityHidden(true)
        case .attention(let text):
            Text(verbatim: text)
                .font(.system(size: 10, weight: .bold).monospacedDigit())
                .foregroundStyle(PrismColorToken.statusWarnRing.rgba(in: appearance).contrastingInk.color)
                .padding(.horizontal, 4)
                .frame(minWidth: 16, minHeight: 16)
                .background(Capsule().fill(PrismColorToken.statusWarnRing))
                .padding(2)
                .accessibilityHidden(true)
        }
    }

    private var accessibilityValue: Text {
        switch badge {
        case .none: Text(verbatim: "")
        case .count(let text), .live(let text), .attention(let text): Text(verbatim: text)
        }
    }
}

/// The frame of a `SidebarRow` or `SidebarRailButton` in the global coordinate space, which
/// is also the frame of its selection. Only debug builds report it, for layout tests.
public struct SidebarItemFrame: Equatable, Sendable {
    public enum Kind: Sendable {
        case row
        case railButton
    }

    public var title: String
    public var kind: Kind
    public var isSelected: Bool
    public var frame: CGRect
}

public struct SidebarItemFramesKey: PreferenceKey {
    public static let defaultValue: [SidebarItemFrame] = []

    public static func reduce(value: inout [SidebarItemFrame], nextValue: () -> [SidebarItemFrame]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    @ViewBuilder
    fileprivate func reportsSidebarItemFrame(_ title: String, kind: SidebarItemFrame.Kind, isSelected: Bool) -> some View {
#if DEBUG
        background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: SidebarItemFramesKey.self,
                    value: [SidebarItemFrame(title: title, kind: kind, isSelected: isSelected, frame: geometry.frame(in: .global))]
                )
            }
        }
#else
        self
#endif
    }
}

struct SidebarRowStyle: ButtonStyle {
    var isSelected: Bool
    /// The side of a square rail button; rows have the same height and are as wide as their content.
    var side: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowBody(configuration: configuration, isSelected: isSelected, side: side)
    }
}

struct SidebarRowBody: View {
    var configuration: ButtonStyleConfiguration
    var isSelected: Bool
    var side: CGFloat?

    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: configuration.isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        let shape = RoundedRectangle(cornerRadius: PrismRadius.sidebarItem, style: .continuous)
        configuration.label
            .padding(.leading, side == nil ? PrismWindowLayout.sidebarRowPadding : 0)
            .padding(.trailing, side == nil ? PrismWindowLayout.sidebarRowTrailing : 0)
            .frame(width: side, height: PrismWindowLayout.sidebarRow)
            .background {
                if isSelected {
                    shape
                        .fill(PrismColorToken.accentSoft)
                        .overlay(shape.strokeBorder(PrismSelectionStroke(), lineWidth: 0.5))
                } else if flags.isPressed {
                    shape.fill(PrismColorToken.hairlineStrong)
                } else if flags.isHovered {
                    shape.fill(PrismColorToken.hairline)
                }
            }
            .contentShape(shape)
            .prismFocusRing(flags.isFocused, in: shape)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismDisabledAppearance()
            .prismAnimation(PrismMotion.quick, value: flags)
    }
}

struct PrismSelectionStroke: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        PrismColorToken.accentFill.rgba(in: environment.prismAppearance).withAlpha(0.25).resolved
    }
}

public struct FolderBadge: View {
    var symbol: HostSymbol
    var color: HostColor
    var size: CGFloat

    public init(symbol: HostSymbol, color: HostColor, size: CGFloat = 22) {
        self.symbol = symbol
        self.color = color
        self.size = size
    }

    public var body: some View {
        Group {
            if case .system(let name) = symbol, let emoji = FolderIcon.emoji(in: name) {
                Text(verbatim: emoji)
                    .font(.system(size: size * 0.60))
                    .frame(width: size, height: size)
                    .background {
                        RoundedRectangle(cornerRadius: PrismRadius.tile(size), style: .continuous)
                            .fill(PrismColorToken.emojiTile)
                    }
            } else {
                SymbolTile(symbol: symbol, color: color, size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The small title above a group of sidebar rows, such as "Folders".
public struct SidebarSectionHeader: View {
    var title: String

    public init(_ title: String) {
        self.title = title
    }

    public var body: some View {
        Text(verbatim: title)
            .prismText(.sidebarSection)
            .foregroundStyle(PrismColorToken.inkTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 16, leading: 10, bottom: 6, trailing: 10))
            .accessibilityAddTraits(.isHeader)
    }
}

/// A section head on home: title with an optional link on the trailing side.
public struct SectionHeader: View {
    var title: String
    var actionTitle: String?
    var action: (() -> Void)?

    public init(_ title: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: title)
                .prismText(.sectionHead)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let actionTitle, let action {
                Button(action: action) { Text(verbatim: actionTitle) }
                    .buttonStyle(.prismLink)
            }
        }
        .padding(.horizontal, 2)
    }
}

/// The uppercase label above a form group, such as "CONNECTION".
public struct GroupLabel: View {
    var title: String

    public init(_ title: String) {
        self.title = title
    }

    public var body: some View {
        Text(verbatim: title)
            .prismText(.groupLabel)
            .foregroundStyle(PrismColorToken.inkTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The head of a side panel: accent symbol, title and a trailing note.
public struct PanelHeader: View {
    var title: String
    var systemImage: String
    var note: String?

    public init(_ title: String, systemImage: String, note: String? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.note = note
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PrismColorToken.accent)
            Text(verbatim: title)
                .prismText(.panelHead)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let note {
                Text(verbatim: note)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
        }
    }
}

/// A rounded group with hairlines between rows.
public struct PrismGroup<Content: View>: View {
    var content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
        VStack(spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                    if index > 0 {
                        PrismHairline()
                    }
                    subview
                }
            }
        }
        .clipShape(shape)
        .prismGlass(in: shape)
        .containerShape(shape)
    }
}

/// A list with hairlines between rows, as on the recent hosts screen.
public struct GlassList<Content: View>: View {
    var content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
        VStack(spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                    if index > 0 {
                        PrismHairline()
                    }
                    subview
                }
            }
        }
        .prismGlass(in: shape)
        .containerShape(shape)
    }
}
