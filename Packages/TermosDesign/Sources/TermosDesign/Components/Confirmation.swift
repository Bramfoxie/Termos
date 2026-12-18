import SwiftUI

/// A question that stops the user before an action runs: a title, an optional message and
/// detail list, one or more actions, and an optional cancel.
public struct PrismConfirmationCard: View {
    public struct Action {
        public enum Role: Sendable {
            case primary
            case destructive
            case secondary
        }

        var title: String
        var role: Role
        var handler: () -> Void

        public init(_ title: String, role: Role = .primary, handler: @escaping () -> Void) {
            self.title = title
            self.role = role
            self.handler = handler
        }
    }

    var title: String
    var message: String?
    var details: [String]
    var actions: [Action]
    var cancelTitle: String?
    var onCancel: (() -> Void)?

    /// The button that Return presses and that takes focus when the card appears: Cancel when
    /// an action is destructive, otherwise the first action.
    enum FocusKind: Hashable, Sendable {
        case cancel
        case action(Int)
    }

    @FocusState private var focused: FocusKind?

    var safeIndex: Int {
        if actions.isEmpty { return -1 }
        if actions.contains(where: { $0.role == .destructive }), cancelTitle != nil { return -1 }
        return actions.firstIndex { $0.role != .destructive } ?? 0
    }

    public init(
        title: String,
        message: String? = nil,
        details: [String] = [],
        actions: [Action],
        cancelTitle: String? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.details = details
        self.actions = actions
        self.cancelTitle = cancelTitle
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let message {
                Text(verbatim: message)
                    .font(PrismTextStyle.callout.font)
                    .lineSpacing(2)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            if !details.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                        Text(verbatim: detail)
                            .font(PrismTextStyle.body.font)
                            .foregroundStyle(PrismColorToken.inkPrimary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background {
                    let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                    shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                }
                .padding(.top, 14)
            }
            HStack(spacing: PrismSpacing.s8) {
                if let cancelTitle {
                    Button { onCancel?() } label: { Text(verbatim: cancelTitle) }
                        .buttonStyle(.prism(.secondary, size: .large))
                        .focused($focused, equals: FocusKind.cancel)
                        .keyboardShortcut(.cancelAction)
                        .modifier(SafeShortcut(isSafe: safeIndex == -1))
                }
                Spacer(minLength: PrismSpacing.s8)
                ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                    actionButton(action, index: index)
                }
            }
            .padding(.top, 18)
        }
        .padding(22)
        .frame(width: 420)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
        .onAppear { focused = safeIndex == -1 ? .cancel : .action(safeIndex) }
    }

    @ViewBuilder private func actionButton(_ action: Action, index: Int) -> some View {
        let isSafe = safeIndex == index
        let button = Button(action: action.handler) { Text(verbatim: action.title) }
            .focused($focused, equals: FocusKind.action(index))
        switch action.role {
        case .primary:
            button.buttonStyle(.prism(.primary, size: .large))
                .modifier(SafeShortcut(isSafe: isSafe))
                .modifier(EscapeShortcut(isSafe: cancelTitle == nil && isSafe))
        case .destructive:
            button.buttonStyle(.prism(.destructiveProminent, size: .large))
                .modifier(SafeShortcut(isSafe: isSafe))
                .modifier(EscapeShortcut(isSafe: cancelTitle == nil && isSafe))
        case .secondary:
            button.buttonStyle(.prism(.secondary, size: .large))
                .modifier(SafeShortcut(isSafe: isSafe))
                .modifier(EscapeShortcut(isSafe: cancelTitle == nil && isSafe))
        }
    }
}

private struct SafeShortcut: ViewModifier {
    var isSafe: Bool

    func body(content: Content) -> some View {
        if isSafe {
            content.keyboardShortcut(.defaultAction)
        } else {
            content
        }
    }
}

private struct EscapeShortcut: ViewModifier {
    var isSafe: Bool

    func body(content: Content) -> some View {
        if isSafe {
            content.keyboardShortcut(.cancelAction)
        } else {
            content
        }
    }
}

extension View {
    /// Shows a Prism confirmation over the view while `isPresented` holds. Focus starts on the
    /// safe button; Return presses it and Escape cancels.
    public func prismConfirmation(
        isPresented: Binding<Bool>,
        title: String,
        message: String? = nil,
        details: [String] = [],
        actions: [PrismConfirmationCard.Action],
        cancelTitle: String? = nil,
        onCancel: (() -> Void)? = nil
    ) -> some View {
        modifier(PrismConfirmationModifier(
            isPresented: isPresented, title: title, message: message, details: details,
            actions: actions, cancelTitle: cancelTitle, onCancel: onCancel
        ))
    }
}

private struct PrismConfirmationModifier: ViewModifier {
    var isPresented: Binding<Bool>
    var title: String
    var message: String?
    var details: [String]
    var actions: [PrismConfirmationCard.Action]
    var cancelTitle: String?
    var onCancel: (() -> Void)?

    func body(content: Content) -> some View {
        content.overlay {
            if isPresented.wrappedValue {
                ZStack {
                    Rectangle().fill(PrismColorToken.scrim)
                    PrismConfirmationCard(
                        title: title, message: message, details: details,
                        actions: actions.map { action in PrismConfirmationCard.Action(action.title, role: action.role) { dismiss(); action.handler() } },
                        cancelTitle: cancelTitle
                    ) { dismiss(); onCancel?() }
                }
                .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.18), value: isPresented.wrappedValue)
    }

    private func dismiss() {
        isPresented.wrappedValue = false
    }
}
