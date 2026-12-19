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

    @Environment(\.isEnabled) private var isEnabled

    private func move(_ delta: Int) -> KeyPress.Result {
        guard isEnabled, count > 0 else { return .ignored }
        let next = index.map { min(max($0 + delta, 0), count - 1) } ?? (delta > 0 ? 0 : count - 1)
        if next != index {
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

public struct PrismSegmentedControl<Value: Hashable>: View {
    public enum Style: Sendable {
        /// Uses the field fill for the track.
        case field
        /// Uses the toolbar glass fill for the track.
        case glass
    }

    @Binding var selection: Value
    var segments: [PrismSegment<Value>]
    var style: Style
    var fillsWidth: Bool
    var size: PrismControlSize

    @FocusState private var isFocused: Bool
    @State private var hovered: Value?
    @Namespace private var thumb
    @Environment(\.prismForcedInteraction) private var forced
    @Environment(\.isEnabled) private var isEnabled

    public init(
        selection: Binding<Value>, segments: [PrismSegment<Value>], style: Style = .field, fillsWidth: Bool = false,
        size: PrismControlSize = .regular
    ) {
        self._selection = selection
        self.segments = segments
        self.style = style
        self.fillsWidth = fillsWidth
        self.size = size
    }

    public var body: some View {
        let selectedIndex = segments.firstIndex { $0.value == selection }
        let flags = InteractionFlags(
            hovered: false, pressed: false, focused: isFocused, enabled: isEnabled,
            forced: forced == .focused ? .focused : nil
        )
        HStack(spacing: PrismSpacing.s4) {
            ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                segmentView(segment, isSelected: index == selectedIndex, size: size)
            }
        }
        .padding(PrismStroke.focus)
        .controlChrome(size: size, flags: flags, neutralFill: style == .glass ? .glassFill : .field)
        .modifier(ArrowSelection(count: segments.count, columns: 1, index: selectedIndex) { selection = segments[$0].value })
        .focused($isFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
        .prismAnimation(PrismMotion.emphasized, value: selection)
    }

    private func segmentView(_ segment: PrismSegment<Value>, isSelected: Bool, size: PrismControlSize) -> some View {
        let height = size.height - 2 * PrismStroke.focus
        let shape = RoundedRectangle(cornerRadius: PrismRadius.concentric(PrismRadius.field, inset: PrismStroke.focus))
        let isHovered = hovered == segment.value || (forced == .hover && !isSelected && segment.value == segments.last?.value)
        return HStack(spacing: PrismSpacing.s4) {
            if let systemImage = segment.systemImage {
                Image(systemName: systemImage)
            }
            if let title = segment.title {
                Text(verbatim: title).lineLimit(1)
            }
        }
        .font(.system(size: size.fontSize, weight: .semibold))
        .foregroundStyle(!isEnabled ? PrismColorToken.disabledInk : isSelected ? .onAccent : .inkSecondary)
        .padding(.horizontal, segment.title == nil ? 0 : size.horizontalPadding)
        .frame(width: segment.title == nil ? height : nil, height: height)
        .frame(maxWidth: fillsWidth ? .infinity : nil)
        .background {
            if isSelected {
                shape.fill(isEnabled ? PrismColorToken.accentFill : .surface)
                    .overlay {
                        if isEnabled { shape.strokeBorder(PrismColorToken.accent, lineWidth: PrismStroke.outline) }
                    }
                    .matchedGeometryEffect(id: "thumb", in: thumb)
            } else if isEnabled && isHovered {
                shape.fill(PrismColorToken.controlHover)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled { selection = segment.value } }
        .onHover { hovered = $0 ? segment.value : (hovered == segment.value ? nil : hovered) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: segment.accessibilityLabel))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { if isEnabled { selection = segment.value } }
    }
}

public struct ColorSwatchPicker: View {
    @Binding var selection: HostColor
    var colors: [HostColor]
    var spacing: CGFloat
    var columns: Int?
    var colorName: (HostColor) -> String

    @FocusState private var isFocused: Bool
    @State private var hovered: HostColor?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    /// - Parameter colorName: the localized name of each color, read by VoiceOver.
    public init(
        selection: Binding<HostColor>,
        colors: [HostColor] = HostColor.allCases,
        spacing: CGFloat = PrismSpacing.s4,
        columns: Int? = nil,
        colorName: @escaping (HostColor) -> String
    ) {
        self._selection = selection
        self.colors = colors
        self.spacing = spacing
        self.columns = columns
        self.colorName = colorName
    }

    public var body: some View {
        let selectedIndex = colors.firstIndex(of: selection)
        Group {
            if let columns, columns > 0 {
                let cell = GridItem(.fixed(PrismControlSize.small.height), spacing: spacing)
                LazyVGrid(columns: Array(repeating: cell, count: columns), alignment: .leading, spacing: spacing) {
                    swatches
                }
            } else {
                HStack(spacing: spacing) { swatches }
            }
        }
        .padding(PrismSpacing.s4)
        .modifier(ArrowSelection(count: colors.count, columns: columns ?? 1, index: selectedIndex) { selection = colors[$0] })
        .focused($isFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
        .prismAnimation(PrismMotion.quick, value: selection)
    }

    private var swatches: some View {
        ForEach(colors) { color in
            swatch(color, isSelected: color == selection)
        }
    }

    private func swatch(_ color: HostColor, isSelected: Bool) -> some View {
        let size = PrismControlSize.small
        let focused = (isFocused || forced == .focused) && isSelected
        let isHovered = hovered == color || (forced == .hover && color == colors.last && !isSelected)
        let flags = InteractionFlags(hovered: isHovered, pressed: false, focused: focused, enabled: isEnabled, forced: nil)
        let chip = RoundedRectangle(cornerRadius: PrismRadius.concentric(PrismRadius.field, inset: PrismSpacing.s4))
        return chip.fill(color.color)
            .saturation(isEnabled ? 1 : 0.35)
            .overlay {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: size.fontSize, weight: .bold))
                        .foregroundStyle(color.rgba.contrastingInk.color)
                }
            }
            .padding(PrismSpacing.s4)
            .frame(width: size.height, height: size.height)
            .controlChrome(size: size, flags: flags, solid: isSelected ? .accentFill : nil)
            .onTapGesture { if isEnabled { selection = color } }
        .onHover { hovered = $0 ? color : (hovered == color ? nil : hovered) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: colorName(color)))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { if isEnabled { selection = color } }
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
    @Environment(\.isEnabled) private var isEnabled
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
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(PrismControlSize.large.height), spacing: PrismSpacing.s8), count: columns), alignment: .leading, spacing: PrismSpacing.s8) {
            ForEach(symbols, id: \.self) { symbol in
                cell(symbol, isSelected: symbol == selection, showsFocus: symbol == (selectedIndex == nil ? symbols.first : selection))
            }
        }
        .padding(PrismSpacing.s4)
        .modifier(ArrowSelection(count: symbols.count, columns: columns, index: selectedIndex) { selection = symbols[$0] })
        .focused($isFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
    }

    private func cell(_ symbol: HostSymbol, isSelected: Bool, showsFocus: Bool) -> some View {
        let size = PrismControlSize.large
        let focused = (isFocused || forced == .focused) && showsFocus
        let isHovered = hovered == symbol || (forced == .hover && symbol == symbols.last && !isSelected)
        let flags = InteractionFlags(hovered: isHovered, pressed: false, focused: focused, enabled: isEnabled, forced: nil)
        return Group {
            if isSelected && isEnabled {
                HostTile(symbol: symbol, color: tint, size: PrismControlSize.small.height)
            } else {
                HostSymbolImage(symbol, size: size.fontSize, weight: .medium)
                    .foregroundStyle(isEnabled ? PrismColorToken.inkSecondary : .disabledInk)
            }
        }
        .frame(width: size.height, height: size.height)
        .controlChrome(size: size, flags: flags, solid: isSelected ? .accentFill : nil)
        .onTapGesture { if isEnabled { selection = symbol } }
        .onHover { hovered = $0 ? symbol : (hovered == symbol ? nil : hovered) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: symbolName(symbol)))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { if isEnabled { selection = symbol } }
    }
}

