import SwiftUI

public struct PrismButtonStyle: ButtonStyle {
    public enum Kind: String, CaseIterable, Sendable {
        /// Accent fill. One per surface.
        case primary
        case secondary
        case destructive
        /// Red fill, for a destructive action that is the default of its surface.
        case destructiveProminent
        /// Accent text for secondary navigation.
        case link
    }

    var kind: Kind
    var size: PrismControlSize
    var fullWidth: Bool

    public init(_ kind: Kind, size: PrismControlSize = .regular, fullWidth: Bool = false) {
        self.kind = kind
        self.size = size
        self.fullWidth = fullWidth
    }

    public func makeBody(configuration: Configuration) -> some View {
        PrismButtonBody(configuration: configuration, kind: kind, size: size, fullWidth: fullWidth)
    }
}

extension ButtonStyle where Self == PrismButtonStyle {
    public static var prismPrimary: PrismButtonStyle { PrismButtonStyle(.primary) }
    public static var prismSecondary: PrismButtonStyle { PrismButtonStyle(.secondary) }
    public static var prismDestructive: PrismButtonStyle { PrismButtonStyle(.destructive) }
    public static var prismLink: PrismButtonStyle { PrismButtonStyle(.link) }

    public static func prism(_ kind: PrismButtonStyle.Kind, size: PrismControlSize = .regular, fullWidth: Bool = false) -> PrismButtonStyle {
        PrismButtonStyle(kind, size: size, fullWidth: fullWidth)
    }
}

struct PrismButtonBody: View {
    var configuration: ButtonStyleConfiguration
    var kind: PrismButtonStyle.Kind
    var size: PrismControlSize
    var fullWidth: Bool

    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(
            hovered: isHovering && isEnabled,
            pressed: configuration.isPressed,
            focused: isFocused,
            enabled: isEnabled,
            forced: forced
        )
        configuration.label
            .font(.system(size: size.fontSize, weight: .semibold))
            .labelStyle(PrismButtonLabelStyle())
            .lineLimit(1)
            .foregroundStyle(kind.ink(isEnabled: isEnabled))
            .padding(.horizontal, size.horizontalPadding)
            .frame(height: size.height)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .controlChrome(size: size, flags: flags, solid: kind.solid)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismAnimation(PrismMotion.quick, value: flags)
    }
}

extension PrismButtonStyle.Kind {
    func ink(isEnabled: Bool) -> PrismColorToken {
        isEnabled ? foreground : .disabledInk
    }

    var foreground: PrismColorToken {
        switch self {
        case .primary: .onAccent
        case .destructiveProminent: .onStatus
        case .destructive: .statusBadText
        case .secondary: .inkPrimary
        case .link: .accent
        }
    }

    var solid: PrismColorToken? {
        switch self {
        case .primary: .accentFill
        case .destructiveProminent: .statusBadText
        default: nil
        }
    }
}

struct PrismButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: PrismSpacing.s8) {
            configuration.icon
            configuration.title
        }
    }
}

/// `isActive` marks a toggled toolbar action.
public struct PrismIconButton: View {
    public enum Style: Sendable {
        case glass
        case plain
        /// Adds horizontal space inside a toolbar group.
        case toolbar
    }

    var systemImage: String
    var accessibilityLabel: String
    var isActive: Bool
    var style: Style
    var diameter: CGFloat
    var action: () -> Void

    public init(
        systemImage: String,
        accessibilityLabel: String,
        isActive: Bool = false,
        style: Style = .glass,
        diameter: CGFloat = PrismControlSize.regular.height,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.accessibilityLabel = accessibilityLabel
        self.isActive = isActive
        self.style = style
        self.diameter = diameter
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(PrismIconButtonStyle(isActive: isActive, style: style, diameter: diameter))
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help(Text(verbatim: accessibilityLabel))
    }
}

struct PrismIconButtonStyle: ButtonStyle {
    var isActive: Bool
    var style: PrismIconButton.Style
    var diameter: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        PrismIconButtonBody(configuration: configuration, isActive: isActive, style: style, diameter: diameter)
    }
}

