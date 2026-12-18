import SwiftUI
import TermosDesign

struct ColorTokensPage: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        CatalogPage(title: "Color tokens") {
            CatalogSection(title: "Semantic colors", note: "Each token in normal, Increase Contrast and Reduce Transparency. Values are for this appearance.") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 3), alignment: .leading, spacing: 14) {
                    ForEach(PrismColorToken.allCases, id: \.self) { token in
                        TokenSwatch(token: token, colorScheme: colorScheme)
                    }
                }
            }
            CatalogSection(title: "Host colors") {
                HStack(spacing: 16) {
                    ForEach(HostColor.allCases) { color in
                        VStack(spacing: 8) {
                            HostTile(symbol: .bolt, color: color, size: 52)
                            Text(verbatim: color.rawValue).font(.system(size: 12, weight: .semibold))
                            Text(verbatim: hex(color.rgba)).font(PrismTextStyle.monoCaption.font).foregroundStyle(PrismColorToken.inkTertiary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            CatalogSection(title: "Brand gradient") {
                RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
                    .fill(PrismGradient.brand)
                    .frame(height: 64)
                    .overlay(alignment: .leading) {
                        Text(verbatim: PrismGradient.brandStops.map(hex).joined(separator: "   "))
                            .font(PrismTextStyle.mono.font)
                            .foregroundStyle(.white)
                            .padding(.leading, 20)
                    }
            }
            CatalogSection(title: "Body text contrast", note: "Ink on each surface, WCAG ratio. Body text needs 4.5.") {
                ContrastTable(colorScheme: colorScheme)
            }
            CatalogSection(title: "Terminal palette") {
                TerminalPaletteRow(palette: colorScheme == .dark ? .night : .day)
            }
        }
    }
}

func hex(_ value: PrismRGBA) -> String {
    let r = Int((value.red * 255).rounded())
    let g = Int((value.green * 255).rounded())
    let b = Int((value.blue * 255).rounded())
    let base = String(format: "#%02X%02X%02X", r, g, b)
    return value.alpha < 1 ? "\(base) \(Int((value.alpha * 100).rounded()))%" : base
}

struct TokenSwatch: View {
    var token: PrismColorToken
    var colorScheme: ColorScheme

    var body: some View {
        let variants: [PrismAppearance] = [
            PrismAppearance(colorScheme: colorScheme),
            PrismAppearance(colorScheme: colorScheme, increasedContrast: true),
            PrismAppearance(colorScheme: colorScheme, reduceTransparency: true),
        ]
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(Array(variants.enumerated()), id: \.offset) { _, appearance in
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(token.color(in: appearance))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PrismColorToken.hairlineStrong, lineWidth: 0.5))
                        .frame(width: 26, height: 30)
                }
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Checkerboard()))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: token.rawValue).font(.system(size: 12.5, weight: .semibold))
                Text(verbatim: hex(token.rgba(in: variants[0])))
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
        }
    }
}

struct Checkerboard: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        ImagePaint(image: Image(decorative: Self.tile, scale: 2), scale: 0.5)
    }

    static let tile: CGImage = {
        let size = 16
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.82, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.setFillColor(CGColor(gray: 0.62, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size / 2, height: size / 2))
        context.fill(CGRect(x: size / 2, y: size / 2, width: size / 2, height: size / 2))
        return context.makeImage()!
    }()
}

struct ContrastTable: View {
    var colorScheme: ColorScheme

    var body: some View {
        let appearance = PrismAppearance(colorScheme: colorScheme)
        let background = PrismColorToken.background.rgba(in: appearance)
        let surfaces: [(String, PrismRGBA)] = [
            ("background", background),
            ("surface", PrismColorToken.glassSurface.rgba(in: appearance).composited(over: background)),
            ("control", PrismColorToken.field.rgba(in: appearance)),
            ("glass", PrismColorToken.glassStrong.rgba(in: appearance).composited(over: background)),
            ("sheetFill", PrismColorToken.sheetFill.rgba(in: appearance).composited(over: background)),
            ("terminal", PrismColorToken.terminalBackground.rgba(in: appearance)),
        ]
        let inks: [PrismColorToken] = [.inkPrimary, .inkSecondary, .inkTertiary, .accent, .statusOkText, .statusWarnText, .statusBadText]
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
            GridRow {
                Text(verbatim: "")
                ForEach(surfaces, id: \.0) { Text(verbatim: $0.0).font(.system(size: 11, weight: .semibold)).foregroundStyle(PrismColorToken.inkTertiary) }
            }
            ForEach(inks, id: \.self) { ink in
                GridRow {
                    Text(verbatim: ink.rawValue).font(.system(size: 12, weight: .semibold))
                    ForEach(surfaces, id: \.0) { surface in
                        let ratio = ink.rgba(in: appearance).contrastRatio(with: surface.1)
                        Text(verbatim: String(format: "%.2f", ratio))
                            .font(PrismTextStyle.monoSmall.font)
                            .foregroundStyle(ink.color(in: appearance))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5).fill(surface.1.color))
                    }
                }
            }
        }
    }
}

