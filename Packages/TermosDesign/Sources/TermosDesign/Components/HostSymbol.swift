import SwiftUI

/// Operating system glyphs drawn on the 24 point grid of the icon set.
public enum OSGlyph: String, CaseIterable, Sendable, Codable {
    case ubuntu
    case debian
    case alpine
    case macOS
    case linux
    case windows

    struct Part {
        var path: Path
        /// Stroke width on the 24 point grid; `nil` fills the path.
        var lineWidth: CGFloat?
        var evenOdd = false
    }

    var parts: [Part] {
        switch self {
        case .ubuntu:
            [
                Part(path: SVGPath.parse("M15.6 5.8A7 7 0 0 0 5.2 10.4M5.4 14.2a7 7 0 0 0 10.2 4M18.9 13.6a7 7 0 0 0 0-3.2"), lineWidth: 2.2),
                Part(path: Path(ellipseIn: CGRect(x: 16.3, y: 4.3, width: 4.6, height: 4.6)), lineWidth: nil),
                Part(path: Path(ellipseIn: CGRect(x: 2.1, y: 10, width: 4.6, height: 4.6)), lineWidth: nil),
                Part(path: Path(ellipseIn: CGRect(x: 15.9, y: 15.3, width: 4.6, height: 4.6)), lineWidth: nil),
            ]
        case .debian:
            [
                Part(
                    path: SVGPath.parse("M13.4 19.6a7.6 7.6 0 1 1 6.1-9c.6 3.2-1.6 6.1-4.7 6.1a3.9 3.9 0 0 1-3.9-3.9 3 3 0 0 1 3-3 2.2 2.2 0 0 1 2.2 2.2"),
                    lineWidth: 2
                )
            ]
        case .alpine:
            [
                Part(
                    path: SVGPath.parse("M8.2 3.8h7.6a2 2 0 0 1 1.7 1l3.8 6.4a2 2 0 0 1 0 2l-3.8 6.5a2 2 0 0 1-1.7 1H8.2a2 2 0 0 1-1.7-1l-3.8-6.5a2 2 0 0 1 0-2l3.8-6.4a2 2 0 0 1 1.7-1z"),
                    lineWidth: 1.7
                ),
                Part(path: SVGPath.parse("M5.5 15.5 9.7 9.8l2.6 3.4 1.7-2.2 4.4 4.5"), lineWidth: 1.8),
            ]
        case .macOS:
            []
        case .linux:
            [
                Part(
                    path: SVGPath.parse(
                        "M12 2.8c-2.3 0-3.6 1.9-3.6 4.3 0 1.6-.6 2.6-1.6 4-1.3 1.7-1.9 3.5-1.9 5.2 0 .9.3 1.5.8 1.9-.6.5-.9 1.1-.6 1.6.4.8 2 .6 3.3.9 1 .2 1.8.8 2.6.8h2c.8 0 1.6-.6 2.6-.8 1.3-.3 2.9-.1 3.3-.9.3-.5 0-1.1-.6-1.6.5-.4.8-1 .8-1.9 0-1.7-.6-3.5-1.9-5.2-1-1.4-1.6-2.4-1.6-4 0-2.4-1.3-4.3-3.6-4.3zM10.6 6.2a.8 1 0 1 0 0 2 .8 1 0 1 0 0-2zm2.8 0a.8 1 0 1 0 0 2 .8 1 0 1 0 0-2zM12 11.2c-1.7 0-3 2.2-3 4.6 0 1.4.9 2.2 3 2.2s3-.8 3-2.2c0-2.4-1.3-4.6-3-4.6z"
                    ),
                    lineWidth: nil,
                    evenOdd: true
                )
            ]
        case .windows:
            [
                Part(path: Path(roundedRect: CGRect(x: 4, y: 4.5, width: 16, height: 15), cornerRadius: 2.2), lineWidth: 1.8),
                Part(path: SVGPath.parse("M12 4.5V19.5M4 12H20"), lineWidth: 1.8),
            ]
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
        Group {
            if glyph == .macOS {
                Image(systemName: "apple.logo")
                    .font(.system(size: size * 0.86, weight: .medium))
            } else {
                Canvas { context, canvasSize in
                    context.scaleBy(x: canvasSize.width / 24, y: canvasSize.height / 24)
                    for part in glyph.parts {
                        if let lineWidth = part.lineWidth {
                            context.stroke(
                                part.path,
                                with: .foreground,
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                            )
                        } else {
                            context.fill(part.path, with: .foreground, style: FillStyle(eoFill: part.evenOdd))
                        }
                    }
                }
            }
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
