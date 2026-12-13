import SwiftUI

/// The inputs that decide how every Prism token resolves.
public struct PrismAppearance: Hashable, Sendable {
    public var colorScheme: ColorScheme
    public var increasedContrast: Bool
    public var reduceTransparency: Bool
    public var reduceMotion: Bool

    public init(
        colorScheme: ColorScheme,
        increasedContrast: Bool = false,
        reduceTransparency: Bool = false,
        reduceMotion: Bool = false
    ) {
        self.colorScheme = colorScheme
        self.increasedContrast = increasedContrast
        self.reduceTransparency = reduceTransparency
        self.reduceMotion = reduceMotion
    }

    public static let light = PrismAppearance(colorScheme: .light)
    public static let dark = PrismAppearance(colorScheme: .dark)

    public var isDark: Bool { colorScheme == .dark }
}

extension EnvironmentValues {
    /// Derived from the color scheme and the system accessibility settings in this environment.
    public var prismAppearance: PrismAppearance {
        PrismAppearance(
            colorScheme: colorScheme,
            increasedContrast: colorSchemeContrast == .increased,
            reduceTransparency: accessibilityReduceTransparency,
            reduceMotion: accessibilityReduceMotion
        )
    }
}
