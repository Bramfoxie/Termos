import SwiftUI

/// Arrow key handling shared by the pickers: one focus stop for the whole control, arrows move
/// the selection, and VoiceOver sees each option as a button with the selected trait.
struct ArrowSelection: ViewModifier {
    var count: Int
    var columns: Int
    var index: Int?
    var select: (Int) -> Void

    func body(content: Content) -> some View {
        content
            .focusable(interactions: .activate)
            .onKeyPress(.leftArrow) { move(-1) }
            .onKeyPress(.rightArrow) { move(1) }
            .onKeyPress(.upArrow) { columns > 1 ? move(-columns) : move(-1) }
            .onKeyPress(.downArrow) { columns > 1 ? move(columns) : move(1) }
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        let current = index ?? 0
        let next = min(max(current + delta, 0), count - 1)
        if next != current || index == nil {
            select(next)
        }
        return .handled
    }
}

public struct PrismSegment<Value: Hashable>: Identifiable {
    public var value: Value
    public var title: String?
    public var systemImage: String?
    public var accessibilityLabel: String

    public var id: Value { value }

    public init(_ value: Value, title: String? = nil, systemImage: String? = nil, accessibilityLabel: String? = nil) {
        self.value = value
        self.title = title
        self.systemImage = systemImage
        self.accessibilityLabel = accessibilityLabel ?? title ?? ""
    }
}

/// A capsule segmented control with a raised glass thumb.
public struct PrismSegmentedControl<Value: Hashable>: View {
    public enum Style: Sendable {
        /// On the field fill, for forms.
        case field
        /// On glass, for toolbars.
        case glass
    }

    @Binding var selection: Value
    var segments: [PrismSegment<Value>]
    var style: Style
    var fillsWidth: Bool

    @Namespace private var thumb
    @FocusState private var isFocused: Bool
    @State private var hovered: Value?
    @Environment(\.prismForcedInteraction) private var forced
    @Environment(\.isEnabled) private var isEnabled

    public init(selection: Binding<Value>, segments: [PrismSegment<Value>], style: Style = .field, fillsWidth: Bool = false) {
        self._selection = selection
        self.segments = segments
        self.style = style
        self.fillsWidth = fillsWidth
    }

