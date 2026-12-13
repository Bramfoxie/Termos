import SwiftUI

/// Capsule buttons of the Prism direction.
///
/// Focus follows the system Keyboard Navigation setting, like every macOS button; when a
/// button has focus it draws the Prism focus ring.
public struct PrismButtonStyle: ButtonStyle {
    public enum Kind: String, CaseIterable, Sendable {
        /// Accent fill. One per surface.
        case primary
        /// Glass capsule.
        case secondary
        /// Glass capsule with red text, for actions that delete or reject.
        case destructive
        /// Red fill, for a destructive action that is the default of its surface.
        case destructiveProminent
        /// Accent text without a background, for "Show all" and similar.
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
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        let flags = InteractionFlags(
            hovered: isHovering && isEnabled,
            pressed: configuration.isPressed,
            focused: isFocused,
            enabled: isEnabled,
            forced: forced
        )
        Group {
            if kind == .link {
                configuration.label
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PrismColorToken.accent)
                    .underline(flags.isHovered)
                    .opacity(flags.isPressed ? 0.65 : 1)
                    .padding(.horizontal, 2)
                    .contentShape(Rectangle())
                    .prismFocusRing(flags.isFocused, in: RoundedRectangle(cornerRadius: 4))
            } else {
                configuration.label
                    .font(.system(size: size.fontSize, weight: .semibold))
                    .labelStyle(PrismButtonLabelStyle())
                    .lineLimit(1)
                    .foregroundStyle(foreground)
                    .padding(.horizontal, size.horizontalPadding)
                    .frame(height: size.height)
                    .frame(maxWidth: fullWidth ? .infinity : nil)
                    .background { background(flags) }
                    .contentShape(Capsule())
                    .scaleEffect(flags.isPressed ? 0.97 : 1)
                    .prismFocusRing(flags.isFocused, in: Capsule())
            }
        }
        .onHover { isHovering = $0 }
        .focusEffectDisabled()
        .prismDisabledAppearance()
        .prismAnimation(PrismMotion.quick, value: flags)
    }

    private var foreground: Color {
        switch kind {
        case .primary: PrismColorToken.onAccent.color(in: appearance)
        case .destructiveProminent: appearance.isDark ? PrismRGBA(hex: 0x0D0C13).color : .white
        case .destructive: PrismColorToken.statusBadText.color(in: appearance)
        case .secondary, .link: PrismColorToken.inkPrimary.color(in: appearance)
        }
    }

    @ViewBuilder private func background(_ flags: InteractionFlags) -> some View {
        switch kind {
        case .primary, .destructiveProminent:
            let base = (kind == .primary ? PrismColorToken.accent : PrismColorToken.statusBadText).rgba(in: appearance)
            let fill = flags.isPressed
                ? base.mixed(with: PrismRGBA(hex: 0x000000), amount: 0.12)
                : flags.isHovered ? base.mixed(with: PrismRGBA(hex: 0xFFFFFF), amount: 0.1) : base
            Capsule()
                .fill(
                    fill.color
                        .shadow(.inner(color: .white.opacity(0.35), radius: 0, x: 0, y: 1))
                )
                .overlay(Capsule().inset(by: -0.25).stroke(.black.opacity(0.15), lineWidth: 0.5))
                .shadow(color: base.withAlpha(flags.isPressed ? 0.3 : 0.5).color, radius: 6, y: 5)
        case .secondary, .destructive:
            Capsule()
                .fill(.clear)
                .prismGlass(in: Capsule(), level: flags.isHovered ? .bright : .strong, interactive: true)
                .overlay {
                    if flags.isPressed {
                        Capsule().fill(PrismColorToken.hairline)
                    }
                }
        case .link:
            EmptyView()
        }
    }
}

struct PrismButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
                .font(.system(size: 13, weight: .semibold))
            configuration.title
        }
    }
}

