import SwiftUI

/// Backdrop blur recipes. SwiftUI exposes no free blur radius for a backdrop, so the glass
/// surfaces map these to system materials and Liquid Glass; the numbers document the target.
public struct PrismBlur: Hashable, Sendable {
    public var radius: CGFloat
    public var saturation: Double

    /// Sidebar, toolbar items, tab capsules, cards.
    public static let bar = PrismBlur(radius: 28, saturation: 1.9)
    /// Sheets, popovers, alerts.
    public static let sheet = PrismBlur(radius: 44, saturation: 2.1)
}

/// A shadow made of a hairline outline and soft drops.
public struct PrismShadow: Hashable, Sendable {
    public struct Drop: Hashable, Sendable {
        public var color: PrismRGBA
        public var radius: CGFloat
        public var y: CGFloat
    }

    public enum Kind: String, CaseIterable, Sendable {
        /// Glass on the window: sidebar, cards, capsules.
        case glass
        /// Layers that float above content: sheets, alerts, popovers.
        case float
    }

    public var hairline: PrismRGBA
    public var drops: [Drop]

    public static func recipe(_ kind: Kind, in appearance: PrismAppearance) -> PrismShadow {
        // CSS spreads of -10 to -20 points are folded into smaller radii and alphas.
        switch (kind, appearance.isDark) {
        case (.glass, false):
            PrismShadow(
                hairline: PrismRGBA(hex: 0x1E143C, alpha: 0.10),
                drops: [
                    Drop(color: PrismRGBA(hex: 0x1E143C, alpha: 0.06), radius: 1, y: 1),
                    Drop(color: PrismRGBA(hex: 0x281A5A, alpha: 0.16), radius: 12, y: 12),
                ]
            )
        case (.glass, true):
            PrismShadow(
                hairline: PrismRGBA(hex: 0x000000, alpha: 0.5),
                drops: [
                    Drop(color: PrismRGBA(hex: 0x000000, alpha: 0.3), radius: 1, y: 1),
                    Drop(color: PrismRGBA(hex: 0x000000, alpha: 0.45), radius: 14, y: 14),
                ]
            )
        case (.float, false):
            PrismShadow(
                hairline: PrismRGBA(hex: 0x1E143C, alpha: 0.12),
                drops: [
                    Drop(color: PrismRGBA(hex: 0x281A5A, alpha: 0.28), radius: 28, y: 28),
                    Drop(color: PrismRGBA(hex: 0x281A5A, alpha: 0.12), radius: 8, y: 8),
                ]
            )
        case (.float, true):
            PrismShadow(
                hairline: PrismRGBA(hex: 0x000000, alpha: 0.6),
                drops: [
                    Drop(color: PrismRGBA(hex: 0x000000, alpha: 0.6), radius: 32, y: 32),
                    Drop(color: PrismRGBA(hex: 0x000000, alpha: 0.4), radius: 9, y: 9),
                ]
            )
        }
    }
}

struct PrismShadowModifier: ViewModifier {
    var kind: PrismShadow.Kind
    @Environment(\.prismAppearance) private var appearance

    func body(content: Content) -> some View {
        let recipe = PrismShadow.recipe(kind, in: appearance)
        content
            .shadow(color: recipe.drops[0].color.color, radius: recipe.drops[0].radius, y: recipe.drops[0].y)
            .shadow(color: recipe.drops[1].color.color, radius: recipe.drops[1].radius, y: recipe.drops[1].y)
    }
}

extension View {
    /// Adds the soft drops of a shadow recipe. The hairline is drawn by the glass surfaces.
    public func prismShadow(_ kind: PrismShadow.Kind) -> some View {
        modifier(PrismShadowModifier(kind: kind))
    }
}

/// Animation curves. Each returns `nil` when Reduce Motion is on, which disables the animation.
public enum PrismMotion {
    public static let standard: Animation = .smooth(duration: 0.24)
    public static let quick: Animation = .snappy(duration: 0.16)
    public static let emphasized: Animation = .spring(response: 0.38, dampingFraction: 0.78)

    public static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

struct PrismAnimationModifier<Value: Equatable>: ViewModifier {
    var animation: Animation
    var value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(PrismMotion.animation(animation, reduceMotion: reduceMotion), value: value)
    }
}

extension View {
    /// `animation(_:value:)` that turns into no animation under Reduce Motion.
    public func prismAnimation<Value: Equatable>(_ animation: Animation = PrismMotion.standard, value: Value) -> some View {
        modifier(PrismAnimationModifier(animation: animation, value: value))
    }
}
