import SwiftUI

/// The fill, outline and focus ring of an input field.
struct FieldChrome<S: InsettableShape>: ViewModifier {
    var shape: S
    var isFocused: Bool
    var isHovered: Bool
    var hasError: Bool

    @Environment(\.prismAppearance) private var appearance

    func body(content: Content) -> some View {
        let accent = PrismColorToken.accent.rgba(in: appearance)
        let bad = PrismColorToken.statusBadRing.rgba(in: appearance)
        let ringColor = hasError ? bad : accent
        content
            .background(shape.fill(PrismColorToken.field))
            .overlay {
                shape.strokeBorder(
                    hasError ? bad.color : isFocused ? accent.color : PrismColorToken.hairlineStrong.color(in: appearance),
                    lineWidth: hasError || isFocused ? 1 : 0.5
                )
            }
            .overlay {
                if isFocused {
                    shape
                        .inset(by: -2)
                        .stroke(ringColor.withAlpha(appearance.increasedContrast ? 0.7 : 0.35).color, lineWidth: 3.5)
                        .allowsHitTesting(false)
                } else if isHovered && !hasError {
                    shape.strokeBorder(PrismColorToken.hairlineStrong, lineWidth: 0.5)
                }
            }
    }
}

extension View {
    func fieldChrome<S: InsettableShape>(_ shape: S, focused: Bool, hovered: Bool = false, error: Bool = false) -> some View {
        modifier(FieldChrome(shape: shape, isFocused: focused, isHovered: hovered, hasError: error))
    }
}

/// A single line text field with an optional label and an inline error.
///
/// With `labelWidth` the label sits on the leading side, as in form groups; with `nil` it sits
/// above the field. The error replaces nothing: it appears under the field and is announced as
/// part of the field's accessibility value. A secure field draws its text as dots and keeps it
/// out of the accessibility value.
public struct PrismTextField: View {
    var label: String?
    @Binding var text: String
    var prompt: String?
    var error: String?
    var monospaced: Bool
    var labelWidth: CGFloat?
    var isSecure: Bool
    var focus: FocusState<Bool>.Binding?

    @FocusState private var ownFocus: Bool
    @State private var isHovering = false
    @Environment(\.prismForcedInteraction) private var forced

    public init(
        _ label: String?,
        text: Binding<String>,
        prompt: String? = nil,
        error: String? = nil,
        monospaced: Bool = false,
        labelWidth: CGFloat? = 96,
        isSecure: Bool = false,
        focus: FocusState<Bool>.Binding? = nil
    ) {
        self.label = label
        self._text = text
        self.prompt = prompt
        self.error = error
        self.monospaced = monospaced
        self.labelWidth = labelWidth
        self.isSecure = isSecure
        self.focus = focus
    }

    private var focusBinding: FocusState<Bool>.Binding { focus ?? $ownFocus }

    public var body: some View {
        let field = fieldView
        Group {
            if let label, let labelWidth {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: label)
                        .font(PrismTextStyle.body.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .frame(width: labelWidth, alignment: .leading)
                        .accessibilityHidden(true)
                    field
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if let label {
                        Text(verbatim: label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(PrismColorToken.inkSecondary)
                            .accessibilityHidden(true)
                    }
                    field
                }
            }
        }
    }

