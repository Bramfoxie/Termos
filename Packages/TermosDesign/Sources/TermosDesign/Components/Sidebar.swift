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
    }

    @ViewBuilder private var iconView: some View {
        switch icon {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(PrismColorToken.accent)
                .frame(width: 22, height: 22)
        case .folder(let symbol, let color):
            FolderBadge(symbol: symbol, color: color, size: 22)
        case .host(let symbol, let color):
            HostTile(symbol: symbol, color: color, size: 22)
        }
    }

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
                    .fill(PrismColorToken.statusOkRing)
                    .frame(width: 6, height: 6)
                    .background(Circle().fill(PrismColorToken.statusOkRing).opacity(0.25).padding(-3))
                Text(verbatim: text)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PrismColorToken.statusOkText)
            }
        case .attention(let text):
            Text(verbatim: text)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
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

struct SidebarRowStyle: ButtonStyle {
    var isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowBody(configuration: configuration, isSelected: isSelected)
    }
}

struct SidebarRowBody: View {
    var configuration: ButtonStyleConfiguration
    var isSelected: Bool

    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: configuration.isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        let shape = RoundedRectangle(cornerRadius: PrismRadius.sidebarItem, style: .continuous)
        configuration.label
            .padding(.horizontal, 10)
            .frame(height: 32)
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
        PrismColorToken.accent.rgba(in: environment.prismAppearance).withAlpha(0.25).resolved
    }
}

/// A folder symbol in its color on a tinted rounded square.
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
        HostSymbolImage(symbol, size: size * 0.66, weight: .semibold)
            .foregroundStyle(color.color)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
                    .fill(color.wash(0.18))
            )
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

/// A rounded group of rows on the field fill, with hairlines between rows.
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
                        Rectangle()
                            .fill(PrismColorToken.hairline)
                            .frame(height: 0.5)
                    }
                    subview
                }
            }
        }
        .background(shape.fill(PrismColorToken.field))
        .overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
        .clipShape(shape)
    }
}

/// A list of rows on glass with hairlines between rows, as the recent hosts on home.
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
                        Rectangle()
                            .fill(PrismColorToken.hairline)
                            .frame(height: 0.5)
                    }
                    subview
                }
            }
        }
        .padding(.vertical, 4)
        .prismGlass(in: shape)
        .containerShape(shape)
    }
}