/// A grid of emoji to pick from.
public struct EmojiPickerGrid: View {
    public static let suggestions = [
        "🖥️", "💻", "🗄️", "💾", "📡", "🛰️", "🌐", "☁️", "🔌", "📦",
        "🛠️", "🔧", "⚙️", "🧪", "🚀", "🔒", "🔑", "🛡️", "🔥", "⚡️",
        "🏠", "🏢", "🏭", "🌍", "📍", "🏁", "🚩", "🏴‍☠️", "🇪🇺", "🇺🇸",
        "🐳", "🐧", "🐙", "🦊", "🐝", "🔴", "🟢", "🔵", "⭐️", "❤️",
    ]

    @Binding var selection: String
    var emoji: [String]
    var columns: Int

    @FocusState private var isFocused: Bool
    @State private var hovered: String?
    @Environment(\.isEnabled) private var isEnabled

    public init(selection: Binding<String>, emoji: [String] = Self.suggestions, columns: Int = 10) {
        self._selection = selection
        self.emoji = emoji
        self.columns = columns
    }

    public var body: some View {
        let selectedIndex = emoji.firstIndex(of: selection)
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(PrismControlSize.large.height), spacing: PrismSpacing.s8), count: columns), alignment: .leading, spacing: PrismSpacing.s8) {
            ForEach(emoji, id: \.self) { item in
                cell(item, isSelected: item == selection, showsFocus: item == (selectedIndex == nil ? emoji.first : selection))
            }
        }
        .padding(PrismSpacing.s4)
        .modifier(ArrowSelection(count: emoji.count, columns: columns, index: selectedIndex) { selection = emoji[$0] })
        .focused($isFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
    }

    private func cell(_ item: String, isSelected: Bool, showsFocus: Bool) -> some View {
        let size = PrismControlSize.large
        let tile = PrismControlSize.small.height
        let flags = InteractionFlags(hovered: hovered == item, pressed: false, focused: isFocused && showsFocus, enabled: isEnabled, forced: nil)
        return Text(verbatim: item)
            .font(.system(size: tile * 0.65))
            .frame(width: tile, height: tile)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: PrismRadius.tile(tile), style: .continuous)
                        .fill(PrismColorToken.emojiTile)
                }
            }
            .saturation(isEnabled ? 1 : 0.35)
            .frame(width: size.height, height: size.height)
            .controlChrome(size: size, flags: flags, solid: isSelected ? .accentFill : nil)
            .onTapGesture { if isEnabled { selection = item } }
            .onHover { hovered = $0 ? item : (hovered == item ? nil : hovered) }
            .accessibilityElement(children: .ignore)
            // VoiceOver reads an emoji by its name.
            .accessibilityLabel(Text(verbatim: item))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { if isEnabled { selection = item } }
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
    @Environment(\.labelsVisibility) private var labelsVisibility

    var body: some View {
        HStack(spacing: PrismSpacing.s12) {
            if labelsVisibility != .hidden {
                configuration.label
                Spacer(minLength: PrismSpacing.s8)
            }
            Button {
                configuration.isOn.toggle()
            } label: {
                EmptyView()
            }
            .buttonStyle(SwitchButtonStyle(isOn: configuration.isOn))
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

private struct SwitchButtonStyle: ButtonStyle {
    var isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        SwitchTrack(isOn: isOn, isPressed: configuration.isPressed)
    }
}

private struct SwitchTrack: View {
    var isOn: Bool
    var isPressed: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.prismForcedInteraction) private var forced
    @State private var isHovering = false

    var body: some View {
        let size = PrismControlSize.small
        let flags = InteractionFlags(hovered: isHovering, pressed: isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        Circle()
            .fill(isEnabled ? (isOn ? PrismColorToken.switchThumbOn : .switchThumb) : .disabledInk)
            .frame(width: size.height - 2 * PrismSpacing.s4, height: size.height - 2 * PrismSpacing.s4)
            .padding(PrismSpacing.s4)
            .frame(width: size.height + PrismSpacing.s16, alignment: isOn ? .trailing : .leading)
            .modifier(ControlChrome(
                shape: Capsule(), flags: flags, solid: isOn ? .switchTrackOn : .switchTrackOff,
                hasError: false, disabledOutline: .controlOutline
            ))
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismAnimation(PrismMotion.quick, value: isOn)
    }
}

/// A form row with a title, optional detail and symbol, and a switch on the trailing side.
public struct ToggleRow: View {
    var title: String
    var subtitle: String?
    var systemImage: String?
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled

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
                        .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
                        .frame(width: 16)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(isEnabled ? PrismColorToken.inkPrimary : .disabledInk)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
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
        let size = PrismControlSize.regular
        configuration.label
            .foregroundStyle(!isEnabled ? PrismColorToken.disabledInk : isDestructive ? .statusBadText : .inkPrimary)
            .padding(.horizontal, size.horizontalPadding)
            .frame(height: size.height)
            .controlChrome(size: size, flags: flags)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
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
