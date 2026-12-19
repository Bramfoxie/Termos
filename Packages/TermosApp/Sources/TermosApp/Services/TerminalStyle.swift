import Foundation
import TermosDesign
import TermosStore
import TermosTerminal

/// Turns settings and host overrides into what a terminal shows and allows.
enum TerminalStyle {
    /// The terminal palette of a Prism palette. Prism defines eight tones; black, white and
    /// the bright row are derived so that every ANSI color stays legible on the background.
    static func palette(_ prism: TermosDesign.TerminalPalette, isDark: Bool) -> TermosTerminal.TerminalAnsiPalette {
        let background = hex(prism.background)
        let foreground = hex(prism.foreground)
        // The dim tone (ANSI bright black) also carries session marker lines,
        // so it moves toward the foreground until it stays readable on the
        // palette background with the host wash behind the terminal.
        let dim = hex(mix(prism.dim, toward: prism.foreground, amount: 0.2))
        let tones = [prism.red, prism.green, prism.yellow, prism.blue, prism.magenta, prism.cyan]
        let normal = tones.map(hex)
        let bright = tones.map { hex(mix($0, toward: isDark ? .white : .black, amount: 0.18)) }
        let black: UInt32 = isDark ? 0x3A3648 : foreground
        let white: UInt32 = isDark ? 0xC9C5D6 : 0x9A96A6
        let brightWhite: UInt32 = isDark ? foreground : 0x7A7686
        let ansi = [black] + normal + [white] + [dim] + bright + [brightWhite]
        let selection = hex(over(prism.selection, background: prism.background))
        return TermosTerminal.TerminalAnsiPalette(
            name: prism.name, ansi: ansi, foreground: foreground, background: background,
            cursor: hex(prism.magenta), selection: selection)
    }

    static func palette(
        for choice: TerminalPaletteChoice, isDark: Bool, accent: PrismAccent = .violet, systemAccent: PrismRGBA? = nil
    ) -> TermosTerminal.TerminalAnsiPalette {
        let dark = switch choice {
        case .automatic: isDark
        case .night: true
        case .day: false
        }
        let appearance = PrismAppearance(colorScheme: dark ? .dark : .light, accent: accent, systemAccent: systemAccent)
        return palette(.resolved(for: appearance), isDark: dark)
    }

    static let night = palette(.night, isDark: true)
    static let day = palette(.day, isDark: false)

    /// Settings with the overrides of `host` applied. The default background is clear:
    /// the tab paints the palette background with the host glow behind the grid.
    @MainActor
    static func appearance(
        settings: AppSettings, host: HostSnapshot?, isDark: Bool, systemAccent: PrismRGBA? = nil
    ) -> TerminalAppearance {
        let choice = host?.paletteID.flatMap(TerminalPaletteChoice.init(identifier:)) ?? settings.defaultPalette
        let family = host?.fontFamily.flatMap { $0.isEmpty ? nil : $0 } ?? settings.fontFamily
        return TerminalAppearance(
            fontName: family == AppSettings.defaultFontFamily ? "" : family,
            fontSize: host?.fontSize ?? settings.fontSize,
            palette: palette(for: choice, isDark: isDark, accent: settings.accent, systemAccent: systemAccent),
            cursor: settings.cursorBlink ? .blinkingBlock : .steadyBlock,
            padding: 0,
            backgroundOpacity: 0)
    }

    /// The colors of a terminal for `host` as the window around it shows them.
    @MainActor
    static func prismPalette(settings: AppSettings, host: HostSnapshot?, isDark: Bool) -> TermosDesign.TerminalPalette {
        let choice = host?.paletteID.flatMap(TerminalPaletteChoice.init(identifier:)) ?? settings.defaultPalette
        switch choice {
        case .automatic: return isDark ? .night : .day
        case .night: return .night
        case .day: return .day
        }
    }

    @MainActor
    static func policy(settings: AppSettings) -> TerminalSecurityPolicy {
        var policy = TerminalSecurityPolicy()
        policy.clipboardWrite = switch settings.clipboardWritePolicy {
        case .ask: .ask
        case .allow: .allow
        case .deny: .deny
        }
        policy.confirmMultilinePaste = settings.confirmPaste
        return policy
    }

    private static func hex(_ color: PrismRGBA) -> UInt32 {
        func channel(_ value: Double) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return channel(color.red) << 16 | channel(color.green) << 8 | channel(color.blue)
    }

    private static func mix(_ color: PrismRGBA, toward target: PrismRGBA, amount: Double) -> PrismRGBA {
        PrismRGBA(
            red: color.red + (target.red - color.red) * amount,
            green: color.green + (target.green - color.green) * amount,
            blue: color.blue + (target.blue - color.blue) * amount)
    }

    private static func over(_ color: PrismRGBA, background: PrismRGBA) -> PrismRGBA {
        mix(background, toward: PrismRGBA(red: color.red, green: color.green, blue: color.blue), amount: color.alpha)
    }
}

private extension PrismRGBA {
    static let white = PrismRGBA(red: 1, green: 1, blue: 1)
    static let black = PrismRGBA(red: 0, green: 0, blue: 0)
}
