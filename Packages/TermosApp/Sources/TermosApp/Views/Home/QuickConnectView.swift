import SwiftUI
import TermosDesign
import TermosStore

/// The quick connect field with its suggestion list: matching hosts, then connect and save
/// entries for a typed address. Up and Down move through the list, Return runs the
/// highlighted entry, Escape clears the field.
struct QuickConnectView: View {
    @Bindable var window: WindowModel
    /// Shows the short prompt, for a top bar short of room.
    var isCompact = false
    @Environment(\.localizer) private var l
    @Environment(\.prismAppearance) private var appearance
    @FocusState private var focused: Bool

    private var model: QuickConnectModel { window.quickConnect }

    var body: some View {
        QuickConnectField(
            text: Bindable(model).text,
            prompt: prompt,
            accessibilityLabel: l(.quickConnectAccessibilityLabel),
            focus: $focused,
            onSubmit: submit
        )
        .onKeyPress(.downArrow) {
            guard model.isActive else { return .ignored }
            model.moveHighlight(by: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard model.isActive else { return .ignored }
            model.moveHighlight(by: -1)
            return .handled
        }
        .onKeyPress(.escape) {
            guard model.isActive else { return .ignored }
            model.reset()
            return .handled
        }
        .overlay(alignment: .topLeading) {
            if model.isActive && focused {
                suggestionList
                    .offset(y: PrismControlSize.large.height + PrismSpacing.s8)
                    .transition(.opacity)
            }
        }
        .zIndex(1)
        .onChange(of: window.quickConnectFocusRequest, initial: true) { _, request in
            if request > 0 { focused = true }
        }
        .prismAnimation(PrismMotion.quick, value: model.isActive && focused)
    }

    private var prompt: Text {
        var mono = AttributedString("user@address")
        mono.font = .system(size: 14, weight: .medium, design: .monospaced)
        mono.foregroundColor = PrismColorToken.inkSecondary.color(in: appearance)
        return Text(AttributedString(l(isCompact ? .quickConnectShortPrompt : .quickConnectPrompt) + " ") + mono)
    }

    private func submit() {
        guard let action = model.action() else { return }
        run(action)
    }

    private func run(_ action: QuickConnectModel.Action) {
        switch action {
        case .connect(let target):
            window.actions.connect(target)
        case .saveAsHost(let address):
            window.newHost(address: address)
            model.reset()
        }
    }

    @ViewBuilder private var suggestionList: some View {
        let suggestions = model.suggestions
        let shape = RoundedRectangle(cornerRadius: PrismRadius.popover, style: .continuous)
        VStack(alignment: .leading, spacing: 2) {
            if suggestions.isEmpty {
                Text(verbatim: l(.quickConnectNoMatch))
                    .font(PrismTextStyle.callout.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
            }
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                suggestionRow(suggestion, isHighlighted: index == model.highlighted)
                    .onTapGesture {
                        if let action = model.action(for: suggestion) { run(action) }
                    }
                    .onHover { if $0 { model.highlighted = index } }
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .prismGlass(in: shape, level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: l(.quickConnectSuggestions)))
    }

    @ViewBuilder private func suggestionRow(_ suggestion: QuickConnectModel.Suggestion, isHighlighted: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.concentric(PrismRadius.popover, inset: 6), style: .continuous)
        HStack(spacing: 10) {
            switch suggestion {
            case .host(let id):
                if let host = window.environment.library.host(id) {
                    let summary = Presentation.summary(for: host, library: window.environment.library)
                    HostTile(symbol: summary.symbol, color: summary.color, size: 24)
                    Text(verbatim: host.label)
                        .font(PrismTextStyle.bodyEmphasis.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: summary.address)
                        .font(PrismTextStyle.monoSmall.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                    Spacer(minLength: 8)
                    Text(verbatim: l(.quickConnectActionConnect))
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                }
            case .connect(let address):
                icon("arrow.right.circle.fill", tint: .accent)
                Text(verbatim: l(.quickConnectConnectTo, address.displayString))
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Spacer(minLength: 8)
                KeyHint("\u{21A9}")
            case .save(let address):
                icon("plus.circle.fill", tint: .inkSecondary)
                Text(verbatim: l(.quickConnectSaveAs, address.displayString))
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Spacer(minLength: 8)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background { if isHighlighted { shape.fill(PrismColorToken.accentSoft) } }
        .contentShape(shape)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isHighlighted ? [.isButton, .isSelected] : .isButton)
    }

    private func icon(_ name: String, tint: PrismColorToken) -> some View {
        Image(systemName: name)
            .font(.system(size: 18))
            .foregroundStyle(tint)
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)
    }
}
