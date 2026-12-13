import SwiftUI

/// An interaction state that a component shows regardless of the pointer and keyboard.
/// Galleries and snapshots use it to render hover, pressed and focused states statically.
public enum PrismForcedInteraction: String, CaseIterable, Sendable {
    case hover
    case pressed
    case focused
}

extension EnvironmentValues {
    @Entry public var prismForcedInteraction: PrismForcedInteraction? = nil
}

extension View {
    public func prismForcedInteraction(_ state: PrismForcedInteraction?) -> some View {
        environment(\.prismForcedInteraction, state)
    }
}

/// Live interaction flags of a control, merged with any forced state.
struct InteractionFlags: Equatable {
    var isHovered: Bool
    var isPressed: Bool
    var isFocused: Bool
    var isEnabled: Bool

    init(hovered: Bool, pressed: Bool, focused: Bool, enabled: Bool, forced: PrismForcedInteraction?) {
        isHovered = hovered || forced == .hover
        isPressed = pressed || forced == .pressed
        isFocused = focused || forced == .focused
        isEnabled = enabled
    }
}

/// The visible focus ring: a 3 point accent outline 2 points outside the shape.
struct PrismFocusRing<S: InsettableShape>: ViewModifier {
    var isVisible: Bool
    var shape: S

    func body(content: Content) -> some View {
        content.overlay {
            if isVisible {
                shape
                    .inset(by: -3.5)
                    .stroke(PrismFocusRingStyle(), lineWidth: 3)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct PrismFocusRingStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let accent = PrismColorToken.accent.rgba(in: environment.prismAppearance)
        return accent.withAlpha(environment.colorSchemeContrast == .increased ? 0.9 : 0.55).resolved
    }
}

extension View {
    /// Draws the Prism focus ring around `shape` while `isVisible` is true.
    public func prismFocusRing<S: InsettableShape>(_ isVisible: Bool, in shape: S) -> some View {
        modifier(PrismFocusRing(isVisible: isVisible, shape: shape))
    }
}

/// Dims a component when it is disabled.
struct PrismDisabledModifier: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .opacity(isEnabled ? 1 : 0.42)
            .saturation(isEnabled ? 1 : 0.6)
    }
}

extension View {
    func prismDisabledAppearance() -> some View {
        modifier(PrismDisabledModifier())
    }
}