struct PrismIconButtonBody: View {
    var configuration: ButtonStyleConfiguration
    var isActive: Bool
    var style: PrismIconButton.Style
    var diameter: CGFloat

    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: configuration.isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        let size = PrismControlSize.allCases.min { abs($0.height - diameter) < abs($1.height - diameter) } ?? .regular
        let width = size.height + (style == .toolbar ? PrismSpacing.s4 : 0)
        let shape = size.shape
        configuration.label
            .font(.system(size: size.fontSize, weight: .semibold))
            .foregroundStyle(!isEnabled ? PrismColorToken.disabledInk : isActive ? .onAccent : .inkSecondary)
            .frame(width: width, height: size.height)
            .modifier(IconButtonChrome(plain: style == .plain, size: size, flags: flags, solid: isActive ? .accentFill : nil))
            .contentShape(shape)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismAnimation(PrismMotion.quick, value: flags)
    }
}

private struct IconButtonChrome: ViewModifier {
    var plain: Bool
    var size: PrismControlSize
    var flags: InteractionFlags
    var solid: PrismColorToken?

    @ViewBuilder func body(content: Content) -> some View {
        if plain {
            let fill = solid ?? (flags.isPressed ? .controlPressed : flags.isHovered ? .controlHover : nil)
            content
                .background {
                    if let fill { size.shape.fill(fill) }
                }
                .prismFocusRing(flags.isFocused, in: size.shape)
        } else {
            content.controlChrome(size: size, flags: flags, solid: solid)
        }
    }
}

/// A glass backing for adjacent toolbar controls.
public struct ToolbarGroup<Content: View>: View {
    var content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        HStack(spacing: PrismSpacing.s8) {
            content
        }
        .padding(PrismSpacing.s4)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.group), level: .regular)
        .environment(\.prismGlassBacking, .liquid)
    }
}

/// A text button for use inside a `ToolbarGroup`, such as "New host".
public struct ToolbarTextButton: View {
    var title: String
    var systemImage: String?
    var size: PrismControlSize
    var action: () -> Void

    public init(_ title: String, systemImage: String? = nil, size: PrismControlSize = .regular, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.size = size
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: PrismSpacing.s8) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 14, weight: .medium))
                }
                Text(verbatim: title)
            }
        }
        .buttonStyle(.prism(.secondary, size: size))
    }
}

/// A menu button for toolbars and page headers.
public struct ToolbarMenuButton<MenuContent: View>: View {
    var accessibilityLabel: String
    var systemImage: String
    var title: String?
    var size: PrismControlSize
    var menu: MenuContent

    @FocusState private var isFocused: Bool
    @State private var isHovering = false
    @Environment(\.prismForcedInteraction) private var forced
    @Environment(\.isEnabled) private var isEnabled

    public init(
        accessibilityLabel: String, systemImage: String = "chevron.down", title: String? = nil,
        size: PrismControlSize = .regular, @ViewBuilder menu: () -> MenuContent
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.systemImage = systemImage
        self.title = title
        self.size = size
        self.menu = menu()
    }

    public var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: false, focused: isFocused, enabled: isEnabled, forced: forced)
        Menu {
            menu
        } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                if let title {
                    Text(verbatim: title)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
            }
            .font(.system(size: size.fontSize, weight: .semibold))
            .foregroundStyle(isEnabled ? PrismColorToken.inkSecondary : .disabledInk)
            .padding(.horizontal, title == nil ? 0 : 10)
            .frame(minWidth: size.height)
            .frame(height: size.height)
            .controlChrome(size: size, flags: flags)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .focused($isFocused)
        .focusEffectDisabled()
        .onHover { isHovering = $0 }
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .help(Text(verbatim: accessibilityLabel))
    }
}

/// A keyboard key, as in the shortcut hint of the quick connect field.
public struct KeyHint: View {
    var key: String
    var onAccent: Bool

    public init(_ key: String, onAccent: Bool = false) {
        self.key = key
        self.onAccent = onAccent
    }

    public var body: some View {
        Text(verbatim: key)
            .font(PrismTextStyle.caption.font)
            .foregroundStyle(onAccent ? AnyShapeStyle(.foreground) : AnyShapeStyle(PrismColorToken.inkSecondary))
            .padding(.horizontal, PrismSpacing.s4)
            .frame(minWidth: 20, minHeight: 20)
            .background {
                if !onAccent {
                    let shape = RoundedRectangle(cornerRadius: PrismRadius.keyHint)
                    shape.fill(PrismColorToken.surface)
                        .overlay(shape.strokeBorder(PrismColorToken.surfaceOutline, lineWidth: PrismStroke.outline))
                }
            }
            .accessibilityHidden(true)
    }
}
