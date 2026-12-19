import SwiftUI

/// The symbol drawn on a host tile: an SF Symbol or an OS glyph.
public enum HostSymbol: Hashable, Sendable {
    case system(String)
    case os(OSGlyph)

    public static let bolt = HostSymbol.system("bolt")
    public static let rack = HostSymbol.system("server.rack")
    public static let database = HostSymbol.system("cylinder.split.1x2")
    public static let globe = HostSymbol.system("globe")
    public static let flask = HostSymbol.system("flask")
    public static let mini = HostSymbol.system("macmini")
    public static let drive = HostSymbol.system("externaldrive")
    public static let hammer = HostSymbol.system("hammer")
    public static let chart = HostSymbol.system("chart.line.uptrend.xyaxis")
    public static let house = HostSymbol.system("house")
    public static let briefcase = HostSymbol.system("briefcase")
    public static let laptop = HostSymbol.system("laptopcomputer")
    public static let person = HostSymbol.system("person")
    public static let terminal = HostSymbol.system("apple.terminal")

    /// The twelve symbols offered by the host editor.
    public static let pickerSet: [HostSymbol] = [
        .bolt, .rack, .database, .globe, .flask, .mini,
        .drive, .hammer, .chart, .house, .briefcase, .laptop,
    ]
}

/// A host symbol at a visual size of `size` points.
public struct HostSymbolImage: View {
    var symbol: HostSymbol
    var size: CGFloat
    var weight: Font.Weight

    public init(_ symbol: HostSymbol, size: CGFloat, weight: Font.Weight = .semibold) {
        self.symbol = symbol
        self.size = size
        self.weight = weight
    }

    public var body: some View {
        switch symbol {
        case .system(let name):
            Image(systemName: name)
                .font(.system(size: size * 0.82, weight: weight))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        case .os(let glyph):
            OSGlyphView(glyph, size: size)
        }
    }
}