    private var fieldView: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
        let focused = focusBinding.wrappedValue || forced == .focused
        let placeholder = Text(verbatim: prompt ?? "").foregroundStyle(PrismColorToken.inkTertiary)
        let value = isSecure ? (error ?? "") : (error.map { "\(text), \($0)" } ?? text)
        return VStack(alignment: .leading, spacing: 5) {
            Group {
                if isSecure {
                    SecureField(text: $text, prompt: placeholder) { Text(verbatim: label ?? prompt ?? "") }
                } else {
                    TextField(text: $text, prompt: placeholder) { Text(verbatim: label ?? prompt ?? "") }
                }
            }
            .textFieldStyle(.plain)
            .font(monospaced ? .system(size: 12.5, design: .monospaced) : PrismTextStyle.body.font)
            .foregroundStyle(PrismColorToken.inkPrimary)
            .focused(focusBinding)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .fieldChrome(shape, focused: focused, hovered: isHovering || forced == .hover, error: error != nil)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .accessibilityValue(Text(verbatim: value))
            if let error {
                HStack(spacing: 6) {
                    StatusGlyph(status: .failed, diameter: 8)
                    Text(verbatim: error)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(PrismColorToken.statusBadText)
                .accessibilityHidden(true)
            }
        }
        .prismDisabledAppearance()
    }
}

/// A field that opens a menu, styled like a text field with up and down chevrons.
public struct PrismMenuField<Label: View, MenuContent: View>: View {
    var accessibilityLabel: String
    var label: Label
    var menu: MenuContent

    @State private var isHovering = false
    @Environment(\.prismForcedInteraction) private var forced

    public init(accessibilityLabel: String, @ViewBuilder menu: () -> MenuContent, @ViewBuilder label: () -> Label) {
        self.accessibilityLabel = accessibilityLabel
        self.menu = menu()
        self.label = label()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
        Menu {
            menu
        } label: {
            HStack(spacing: 8) {
                label
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .contentShape(shape)
            .fieldChrome(shape, focused: forced == .focused, hovered: isHovering || forced == .hover)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { isHovering = $0 }
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .prismDisabledAppearance()
    }
}

/// The search field at the top of the settings sidebar.
public struct PrismSearchField: View {
    @Binding var text: String
    var prompt: String
    var clearLabel: String
    var focus: FocusState<Bool>.Binding?

    @FocusState private var ownFocus: Bool
    @Environment(\.prismForcedInteraction) private var forced

    /// - Parameter focus: lets the caller move keyboard focus into the field, as for a Find
    ///   command; without it the field keeps its own focus state.
    public init(text: Binding<String>, prompt: String, clearLabel: String, focus: FocusState<Bool>.Binding? = nil) {
        self._text = text
        self.prompt = prompt
        self.clearLabel = clearLabel
        self.focus = focus
    }

    private var focusBinding: FocusState<Bool>.Binding { focus ?? $ownFocus }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .accessibilityHidden(true)
            TextField(text: $text, prompt: Text(verbatim: prompt).foregroundStyle(PrismColorToken.inkTertiary)) {
                Text(verbatim: prompt)
            }
            .textFieldStyle(.plain)
            .font(PrismTextStyle.body.font)
            .foregroundStyle(PrismColorToken.inkPrimary)
            .focused(focusBinding)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(PrismColorToken.inkTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: clearLabel))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .fieldChrome(shape, focused: focusBinding.wrappedValue || forced == .focused, hovered: forced == .hover)
        .focusEffectDisabled()
        .prismDisabledAppearance()
    }
}

/// The large glass field on home that connects to a host by name or `user@address`.
public struct QuickConnectField: View {
    @Binding var text: String
    var prompt: Text
    var accessibilityLabel: String
    var shortcutKeys: [String]
    var focus: FocusState<Bool>.Binding?
    var onSubmit: () -> Void

    @FocusState private var ownFocus: Bool
    @State private var isHovering = false
    @Environment(\.prismForcedInteraction) private var forced

    /// - Parameters:
    ///   - prompt: may mix styles, for example a monospaced `user@address`.
    ///   - focus: lets the caller move keyboard focus into the field, as for its shortcut;
    ///     without it the field keeps its own focus state.
    public init(
        text: Binding<String>,
        prompt: Text,
        accessibilityLabel: String,
        shortcutKeys: [String] = ["\u{2318}", "K"],
        focus: FocusState<Bool>.Binding? = nil,
        onSubmit: @escaping () -> Void
    ) {
        self._text = text
        self.prompt = prompt
        self.accessibilityLabel = accessibilityLabel
        self.shortcutKeys = shortcutKeys
        self.focus = focus
        self.onSubmit = onSubmit
    }

