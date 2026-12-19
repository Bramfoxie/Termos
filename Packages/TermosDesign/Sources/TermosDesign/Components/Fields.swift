import SwiftUI

private struct FieldValue<Editor: View>: View {
    var text: String
    var prompt: Text?
    var masksValue = false
    @ViewBuilder var editor: () -> Editor

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        ZStack(alignment: .leading) {
            if isEnabled {
                editor()
                    .textFieldStyle(.plain)
                    .foregroundStyle(PrismColorToken.inkPrimary)
            } else {
                Text(verbatim: masksValue ? String(repeating: "\u{2022}", count: min(text.count, 32)) : text)
                    .foregroundStyle(PrismColorToken.disabledInk)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(masksValue)
            }
            if let prompt {
                // Kept in the layout while a value is typed, so the field does not change its
                // ideal width with the first keystroke.
                prompt
                    .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
                    .lineLimit(1)
                    .opacity(text.isEmpty ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A single line text field with an optional label and an inline error.
///
/// With `labelWidth` the label sits on the leading side, as in form groups; with `nil` it sits
/// above the field. The error replaces nothing: it appears under the field and is announced as
/// part of the field's accessibility value. A field too narrow for its message passes
/// `showsErrorText: false` and the caller shows the text. A secure field draws its text as dots and keeps it
/// out of the accessibility value.
public struct PrismTextField: View {
    var label: String?
    @Binding var text: String
    var prompt: String?
    var error: String?
    var monospaced: Bool
    var labelWidth: CGFloat?
    var isSecure: Bool
    var showsErrorText: Bool
    var focus: FocusState<Bool>.Binding?

    @FocusState private var ownFocus: Bool
    @State private var isHovering = false
    @Environment(\.prismForcedInteraction) private var forced
    @Environment(\.isEnabled) private var isEnabled

    public init(
        _ label: String?,
        text: Binding<String>,
        prompt: String? = nil,
        error: String? = nil,
        monospaced: Bool = false,
        labelWidth: CGFloat? = 96,
        isSecure: Bool = false,
        showsErrorText: Bool = true,
        focus: FocusState<Bool>.Binding? = nil
    ) {
        self.label = label
        self._text = text
        self.prompt = prompt
        self.error = error
        self.monospaced = monospaced
        self.labelWidth = labelWidth
        self.isSecure = isSecure
        self.showsErrorText = showsErrorText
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
                        .foregroundStyle(isEnabled ? PrismColorToken.inkSecondary : .disabledInk)
                        .frame(width: labelWidth, alignment: .leading)
                        .accessibilityHidden(true)
                    field
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if let label {
                        Text(verbatim: label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(isEnabled ? PrismColorToken.inkSecondary : .disabledInk)
                            .accessibilityHidden(true)
                    }
                    field
                }
            }
        }
    }

    private var fieldView: some View {
        let size = PrismControlSize.regular
        let flags = InteractionFlags(hovered: isHovering, pressed: false, focused: focusBinding.wrappedValue, enabled: isEnabled, forced: forced)
        let value = isSecure ? (error ?? "") : (error.map { "\(text), \($0)" } ?? text)
        return VStack(alignment: .leading, spacing: PrismSpacing.s4) {
            FieldValue(text: text, prompt: prompt.map { Text(verbatim: $0) }, masksValue: isSecure) {
                Group {
                    if isSecure {
                        SecureField(text: $text, prompt: Text(verbatim: "")) { Text(verbatim: label ?? prompt ?? "") }
                    } else {
                        TextField(text: $text, prompt: Text(verbatim: "")) { Text(verbatim: label ?? prompt ?? "") }
                    }
                }
                .focused(focusBinding)
            }
            .font(monospaced ? PrismTextStyle.monoSmall.font : PrismTextStyle.body.font)
            .accessibilityLabel(Text(verbatim: label ?? prompt ?? ""))
            .padding(.horizontal, size.horizontalPadding)
            .frame(height: size.height)
            .controlChrome(size: size, flags: flags, error: error != nil)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .accessibilityValue(Text(verbatim: value))
            if let error, showsErrorText {
                HStack(spacing: 6) {
                    StatusGlyph(status: .failed, diameter: 8)
                    Text(verbatim: error)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(PrismColorToken.statusBadText)
                .accessibilityHidden(true)
            }
        }
    }
}

/// A field that opens a menu, styled like a text field with up and down chevrons.
public struct PrismMenuField<Label: View, MenuContent: View>: View {
    var accessibilityLabel: String
    var label: Label
    var menu: MenuContent

    @FocusState private var isFocused: Bool
    @State private var isHovering = false
    @Environment(\.prismForcedInteraction) private var forced
    @Environment(\.isEnabled) private var isEnabled

    public init(accessibilityLabel: String, @ViewBuilder menu: () -> MenuContent, @ViewBuilder label: () -> Label) {
        self.accessibilityLabel = accessibilityLabel
        self.menu = menu()
        self.label = label()
    }

    public var body: some View {
        let size = PrismControlSize.regular
        let flags = InteractionFlags(hovered: isHovering, pressed: false, focused: isFocused, enabled: isEnabled, forced: forced)
        Menu {
            menu
        } label: {
            HStack(spacing: 8) {
                label
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(isEnabled ? PrismColorToken.inkPrimary : .disabledInk)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
            }
            .padding(.horizontal, size.horizontalPadding)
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
    }
}

/// The search field at the top of the settings sidebar.
public struct PrismSearchField: View {
    @Binding var text: String
    var prompt: String
    var clearLabel: String
    var focus: FocusState<Bool>.Binding?
    var size: PrismControlSize

    @FocusState private var ownFocus: Bool
    @State private var isHovering = false
    @Environment(\.prismForcedInteraction) private var forced
    @Environment(\.isEnabled) private var isEnabled

    /// - Parameter focus: lets the caller move keyboard focus into the field, as for a Find
    ///   command; without it the field keeps its own focus state.
    public init(
        text: Binding<String>, prompt: String, clearLabel: String, focus: FocusState<Bool>.Binding? = nil,
        size: PrismControlSize = .regular
    ) {
        self._text = text
        self.prompt = prompt
        self.clearLabel = clearLabel
        self.focus = focus
        self.size = size
    }

    private var focusBinding: FocusState<Bool>.Binding { focus ?? $ownFocus }

    public var body: some View {
        let flags = InteractionFlags(hovered: isHovering, pressed: false, focused: focusBinding.wrappedValue, enabled: isEnabled, forced: forced)
        HStack(spacing: PrismSpacing.s8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
                .accessibilityHidden(true)
            FieldValue(text: text, prompt: Text(verbatim: prompt)) {
                TextField(text: $text, prompt: Text(verbatim: "")) { Text(verbatim: prompt) }
                    .focused(focusBinding)
            }
            .font(PrismTextStyle.body.font)
            .accessibilityLabel(Text(verbatim: prompt))
            if !text.isEmpty {
                if isEnabled {
                    Button {
                        text = ""
                    } label: {
                        clearGlyph
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: clearLabel))
                } else {
                    clearGlyph.accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, size.horizontalPadding)
        .frame(height: size.height)
        .controlChrome(size: size, flags: flags)
        .onHover { isHovering = $0 }
        .focusEffectDisabled()
    }

    private var clearGlyph: some View {
        Image(systemName: "xmark.circle.fill")
            .font(PrismTextStyle.caption.font)
            .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
    }
}

/// The large field on home that connects to a host by name or `user@address`.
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
    @Environment(\.isEnabled) private var isEnabled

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
        let size = PrismControlSize.large
        let flags = InteractionFlags(hovered: isHovering, pressed: false, focused: focusBinding.wrappedValue, enabled: isEnabled, forced: forced)
        HStack(spacing: PrismSpacing.s12) {
            PromptGlyph()
                .stroke(isEnabled ? PrismColorToken.accent : .disabledInk, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            FieldValue(text: text, prompt: prompt) {
                TextField(text: $text, prompt: Text(verbatim: "")) { Text(verbatim: accessibilityLabel) }
                    .focused(focusBinding)
                    .onSubmit(onSubmit)
            }
            .font(.system(size: size.fontSize))
            .accessibilityLabel(Text(verbatim: accessibilityLabel))
            HStack(spacing: 4) {
                ForEach(shortcutKeys, id: \.self) { KeyHint($0) }
            }
        }
        .padding(.horizontal, size.horizontalPadding)
        .frame(height: size.height)
        .controlChrome(size: size, flags: flags)
        .onHover { isHovering = $0 }
        .focusEffectDisabled()
        .prismAnimation(PrismMotion.quick, value: flags)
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

    @FocusState private var isFocused: Bool
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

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
        let size = PrismControlSize.small
        VStack(alignment: .leading, spacing: PrismSpacing.s4) {
            Label {
                Text(verbatim: title)
            } icon: {
                Image(systemName: systemImage)
                    .accessibilityHidden(true)
            }
            .font(PrismTextStyle.bodyEmphasis.font)
            .foregroundStyle(isEnabled ? PrismColorToken.inkPrimary : .disabledInk)

            HStack(spacing: PrismSpacing.s8) {
                secretValue(size: size)
                PrismIconButton(
                    systemImage: isRevealed ? "eye.slash" : "eye",
                    accessibilityLabel: isRevealed ? labels.hide : labels.reveal,
                    isActive: isRevealed,
                    diameter: size.height,
                    action: onToggleReveal
                )
                if let onCopy {
                    PrismIconButton(systemImage: "doc.on.doc", accessibilityLabel: labels.copy, diameter: size.height, action: onCopy)
                }
            }

            if let footnote {
                Text(verbatim: footnote)
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
            }
        }
        .padding(.horizontal, PrismSpacing.s12)
        .padding(.vertical, PrismSpacing.s8)
    }

    private func secretValue(size: PrismControlSize) -> some View {
        let flags = InteractionFlags(hovered: isHovering, pressed: false, focused: isFocused, enabled: isEnabled, forced: forced)
        return Group {
            if !isRevealed, let concealedText {
                Text(verbatim: concealedText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } else {
                FieldValue(text: value, prompt: nil, masksValue: !isRevealed) {
                    Group {
                        if isRevealed {
                            TextField(text: $value) { Text(verbatim: title) }
                        } else {
                            SecureField(text: $value) { Text(verbatim: title) }
                        }
                    }
                    .focused($isFocused)
                }
                .accessibilityLabel(Text(verbatim: title))
            }
        }
        .font(PrismTextStyle.monoSmall.font)
        .foregroundStyle(isEnabled ? PrismColorToken.inkPrimary : .disabledInk)
        .padding(.horizontal, size.horizontalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: size.height)
        .controlChrome(size: size, flags: flags)
        .onHover { isHovering = $0 }
        .focusEffectDisabled()
    }
}

public struct PrismTextArea: View {
    @Binding private var text: String
    private let prompt: String
    private let accessibilityLabel: String
    private let error: String?
    private let monospaced: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    public init(text: Binding<String>, prompt: String, accessibilityLabel: String, error: String? = nil, monospaced: Bool = false) {
        self._text = text
        self.prompt = prompt
        self.accessibilityLabel = accessibilityLabel
        self.error = error
        self.monospaced = monospaced
    }

    public var body: some View {
        let size = PrismControlSize.regular
        let flags = InteractionFlags(hovered: isHovered, pressed: false, focused: isFocused, enabled: isEnabled, forced: forced)
        VStack(alignment: .leading, spacing: PrismSpacing.s4) {
            TextEditor(text: $text)
                .scrollContentBackground(.hidden)
                .foregroundStyle(isEnabled ? PrismColorToken.inkPrimary : .disabledInk)
                .focused($isFocused)
                .focusEffectDisabled()
                .padding(PrismSpacing.s8)
                .frame(minHeight: 120)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(verbatim: prompt)
                            .foregroundStyle(isEnabled ? PrismColorToken.inkTertiary : .disabledInk)
                            .padding(PrismSpacing.s12)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .font(monospaced ? PrismTextStyle.monoCaption.font : PrismTextStyle.body.font)
                .controlChrome(size: size, flags: flags, error: error != nil)
                .onHover { isHovered = $0 }
                .accessibilityLabel(Text(verbatim: accessibilityLabel))
            if let error {
                Text(verbatim: error)
                    .prismText(.caption)
                    .foregroundStyle(PrismColorToken.statusBadText)
            }
        }
    }
}