    public var body: some View {
        let selectedIndex = segments.firstIndex { $0.value == selection }
        HStack(spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                segmentView(segment, isSelected: index == selectedIndex)
            }
        }
        .padding(3)
        .background {
            if style == .field {
                Capsule()
                    .fill(PrismColorToken.field)
                    .overlay(Capsule().strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
            } else {
                Capsule().fill(.clear).prismGlass(in: Capsule())
            }
        }
        .prismFocusRing(isFocused || forced == .focused, in: Capsule())
        .modifier(ArrowSelection(count: segments.count, columns: 1, index: selectedIndex) { selection = segments[$0].value })
        .focused($isFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
        .prismDisabledAppearance()
        .prismAnimation(PrismMotion.emphasized, value: selection)
    }

    private func segmentView(_ segment: PrismSegment<Value>, isSelected: Bool) -> some View {
        let isHovered = isEnabled && (hovered == segment.value || (forced == .hover && !isSelected && segment.value == segments.last?.value))
        return HStack(spacing: 6) {
            if let systemImage = segment.systemImage {
                Image(systemName: systemImage).font(.system(size: 13, weight: .medium))
            }
            if let title = segment.title {
                Text(verbatim: title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            }
        }
        .foregroundStyle(isSelected || isHovered ? PrismColorToken.inkPrimary : PrismColorToken.inkSecondary)
        .padding(.horizontal, segment.title == nil ? 0 : 12)
        .frame(width: segment.title == nil ? 34 : nil, height: 26)
        .frame(maxWidth: fillsWidth ? .infinity : nil)
        .background {
            if isSelected {
                Capsule()
                    .fill(PrismColorToken.glassBright)
                    .overlay(Capsule().strokeBorder(PrismColorToken.rimHighlight, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
                    .matchedGeometryEffect(id: "thumb", in: thumb)
            } else if isHovered {
                Capsule().fill(PrismColorToken.hairline)
            }
        }
        .contentShape(Capsule())
        .onTapGesture { selection = segment.value }
        .onHover { hovered = $0 ? segment.value : (hovered == segment.value ? nil : hovered) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: segment.accessibilityLabel))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selection = segment.value }
    }
}

/// The ten host colors as round swatches.
public struct ColorSwatchPicker: View {
    @Binding var selection: HostColor
    var colors: [HostColor]
    var spacing: CGFloat
    var colorName: (HostColor) -> String

    @FocusState private var isFocused: Bool
    @State private var hovered: HostColor?
    @Environment(\.prismForcedInteraction) private var forced

    /// - Parameter colorName: the localized name of each color, read by VoiceOver.
    public init(
        selection: Binding<HostColor>,
        colors: [HostColor] = HostColor.allCases,
        spacing: CGFloat = 7,
        colorName: @escaping (HostColor) -> String
    ) {
        self._selection = selection
        self.colors = colors
        self.spacing = spacing
        self.colorName = colorName
    }

    public var body: some View {
        let selectedIndex = colors.firstIndex(of: selection)
        HStack(spacing: spacing) {
            ForEach(colors) { color in
                swatch(color, isSelected: color == selection)
            }
        }
        .padding(4)
        .modifier(ArrowSelection(count: colors.count, columns: 1, index: selectedIndex) { selection = colors[$0] })
        .focused($isFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
        .prismDisabledAppearance()
        .prismAnimation(PrismMotion.quick, value: selection)
    }

    private func swatch(_ color: HostColor, isSelected: Bool) -> some View {
        let focused = (isFocused || forced == .focused) && isSelected
        let isHovered = hovered == color || (forced == .hover && color == colors.last && !isSelected)
        return Circle()
            .fill(color.color.shadow(.inner(color: .white.opacity(0.4), radius: 0, y: 1)))
            .overlay(Circle().strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
            .frame(width: 24, height: 24)
            .background {
                if isSelected {
                    Circle()
                        .inset(by: -4)
                        .fill(color.color)
                        .overlay(Circle().inset(by: -2).fill(PrismColorToken.background))
                }
            }
            .prismFocusRing(focused, in: Circle().inset(by: -4))
            .scaleEffect(isHovered && !isSelected ? 1.12 : 1)
            .contentShape(Circle())
            .onTapGesture { selection = color }
            .onHover { hovered = $0 ? color : (hovered == color ? nil : hovered) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: colorName(color)))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { selection = color }
    }
}

/// A grid of host symbols. The selected cell is tinted with `tint`.
public struct SymbolPickerGrid: View {
    @Binding var selection: HostSymbol
    var symbols: [HostSymbol]
    var tint: HostColor
    var columns: Int
    var symbolName: (HostSymbol) -> String

    @FocusState private var isFocused: Bool
    @State private var hovered: HostSymbol?
    @Environment(\.prismForcedInteraction) private var forced

    /// - Parameter symbolName: the localized name of each symbol, read by VoiceOver.
    public init(
        selection: Binding<HostSymbol>,
        symbols: [HostSymbol] = HostSymbol.pickerSet,
        tint: HostColor,
        columns: Int = 6,
        symbolName: @escaping (HostSymbol) -> String
    ) {
        self._selection = selection
        self.symbols = symbols
        self.tint = tint
        self.columns = columns
        self.symbolName = symbolName
    }

    public var body: some View {
        let selectedIndex = symbols.firstIndex(of: selection)
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(38), spacing: 8), count: columns), alignment: .leading, spacing: 8) {
            ForEach(symbols, id: \.self) { symbol in
                cell(symbol, isSelected: symbol == selection)
            }
        }
        .padding(4)
        .modifier(ArrowSelection(count: symbols.count, columns: columns, index: selectedIndex) { selection = symbols[$0] })
        .focused($isFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
        .prismDisabledAppearance()
    }

    private func cell(_ symbol: HostSymbol, isSelected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.symbolCell, style: .continuous)
        let focused = (isFocused || forced == .focused) && isSelected
        let isHovered = hovered == symbol || (forced == .hover && symbol == symbols.last && !isSelected)
        return HostSymbolImage(symbol, size: 18, weight: .medium)
            .foregroundStyle(isSelected ? AnyShapeStyle(tint.color) : AnyShapeStyle(isHovered ? PrismColorToken.inkPrimary : PrismColorToken.inkSecondary))
            .frame(width: 38, height: 38)
            .background {
                if isSelected {
                    shape.fill(tint.wash(0.22)).overlay(shape.strokeBorder(tint.color, lineWidth: 1.5))
                } else {
                    shape
                        .fill(isHovered ? AnyShapeStyle(PrismColorToken.glassBright) : AnyShapeStyle(PrismColorToken.field))
                        .overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                }
            }
            .prismFocusRing(focused, in: shape)
            .contentShape(shape)
            .onTapGesture { selection = symbol }
            .onHover { hovered = $0 ? symbol : (hovered == symbol ? nil : hovered) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: symbolName(symbol)))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { selection = symbol }
    }
}

/// The Prism switch: green track when on.
public struct PrismSwitchToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        PrismSwitchBody(configuration: configuration)
    }
}

