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

    /// Black or white, whichever reads better on this color.
    public var contrastingInk: PrismRGBA {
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

/// OKLab, a color space whose lightness and chroma match how colors look, so a hue can
/// change without the color turning gray.
extension PrismRGBA {
    var oklab: (lightness: Double, a: Double, b: Double) {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let (r, g, b) = (linear(red), linear(green), linear(blue))
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (
            0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        )
    }

    var chroma: Double {
        let lab = oklab
        return (lab.a * lab.a + lab.b * lab.b).squareRoot()
    }

    /// Nil when the color is outside sRGB.
    private init?(lightness: Double, a: Double, b: Double) {
        let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3)
        let linear = [
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        ]
        guard linear.allSatisfy({ (-0.0005...1.0005).contains($0) }) else { return nil }
        let encoded = linear.map { value in
            let c = min(max(value, 0), 1)
            return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
        }
        self.init(red: encoded[0], green: encoded[1], blue: encoded[2])
    }

    /// This color in the hue of `source`, at the same relative luminance, so every contrast
    /// ratio stays. The chroma stays too where sRGB has it; a gray source takes it away.
    func rotatingHue(to source: PrismRGBA) -> PrismRGBA {
        let target = source.oklab
        let sourceChroma = source.chroma
        let wanted = chroma * min(1, sourceChroma / 0.08)
        let direction = sourceChroma > 0 ? (a: target.a / sourceChroma, b: target.b / sourceChroma) : (a: 0, b: 0)
        let luminance = relativeLuminance

        func color(lightness: Double) -> PrismRGBA {
            var low = 0.0
            var high = wanted
            if let exact = PrismRGBA(lightness: lightness, a: direction.a * high, b: direction.b * high) { return exact }
            var best = PrismRGBA(lightness: lightness, a: 0, b: 0) ?? self
            for _ in 0..<16 {
                let middle = (low + high) / 2
                if let candidate = PrismRGBA(lightness: lightness, a: direction.a * middle, b: direction.b * middle) {
                    best = candidate
                    low = middle
                } else {
                    high = middle
                }
            }
            return best
        }

        var low = 0.0
        var high = 1.0
        for _ in 0..<24 {
            let middle = (low + high) / 2
            if color(lightness: middle).relativeLuminance < luminance {
                low = middle
            } else {
                high = middle
            }
        }
        return color(lightness: (low + high) / 2).withAlpha(alpha)
    }
}