struct TerminalPaletteRow: View {
    var palette: TerminalPalette

    var body: some View {
        let colors: [(String, PrismRGBA)] = [
            ("background", palette.background), ("foreground", palette.foreground), ("dim", palette.dim),
            ("red", palette.red), ("green", palette.green), ("yellow", palette.yellow),
            ("blue", palette.blue), ("magenta", palette.magenta), ("cyan", palette.cyan), ("selection", palette.selection),
        ]
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: palette.name).font(.system(size: 13, weight: .semibold))
            HStack(spacing: 10) {
                ForEach(colors, id: \.0) { name, color in
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(color.color)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PrismColorToken.hairlineStrong, lineWidth: 0.5))
                            .frame(height: 40)
                        Text(verbatim: name).font(.system(size: 11)).foregroundStyle(PrismColorToken.inkSecondary)
                        Text(verbatim: hex(color)).font(.system(size: 10, design: .monospaced)).foregroundStyle(PrismColorToken.inkTertiary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

struct MetricTokensPage: View {
    var body: some View {
        CatalogPage(title: "Type, radii, spacing, effects") {
            CatalogSection(title: "Text styles") {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(PrismTextStyle.allCases, id: \.self) { style in
                        HStack(alignment: .firstTextBaseline, spacing: 16) {
                            Text(verbatim: "\(style.rawValue)  \(String(format: "%g", style.size))")
                                .font(PrismTextStyle.monoCaption.font)
                                .foregroundStyle(PrismColorToken.inkTertiary)
                                .frame(width: 160, alignment: .leading)
                            Text(verbatim: style.isMonospaced ? "deploy@10.0.4.12" : "Where to next? Connect to api-eu-1")
                                .prismText(style)
                        }
                    }
                }
            }
            CatalogSection(title: "Radii", note: "Concentric with the 26 point window.") {
                HStack(alignment: .bottom, spacing: 20) {
                    ForEach([("window", PrismRadius.window), ("sheet", PrismRadius.sheet), ("panel", PrismRadius.panel), ("card", PrismRadius.card), ("group", PrismRadius.group), ("field", PrismRadius.field), ("tile 44", PrismRadius.tile(44))], id: \.0) { name, radius in
                        VStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .fill(PrismColorToken.glassStrong)
                                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(PrismColorToken.accent, lineWidth: 1.5))
                                .frame(width: 96, height: 72)
                            Text(verbatim: "\(name) \(String(format: "%g", radius))").font(.system(size: 11)).foregroundStyle(PrismColorToken.inkSecondary)
                        }
                    }
                }
            }
            CatalogSection(title: "Spacing") {
                HStack(alignment: .bottom, spacing: 18) {
                    ForEach(PrismSpacing.scale, id: \.self) { value in
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 3).fill(PrismColorToken.accent).frame(width: value, height: value)
                            Text(verbatim: String(format: "%g", value)).font(PrismTextStyle.monoCaption.font).foregroundStyle(PrismColorToken.inkSecondary)
                        }
                    }
                }
            }
            CatalogSection(title: "Shadows and blur", note: "In-page glass has a short contact shadow. Floating sheets cast a wider shadow.") {
                GlassBackdrop(height: 220) {
                    HStack(spacing: 40) {
                        ForEach(GlassLevel.allCases, id: \.self) { level in
                            Text(verbatim: level == .surface ? "In-page glass" : "\(level.rawValue)\nblur \(Int(level.blur.radius))")
                                .multilineTextAlignment(.center)
                                .font(.system(size: 12.5, weight: .semibold))
                                .frame(width: 160, height: 110)
                                .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous), level: level, shadow: level == .sheet ? .float : nil)
                        }
                    }
                }
            }
            CatalogSection(title: "Motion", note: "standard: smooth 0.24 s, quick: snappy 0.16 s, emphasized: spring 0.38 s. All turn off under Reduce Motion; spinners and the agent edge stand still.") {
                EmptyView()
            }
        }
    }
}