struct PrismSwitchBody: View {
    var configuration: ToggleStyleConfiguration
    @Environment(\.isFocused) private var isFocused
    @Environment(\.prismForcedInteraction) private var forced
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 8)
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? PrismColorToken.statusOkRing : PrismColorToken.hairlineStrong)
                    .overlay(Capsule().strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                    .padding(2)
                    .scaleEffect(forced == .pressed ? 0.9 : 1)
            }
            .frame(width: 38, height: 22)
            .brightness(isHovering || forced == .hover ? -0.03 : 0)
            .prismFocusRing(isFocused || forced == .focused, in: Capsule())
            .onTapGesture { configuration.isOn.toggle() }
            .onHover { isHovering = $0 }
        }
        .focusEffectDisabled()
        .prismDisabledAppearance()
        .prismAnimation(PrismMotion.emphasized, value: configuration.isOn)
    }
}

/// A form row with a title, optional detail and symbol, and a switch on the trailing side.
public struct ToggleRow: View {
    var title: String
    var subtitle: String?
    var systemImage: String?
    @Binding var isOn: Bool

    public init(_ title: String, subtitle: String? = nil, systemImage: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self._isOn = isOn
    }

    public var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 12) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .frame(width: 16)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                    }
                }
            }
        }
        .toggleStyle(PrismSwitchToggleStyle())
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .padding(.vertical, subtitle == nil ? 0 : 6)
    }
}

/// A row of a custom menu or popover list.
public struct MenuRow: View {
    var title: String
    var systemImage: String?
    var shortcut: String?
    var isChecked: Bool
    var isDestructive: Bool
    var action: () -> Void

    public init(
        _ title: String,
        systemImage: String? = nil,
        shortcut: String? = nil,
        isChecked: Bool = false,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.shortcut = shortcut
        self.isChecked = isChecked
        self.isDestructive = isDestructive
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .opacity(isChecked ? 1 : 0)
                    .frame(width: 12)
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 18)
                }
                Text(verbatim: title)
                    .font(PrismTextStyle.body.font)
                Spacer(minLength: 16)
                if let shortcut {
                    Text(verbatim: shortcut)
                        .font(PrismTextStyle.body.font)
                        .opacity(0.7)
                }
            }
        }
        .buttonStyle(MenuRowStyle(isDestructive: isDestructive))
        .accessibilityAddTraits(isChecked ? .isSelected : [])
    }
}

struct MenuRowStyle: ButtonStyle {
    var isDestructive: Bool

    func makeBody(configuration: Configuration) -> some View {
        MenuRowBody(configuration: configuration, isDestructive: isDestructive)
    }
}

struct MenuRowBody: View {
    var configuration: ButtonStyleConfiguration
    var isDestructive: Bool

    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: configuration.isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        let highlighted = flags.isHovered || flags.isFocused || flags.isPressed
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .foregroundStyle(
                highlighted
                    ? PrismColorToken.onAccent
                    : isDestructive ? PrismColorToken.statusBadText : PrismColorToken.inkPrimary
            )
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                if highlighted {
                    shape.fill(isDestructive ? PrismColorToken.statusBadText : PrismColorToken.accent)
                        .opacity(flags.isPressed ? 0.85 : 1)
                }
            }
            .contentShape(shape)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismDisabledAppearance()
    }
}

/// A form row that shows a value for a key, with an optional trailing accessory.
public struct KeyValueRow<Accessory: View>: View {
    var key: String
    var value: String
    var monospaced: Bool
    var keyWidth: CGFloat
    var accessory: Accessory

    public init(_ key: String, value: String, monospaced: Bool = false, keyWidth: CGFloat = 96, @ViewBuilder accessory: () -> Accessory) {
        self.key = key
        self.value = value
        self.monospaced = monospaced
        self.keyWidth = keyWidth
        self.accessory = accessory()
    }

    public var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: key)
                .font(PrismTextStyle.body.font)
                .foregroundStyle(PrismColorToken.inkSecondary)
                .frame(width: keyWidth, alignment: .leading)
            Text(verbatim: value)
                .font(monospaced ? PrismTextStyle.monoSmall.font : PrismTextStyle.body.font)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            accessory
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .accessibilityElement(children: .combine)
    }
}

extension KeyValueRow where Accessory == EmptyView {
    public init(_ key: String, value: String, monospaced: Bool = false, keyWidth: CGFloat = 96) {
        self.init(key, value: value, monospaced: monospaced, keyWidth: keyWidth) { EmptyView() }
    }
}

/// A form row with a label on the leading side and any control after it.
public struct FormRow<Content: View>: View {
    var label: String
    var labelWidth: CGFloat
    var content: Content

    public init(_ label: String, labelWidth: CGFloat = 96, @ViewBuilder content: () -> Content) {
        self.label = label
        self.labelWidth = labelWidth
        self.content = content()
    }

    public var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: label)
                .font(PrismTextStyle.body.font)
                .foregroundStyle(PrismColorToken.inkSecondary)
                .frame(width: labelWidth, alignment: .leading)
            HStack(spacing: 8) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
    }
}
