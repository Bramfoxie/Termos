import SwiftUI

/// Operating system glyphs drawn on the 24 point grid of the icon set.
public enum OSGlyph: String, CaseIterable, Sendable, Codable {
    case ubuntu
    case debian
    case centOS
    case alma
    case rocky
    case fedora
    case alpine
    case arch
    case linux
    case freeBSD
    case macOS
    case windows
    case unknown

    public init?(detectedName: String) {
        let name = detectedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return nil }
        if name.contains("ubuntu") { self = .ubuntu }
        else if name.contains("debian") { self = .debian }
        else if name.contains("centos") { self = .centOS }
        else if name.contains("almalinux") || name == "alma" { self = .alma }
        else if name.hasPrefix("rocky") { self = .rocky }
        else if name.contains("fedora") { self = .fedora }
        else if name.contains("alpine") { self = .alpine }
        else if name == "arch" || name.hasPrefix("arch linux") || name.hasPrefix("archlinux") { self = .arch }
        else if name.contains("freebsd") { self = .freeBSD }
        else if name.contains("macos") || name.contains("darwin") { self = .macOS }
        else if name.hasPrefix("windows") || name.hasPrefix("microsoft windows") { self = .windows }
        else if name.contains("linux") || name.hasPrefix("flatcar") { self = .linux }
        else { self = .unknown }
    }

    var path: Path {
        switch self {
        case .ubuntu:
            SVGPath.parse("M3 17H21M7 14A5 5 0 0 1 17 14M12 5V3M5 8L3.5 6.5M19 8L20.5 6.5")
        case .debian:
            SVGPath.parse("M4 8L12 4L20 8V16L12 20L4 16ZM4 8L12 12L20 8M12 12V20M8 6L16 10")
        case .centOS:
            SVGPath.parse("M8 4H4V8M16 4H20V8M20 16V20H16M8 20H4V16M12 7V17M7 12H17")
        case .alma:
            SVGPath.parse("M12 3C14 8 19 9 19 15A7 7 0 0 1 5 15C5 12 7 9 9 8Q9 11 11 12Q14 9 12 3ZM9 17Q12 12 15 17")
        case .rocky:
            SVGPath.parse("M3 18L9 8L13 14L16 10L21 18ZM7 12L9 14L11 12")
        case .fedora:
            SVGPath.parse("M6 13L8 6Q9 4 12 7Q15 4 16 6L18 13M6 13H18M3 15Q12 13 21 15Q20 19 12 19Q4 19 3 15Z")
        case .alpine:
            SVGPath.parse("M12 3V21M4 7.5L20 16.5M4 16.5L20 7.5M9 5L12 7L15 5M9 19L12 17L15 19")
        case .arch:
            SVGPath.parse("M5 20V12Q5 7 12 3Q19 7 19 12V20M9 20V13Q9 10 12 9Q15 10 15 13V20")
        case .linux:
            SVGPath.parse("M12 4Q16 4 16 9Q20 13 18 17L19 20H5L6 17Q4 13 8 9Q8 4 12 4ZM10 16Q10 13 12 13Q14 13 14 16M10 9L12 10L14 9")
        case .freeBSD:
            SVGPath.parse("M12 21V11M12 13C11 8 6 11 6 6V3M12 13C13 8 18 11 18 6V3M6 5L3 8M18 5L21 8")
        case .macOS:
            SVGPath.parse("M4 5H20V16H4ZM12 16V20M8 20H16")
        case .windows:
            SVGPath.parse("M8 8H21V19H8ZM3 14V4H16M8 12H21")
        case .unknown:
            SVGPath.parse("M12 3A9 9 0 1 1 12 21A9 9 0 1 1 12 3ZM9.5 9Q9.5 6.5 12 6.5Q15 6.5 15 9Q15 10.5 12 12.5V13.5M12 17V17.2")
        }
    }
}

/// An OS glyph at `size` points, drawn in the current foreground style.
public struct OSGlyphView: View {
    var glyph: OSGlyph
    var size: CGFloat

    public init(_ glyph: OSGlyph, size: CGFloat = 14) {
        self.glyph = glyph
        self.size = size
    }

    public var body: some View {
        Canvas { context, canvasSize in
            context.scaleBy(x: canvasSize.width / 24, y: canvasSize.height / 24)
            context.stroke(glyph.path, with: .foreground, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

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