/// A round icon-only button. `isActive` shows it as switched on, as in a toolbar group.
public struct PrismIconButton: View {
    public enum Style: Sendable {
        /// A glass circle of its own.
        case glass
        /// No background until hovered, for use inside a `ToolbarGroup`.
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
        diameter: CGFloat = 30,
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
        let width = style == .toolbar ? diameter + 6 : diameter
        configuration.label
            .font(.system(size: diameter * 0.5, weight: .medium))
            .foregroundStyle(isActive ? PrismColorToken.accent : flags.isHovered ? PrismColorToken.inkPrimary : PrismColorToken.inkSecondary)
            .frame(width: width, height: diameter)
            .background { background(flags) }
            .contentShape(Capsule())
            .scaleEffect(flags.isPressed ? 0.94 : 1)
            .prismFocusRing(flags.isFocused, in: Capsule())
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismDisabledAppearance()
            .prismAnimation(PrismMotion.quick, value: flags)
    }

    @ViewBuilder private func background(_ flags: InteractionFlags) -> some View {
        switch style {
        case .glass:
            Capsule()
                .fill(.clear)
                .prismGlass(in: Capsule(), level: flags.isHovered ? .bright : .strong, interactive: true)
                .overlay {
                    if isActive {
                        Capsule().fill(PrismColorToken.accentSoft)
                    }
                    if flags.isPressed {
                        Capsule().fill(PrismColorToken.hairline)
                    }
                }
        case .toolbar:
            if isActive {
                Capsule()
                    .fill(PrismColorToken.glassBright)
                    .shadow(color: .black.opacity(0.1), radius: 1.5, y: 1)
                    .overlay(Capsule().strokeBorder(PrismColorToken.rimHighlight, lineWidth: 0.5))
            } else if flags.isPressed {
                Capsule().fill(PrismColorToken.hairlineStrong)
            } else if flags.isHovered {
                Capsule().fill(PrismColorToken.hairline)
            }
        }
    }
}

/// A glass capsule that holds toolbar icon buttons and text buttons side by side.
public struct ToolbarGroup<Content: View>: View {
    var content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        HStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 3)
        .frame(height: 36)
        .prismGlass(in: Capsule())
    }
}

/// A text button for use inside a `ToolbarGroup`, such as "New host".
public struct ToolbarTextButton: View {
    var title: String
    var systemImage: String?
    var action: () -> Void

    public init(_ title: String, systemImage: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 14, weight: .medium))
                }
                Text(verbatim: title)
            }
        }
        .buttonStyle(ToolbarTextButtonStyle())
    }
}

struct ToolbarTextButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ToolbarTextButtonBody(configuration: configuration)
    }
}

struct ToolbarTextButtonBody: View {
    var configuration: ButtonStyleConfiguration
    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: configuration.isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(PrismColorToken.inkPrimary)
            .padding(.leading, 9)
            .padding(.trailing, 12)
            .frame(height: 30)
            .background {
                if flags.isPressed {
                    Capsule().fill(PrismColorToken.hairlineStrong)
                } else if flags.isHovered {
                    Capsule().fill(PrismColorToken.hairline)
                }
            }
            .contentShape(Capsule())
            .prismFocusRing(flags.isFocused, in: Capsule())
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismDisabledAppearance()
    }
}

/// A keyboard key, as in the shortcut hint of the quick connect field.
public struct KeyHint: View {
    var key: String
    var onAccent: Bool
    @Environment(\.prismAppearance) private var appearance

    public init(_ key: String, onAccent: Bool = false) {
        self.key = key
        self.onAccent = onAccent
    }

    public var body: some View {
        Text(verbatim: key)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(onAccent ? AnyShapeStyle(.foreground) : AnyShapeStyle(PrismColorToken.inkSecondary))
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 20)
            .background {
                let shape = RoundedRectangle(cornerRadius: PrismRadius.keyHint, style: .continuous)
                if onAccent {
                    shape.fill(.white.opacity(0.2))
                } else {
                    shape
                        .fill(PrismColorToken.field)
                        .overlay(shape.strokeBorder(PrismColorToken.hairlineStrong, lineWidth: 0.5))
                        .shadow(color: PrismColorToken.hairlineStrong.color(in: appearance), radius: 0, y: 1)
                }
            }
            .accessibilityHidden(true)
    }
}