    private var focusBinding: FocusState<Bool>.Binding { focus ?? $ownFocus }

    public var body: some View {
        let focused = focusBinding.wrappedValue || forced == .focused
        HStack(spacing: 12) {
            PromptGlyph()
                .stroke(PrismColorToken.accent, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    prompt
                        .font(.system(size: 15))
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
                TextField(text: $text, prompt: Text(verbatim: "")) { Text(verbatim: accessibilityLabel) }
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .focused(focusBinding)
                    .onSubmit(onSubmit)
            }
            HStack(spacing: 4) {
                ForEach(shortcutKeys, id: \.self) { KeyHint($0) }
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .frame(height: 52)
        .prismGlass(in: Capsule(), level: isHovering || forced == .hover ? .bright : .strong)
        .prismFocusRing(focused, in: Capsule())
        .onHover { isHovering = $0 }
        .focusEffectDisabled()
        .prismDisabledAppearance()
        .prismAnimation(PrismMotion.quick, value: focused)
    }
}

/// A saved password or key that can be shown, hidden and copied.
///
/// The caller decides when to reveal, for example after Touch ID, and passes the result in
/// `isRevealed`. While hidden the value is drawn as dots and edited in a secure field, or,
/// with `concealedText`, replaced by that text, such as the fingerprint of a private key.
public struct SecretField: View {
    public struct Labels: Sendable {
        public var reveal: String
        public var hide: String
        public var copy: String

        public init(reveal: String, hide: String, copy: String) {
            self.reveal = reveal
            self.hide = hide
            self.copy = copy
        }
    }

    var title: String
    var systemImage: String
    @Binding var value: String
    var isRevealed: Bool
    var concealedText: String?
    var footnote: String?
    var labels: Labels
    var onToggleReveal: () -> Void
    var onCopy: (() -> Void)?

    public init(
        _ title: String,
        systemImage: String = "lock",
        value: Binding<String>,
        isRevealed: Bool,
        concealedText: String? = nil,
        footnote: String? = nil,
        labels: Labels,
        onToggleReveal: @escaping () -> Void,
        onCopy: (() -> Void)? = nil
    ) {
        self.title = title
        self.systemImage = systemImage
        self._value = value
        self.isRevealed = isRevealed
        self.concealedText = concealedText
        self.footnote = footnote
        self.labels = labels
        self.onToggleReveal = onToggleReveal
        self.onCopy = onCopy
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .frame(width: 16)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: title)
                        .font(PrismTextStyle.bodyEmphasis.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Spacer()
                    HStack(spacing: 6) {
                        PrismIconButton(
                            systemImage: isRevealed ? "eye.slash" : "eye",
                            accessibilityLabel: isRevealed ? labels.hide : labels.reveal,
                            isActive: isRevealed,
                            diameter: 26,
                            action: onToggleReveal
                        )
                        if let onCopy {
                            PrismIconButton(systemImage: "doc.on.doc", accessibilityLabel: labels.copy, diameter: 26, action: onCopy)
                        }
                    }
                }
                if !isRevealed, let concealedText {
                    Text(verbatim: concealedText)
                        .font(PrismTextStyle.monoCaption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(.top, 3)
                } else {
                    Group {
                        if isRevealed {
                            TextField(text: $value, prompt: Text(verbatim: "")) { Text(verbatim: title) }
                                .tracking(0.5)
                        } else {
                            SecureField(text: $value, prompt: Text(verbatim: "")) { Text(verbatim: title) }
                        }
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, design: .monospaced))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .padding(.top, 6)
                }
                if let footnote {
                    Text(verbatim: footnote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .padding(.top, 4)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .prismDisabledAppearance()
    }
}
