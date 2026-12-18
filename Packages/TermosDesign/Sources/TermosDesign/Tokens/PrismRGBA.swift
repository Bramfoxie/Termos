import SwiftUI

/// A color in the sRGB space with straight (not premultiplied) alpha, components in 0...1.
public struct PrismRGBA: Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `hex` is 0xRRGGBB.
    public init(hex: UInt32, alpha: Double = 1) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    public var isOpaque: Bool { alpha >= 1 }

    public func withAlpha(_ alpha: Double) -> PrismRGBA {
        PrismRGBA(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// Source-over compositing onto `background`. The result is opaque when `background` is.
    public func composited(over background: PrismRGBA) -> PrismRGBA {
        let outAlpha = alpha + background.alpha * (1 - alpha)
        guard outAlpha > 0 else { return PrismRGBA(red: 0, green: 0, blue: 0, alpha: 0) }
        func channel(_ top: Double, _ bottom: Double) -> Double {
            (top * alpha + bottom * background.alpha * (1 - alpha)) / outAlpha
        }
        return PrismRGBA(
            red: channel(red, background.red),
            green: channel(green, background.green),
            blue: channel(blue, background.blue),
            alpha: outAlpha
        )
    }

    /// Linear interpolation in sRGB; `amount` 0 returns self, 1 returns `other`.
    public func mixed(with other: PrismRGBA, amount: Double) -> PrismRGBA {
        let t = min(max(amount, 0), 1)
        return PrismRGBA(
            red: red + (other.red - red) * t,
            green: green + (other.green - green) * t,
            blue: blue + (other.blue - blue) * t,
            alpha: alpha + (other.alpha - alpha) * t
        )
    }

    /// WCAG 2.x relative luminance. Alpha is ignored; composite first.
    public var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG 2.x contrast ratio between two opaque colors, from 1 to 21.
    public func contrastRatio(with other: PrismRGBA) -> Double {
        let a = relativeLuminance
        let b = other.relativeLuminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    var contrastingInk: PrismRGBA {
        let black = PrismRGBA(hex: 0x000000)
        let white = PrismRGBA(hex: 0xFFFFFF)
        return contrastRatio(with: black) >= contrastRatio(with: white) ? black : white
    }

    public var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    public var resolved: Color.Resolved {
        Color.Resolved(
            colorSpace: .sRGB,
            red: Float(red),
            green: Float(green),
            blue: Float(blue),
            opacity: Float(alpha)
        )
    }
}
