import SwiftUI
import TermosDesign

/// Dims what is under a card so the card reads first.
struct Scrim: View {
    enum Strength {
        /// Under a card that needs an answer.
        case modal
        /// Under a card about a session that ended, whose last output stays readable.
        case soft
    }

    var strength: Strength = .modal
    @Environment(\.colorScheme) private var colorScheme

    /// Light terminal text on a dark background stays bright under a thin layer, so dark
    /// needs a denser one than light for the card to read first.
    static func opacity(_ strength: Strength, isDark: Bool) -> Double {
        switch (strength, isDark) {
        case (.modal, false): 0.55
        case (.modal, true): 0.82
        case (.soft, false): 0.35
        case (.soft, true): 0.6
        }
    }

    var body: some View {
        Rectangle()
            .fill(PrismColorToken.background)
            .opacity(Self.opacity(strength, isDark: colorScheme == .dark))
            .ignoresSafeArea()
            .allowsHitTesting(true)
            .accessibilityHidden(true)
    }
}
