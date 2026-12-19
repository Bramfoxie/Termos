import SwiftUI
import Testing
@testable import TermosDesign

private struct PaletteRow: Sendable, CustomTestStringConvertible {
    var token: PrismColorToken
    var light: PrismRGBA
    var dark: PrismRGBA

    var testDescription: String { token.rawValue }
}

private let referenceTable: [PaletteRow] = [
    PaletteRow(token: .background, light: PrismRGBA(hex: 0xDFD7EE), dark: PrismRGBA(hex: 0x141022)),
    PaletteRow(token: .inkPrimary, light: PrismRGBA(hex: 0x17151E), dark: PrismRGBA(hex: 0xF5F3FB)),
    PaletteRow(token: .inkSecondary, light: PrismRGBA(hex: 0x47445A), dark: PrismRGBA(hex: 0xBDB9CC)),
    PaletteRow(token: .inkTertiary, light: PrismRGBA(hex: 0x595168), dark: PrismRGBA(hex: 0xB9B1CA)),
    PaletteRow(token: .accent, light: PrismRGBA(hex: 0x5033CF), dark: PrismRGBA(hex: 0xB5A4FF)),
    PaletteRow(token: .accentFill, light: PrismRGBA(hex: 0x5033CF), dark: PrismRGBA(hex: 0xB5A4FF)),
    PaletteRow(token: .onAccent, light: PrismRGBA(hex: 0xFFFFFF), dark: PrismRGBA(hex: 0x0D0C13)),
    PaletteRow(token: .glassFill, light: PrismRGBA(hex: 0xFFFDFE, alpha: 0.85), dark: PrismRGBA(hex: 0x241E36, alpha: 0.90)),
    PaletteRow(token: .glassStrong, light: PrismRGBA(hex: 0xFFFFFF, alpha: 0.88), dark: PrismRGBA(hex: 0x2B2341, alpha: 0.92)),
    PaletteRow(token: .sheetFill, light: PrismRGBA(hex: 0xE6DEF2, alpha: 0.93), dark: PrismRGBA(hex: 0x140E21, alpha: 0.98)),
    PaletteRow(token: .statusOkRing, light: PrismRGBA(hex: 0x008C40), dark: PrismRGBA(hex: 0x37F487)),
    PaletteRow(token: .statusWarnText, light: PrismRGBA(hex: 0x804800), dark: PrismRGBA(hex: 0xFBBF24)),
    PaletteRow(token: .statusWarnRing, light: PrismRGBA(hex: 0xF5A524), dark: PrismRGBA(hex: 0xF5A524)),
    PaletteRow(token: .statusBadText, light: PrismRGBA(hex: 0xAB0F2D), dark: PrismRGBA(hex: 0xFF8B98)),
    PaletteRow(token: .statusBadRing, light: PrismRGBA(hex: 0xFF3B4E), dark: PrismRGBA(hex: 0xFF4757)),
    PaletteRow(token: .terminalBackground, light: PrismRGBA(hex: 0xFBF9F6), dark: PrismRGBA(hex: 0x12101A)),
]

private func isClose(_ a: PrismRGBA, _ b: PrismRGBA, tolerance: Double = 0.002) -> Bool {
    abs(a.red - b.red) <= tolerance && abs(a.green - b.green) <= tolerance
        && abs(a.blue - b.blue) <= tolerance && abs(a.alpha - b.alpha) <= tolerance
}

private let appearances: [PrismAppearance] = [.light, .dark]

private let accessibilityVariants: [PrismAppearance] = [ColorScheme.light, .dark].flatMap { scheme in
    [
        PrismAppearance(colorScheme: scheme),
        PrismAppearance(colorScheme: scheme, increasedContrast: true),
        PrismAppearance(colorScheme: scheme, reduceTransparency: true),
        PrismAppearance(colorScheme: scheme, increasedContrast: true, reduceTransparency: true),
    ]
}

private let allVariants: [PrismAppearance] = accessibilityVariants.flatMap { appearance in
    PrismAccent.allCases.flatMap { accent in
        let systemColors: [PrismRGBA?] = accent == .system
            ? [0x007AFF, 0xFF3B30, 0xFFCC00, 0x808080].map { PrismRGBA(hex: $0) }
            : [nil]
        return systemColors.map { systemColor in
            var variant = appearance
            variant.accent = accent
            variant.systemAccent = systemColor
            return variant
        }
    }
}

private let bodyInks: [PrismColorToken] = [
    .inkPrimary, .inkSecondary, .inkTertiary, .accent, .statusOkText, .statusWarnText, .statusBadText,
]

private let textSurfaces: [PrismColorToken] = [
    .background, .surface, .glassSurface, .glassFill, .glassStrong, .glassBright, .sheetFill, .field, .controlHover,
]

/// The opaque color a surface shows when it lies on the window background.
private func surface(_ token: PrismColorToken, in appearance: PrismAppearance) -> PrismRGBA {
    let background = PrismColorToken.background.rgba(in: appearance)
    return token.rgba(in: appearance).composited(over: background)
}

@Suite("Color tokens")
struct ColorTokenTests {
    @Test("Palette values match the reference table", arguments: referenceTable)
    fileprivate func matchesNotes(_ row: PaletteRow) {
        #expect(isClose(row.token.rgba(in: .light), row.light), "light \(row.token)")
        #expect(isClose(row.token.rgba(in: .dark), row.dark), "dark \(row.token)")
    }

    @Test("Positive state text and the switch use separate greens", arguments: allVariants)
    func positiveState(_ appearance: PrismAppearance) {
        let text = PrismColorToken.statusOkText.rgba(in: appearance)
        let track = PrismColorToken.switchTrackOn.rgba(in: appearance)
        #expect(text != track)
        for token in textSurfaces {
            #expect(text.contrastRatio(with: surface(token, in: appearance)) >= 4.5)
        }
    }

    @Test("Host colors match the notes")
    func hostColors() {
        let expected: [HostColor: UInt32] = [
            .coral: 0xFF6B57, .orange: 0xFB7A35, .amber: 0xF59E0B, .green: 0x22C55E, .teal: 0x14B8A6,
            .blue: 0x3B82F6, .indigo: 0x6366F1, .violet: 0x8B5CF6, .pink: 0xEC4899, .slate: 0x64748B,
        ]
        #expect(HostColor.allCases.count == 10)
        for color in HostColor.allCases {
            #expect(isClose(color.rgba, PrismRGBA(hex: expected[color]!)), "\(color)")
        }
    }

    @Test("Brand gradient stops match the notes")
    func brandGradient() {
        let expected = [PrismRGBA(hex: 0xFF7A59), PrismRGBA(hex: 0xF0459B), PrismRGBA(hex: 0x7357F6)]
        #expect(zip(PrismGradient.brandStops, expected).allSatisfy { isClose($0, $1) })
    }

    @Test("Body text reaches 4.5:1 on every text surface", arguments: allVariants)
    func bodyTextContrast(_ appearance: PrismAppearance) {
        for ink in bodyInks {
            for token in textSurfaces {
                let ratio = ink.rgba(in: appearance).contrastRatio(with: surface(token, in: appearance))
                #expect(ratio >= 4.5, "\(ink) on \(token): \(ratio) in \(appearance)")
            }
        }
    }

    @Test("Glass keeps ink readable over the brightest and darkest backdrops", arguments: allVariants)
    func glassContrast(_ appearance: PrismAppearance) {
        let backdrops = [PrismRGBA(hex: 0x000000), PrismRGBA(hex: 0xFFFFFF)]
        let glass: [PrismColorToken] = [.glassSurface, .glassFill, .glassStrong, .glassBright, .sheetFill]
        for token in glass {
            for backdrop in backdrops {
                let fill = token.rgba(in: appearance).composited(over: backdrop)
                let samples = token == .glassSurface
                    ? HostColor.allCases.map { $0.rgba.withAlpha(CornerWash.opacity(in: appearance)).composited(over: fill) }
                    : [fill]
                for sample in samples {
                    for ink in bodyInks {
                        let ratio = ink.rgba(in: appearance).contrastRatio(with: sample)
                        #expect(ratio >= 4.5, "\(ink) on \(token): \(ratio) in \(appearance)")
                    }
                }
            }
        }
    }

    @Test("Glass fill separates from the window and controls keep a visible boundary", arguments: allVariants)
    func boundaries(_ appearance: PrismAppearance) {
        let page = surface(.background, in: appearance)
        let panel = surface(.glassSurface, in: appearance)
        let field = surface(.field, in: appearance)
        #expect(page.contrastRatio(with: panel) >= 1.17)
        #expect(panel != field)
        for backdrop in textSurfaces + [.controlPressed] {
            let fill = surface(backdrop, in: appearance)
            #expect(surface(.controlOutline, in: appearance).contrastRatio(with: fill) >= 3, "\(backdrop)")
            #expect(surface(.accent, in: appearance).contrastRatio(with: fill) >= 3, "\(backdrop)")
        }
    }

    @Test("Confirmation text and actions stay readable on the sheet glass", arguments: allVariants)
    func confirmationContrast(_ appearance: PrismAppearance) {
        for backdrop in [PrismRGBA(hex: 0x000000), PrismRGBA(hex: 0xFFFFFF)] {
            let sheet = PrismColorToken.sheetFill.rgba(in: appearance).composited(over: backdrop)
            for ink in [PrismColorToken.inkPrimary, .inkSecondary] {
                #expect(ink.rgba(in: appearance).contrastRatio(with: sheet) >= 4.5, "\(ink) on sheetFill over \(backdrop)")
            }
            let detailFill = PrismColorToken.field.rgba(in: appearance).composited(over: sheet)
            #expect(PrismColorToken.inkPrimary.rgba(in: appearance).contrastRatio(with: detailFill) >= 4.5)
            #expect(PrismColorToken.onAccent.rgba(in: appearance).contrastRatio(with: PrismColorToken.accentFill.rgba(in: appearance)) >= 4.5)
            #expect(PrismColorToken.onStatus.rgba(in: appearance).contrastRatio(with: PrismColorToken.statusBadText.rgba(in: appearance)) >= 4.5)
            let cancelFill = PrismColorToken.field.rgba(in: appearance).composited(over: sheet)
            #expect(PrismColorToken.inkPrimary.rgba(in: appearance).contrastRatio(with: cancelFill) >= 4.5)
        }
    }

    @Test("A sheet or popover remains distinct from the glass groups it contains", arguments: allVariants)
    func sheetGroupSeparation(_ appearance: PrismAppearance) {
        for underneath in [PrismRGBA(hex: 0x000000), PrismRGBA(hex: 0xFFFFFF)] {
            let sheet = PrismColorToken.sheetFill.rgba(in: appearance).composited(over: underneath)
            let group = PrismColorToken.glassSurface.rgba(in: appearance).composited(over: sheet)
            #expect(group.contrastRatio(with: sheet) >= 1.15)
        }
    }

    @Test("Switch tracks and thumbs stay visible in every state", arguments: allVariants)
    func switchContrast(_ appearance: PrismAppearance) {
        for enabled in [false, true] {
            let flags = InteractionFlags(hovered: false, pressed: false, focused: false, enabled: enabled, forced: nil)
            let off = ControlChrome(shape: Capsule(), flags: flags, solid: .switchTrackOff, hasError: false, disabledOutline: .controlOutline)
            let on = ControlChrome(shape: Capsule(), flags: flags, solid: .switchTrackOn, hasError: false, disabledOutline: .controlOutline)
            let offThumb = enabled ? PrismColorToken.switchThumb : .disabledInk
            let onThumb = enabled ? PrismColorToken.switchThumbOn : .disabledInk
            for token in [PrismColorToken.surface, .glassSurface, .sheetFill] {
                let backdrop = surface(token, in: appearance)
                #expect(off.outline.rgba(in: appearance).contrastRatio(with: backdrop) >= 3)
                #expect(on.outline.rgba(in: appearance).contrastRatio(with: backdrop) >= 3)
                #expect(offThumb.rgba(in: appearance).contrastRatio(with: off.fill(in: appearance).composited(over: backdrop)) >= 3)
                #expect(onThumb.rgba(in: appearance).contrastRatio(with: on.fill(in: appearance).composited(over: backdrop)) >= 3)
            }
        }
    }

    @Test("Control labels remain readable in every state", arguments: allVariants)
    func controlContrast(_ appearance: PrismAppearance) {
        for fill in [PrismColorToken.field, .controlHover, .controlPressed] {
            for ink in [PrismColorToken.inkPrimary, .inkSecondary, .inkTertiary, .accent, .statusBadText] {
                #expect(surface(ink, in: appearance).contrastRatio(with: surface(fill, in: appearance)) >= 4.5, "\(ink) on \(fill)")
            }
        }
        for fill in [PrismColorToken.statusBadText, .statusOkText] {
            #expect(surface(.onStatus, in: appearance).contrastRatio(with: surface(fill, in: appearance)) >= 4.5)
        }
        #expect(surface(.onAccent, in: appearance).contrastRatio(with: surface(.accentFill, in: appearance)) >= 4.5)
        let disabled = surface(.disabledFill, in: appearance)
        #expect(surface(.disabledInk, in: appearance).contrastRatio(with: disabled) >= 3)
        for backdrop in textSurfaces + [.disabledFill] {
            #expect(surface(.disabledOutline, in: appearance).contrastRatio(with: surface(backdrop, in: appearance)) >= 2)
        }
    }

    @Test("Each disabled text button retains label and outline contrast", arguments: allVariants)
    func disabledButtons(_ appearance: PrismAppearance) {
        let size = PrismControlSize.regular
        for kind in PrismButtonStyle.Kind.allCases {
            let flags = InteractionFlags(hovered: true, pressed: true, focused: true, enabled: false, forced: .focused)
            let chrome = ControlChrome(shape: size.shape, flags: flags, solid: kind.solid, hasError: false)
            let ink = kind.ink(isEnabled: false).rgba(in: appearance)
            let outline = chrome.outline.rgba(in: appearance)
            #expect(!flags.isFocused)
            for token in textSurfaces {
                let backdrop = surface(token, in: appearance)
                let fill = chrome.fill(in: appearance).composited(over: backdrop)
                #expect(ink.contrastRatio(with: fill) >= 4.5, "\(kind) on \(token)")
                #expect(outline.contrastRatio(with: fill) >= 2)
                #expect(outline.contrastRatio(with: backdrop) >= 2)
            }
        }
    }

    @Test("Toolbar labels and outlines retain contrast over the ambient wash", arguments: allVariants)
    func toolbarContrast(_ appearance: PrismAppearance) {
        let page = PrismColorToken.background.rgba(in: appearance)
        let glass = PrismColorToken.glassFill.rgba(in: appearance)
        let size = PrismControlSize.regular
        for state in [nil, PrismForcedInteraction.hover, .pressed] {
            let flags = InteractionFlags(hovered: false, pressed: false, focused: false, enabled: true, forced: state)
            let standard = ControlChrome(shape: size.shape, flags: flags, solid: nil, hasError: false)
            let selected = ControlChrome(shape: size.shape, flags: flags, solid: .accentFill, hasError: false)
            let colors = HostColor.allCases.map(\.rgba) + [appearance.accent.lightSource(systemColor: appearance.systemAccent)]
            for color in colors {
                let wash = color.withAlpha(AmbientWash.peakOpacity * AmbientWash.opacity(in: appearance)).composited(over: page)
                let backdrop = glass.composited(over: wash)
                let standardFill = standard.fill(in: appearance).composited(over: backdrop)
                let selectedFill = selected.fill(in: appearance).composited(over: backdrop)
                #expect(PrismColorToken.inkPrimary.rgba(in: appearance).contrastRatio(with: standardFill) >= 4.5)
                #expect(PrismColorToken.inkSecondary.rgba(in: appearance).contrastRatio(with: standardFill) >= 4.5)
                #expect(PrismColorToken.onAccent.rgba(in: appearance).contrastRatio(with: selectedFill) >= 4.5)
                #expect(standard.outline.rgba(in: appearance).contrastRatio(with: backdrop) >= 3, "\(color)")
                #expect(selected.outline.rgba(in: appearance).contrastRatio(with: backdrop) >= 3, "\(color)")
            }
        }
    }

    @Test("Segmented tracks keep both states readable", arguments: allVariants)
    func segmentContrast(_ appearance: PrismAppearance) {
        let thumb = PrismColorToken.accentFill.rgba(in: appearance)
        let thumbOutline = PrismColorToken.accent.rgba(in: appearance)
        let backdrop = surface(.glassSurface, in: appearance)
        for token in [PrismColorToken.field, .glassFill, .controlHover] {
            let track = token.rgba(in: appearance).composited(over: backdrop)
            #expect(PrismColorToken.inkSecondary.rgba(in: appearance).contrastRatio(with: track) >= 4.5)
            #expect(thumbOutline.contrastRatio(with: track) >= 3)
        }
        #expect(PrismColorToken.onAccent.rgba(in: appearance).contrastRatio(with: thumb) >= 4.5)
        let disabledInk = PrismColorToken.disabledInk.rgba(in: appearance)
        #expect(disabledInk.contrastRatio(with: surface(.disabledFill, in: appearance)) >= 3)
        #expect(disabledInk.contrastRatio(with: surface(.surface, in: appearance)) >= 3)
    }

    @Test("Text on accent and terminal text reach 4.5:1", arguments: allVariants)
    func accentAndTerminalContrast(_ appearance: PrismAppearance) {
        let onAccent = PrismColorToken.onAccent.rgba(in: appearance)
        #expect(onAccent.contrastRatio(with: PrismColorToken.accentFill.rgba(in: appearance)) >= 4.5)
        let terminal = PrismColorToken.terminalBackground.rgba(in: appearance)
        let terminalInks: [PrismColorToken] = [
            .terminalForeground, .terminalDim, .terminalRed, .terminalGreen, .terminalYellow,
            .terminalBlue, .terminalMagenta, .terminalCyan,
        ]
        for ink in terminalInks {
            let ratio = ink.rgba(in: appearance).contrastRatio(with: terminal)
            #expect(ratio >= 4.5, "\(ink): \(ratio) in \(appearance)")
        }
    }

    @Test("Accessibility settings use opaque surfaces", arguments: allVariants)
    func opaqueSurfaces(_ appearance: PrismAppearance) {
        guard appearance.reduceTransparency || appearance.increasedContrast else { return }
        for token in PrismColorToken.allCases where token.usesGlassSurface {
            #expect(token.rgba(in: appearance) == PrismColorToken.surface.rgba(in: appearance))
        }
        if appearance.reduceTransparency {
            for token in PrismColorToken.allCases where token.isTranslucentSurface {
                #expect(token.rgba(in: appearance).isOpaque, "\(token)")
            }
            #expect(PrismColorToken.scrim.rgba(in: appearance).alpha >= 0.86)
        }
    }

    /// Brighter high-contrast surfaces may cost a little contrast where it is already far
    /// above the AAA level of 7:1, so only text below that level must not lose any.
    @Test("Increase Contrast keeps text at 7:1 or raises it", arguments: [ColorScheme.light, .dark])
    func increaseContrast(_ scheme: ColorScheme) {
        let normal = PrismAppearance(colorScheme: scheme)
        let high = PrismAppearance(colorScheme: scheme, increasedContrast: true)
        for ink in bodyInks + [.inkTertiary] {
            for token in textSurfaces {
                let before = ink.rgba(in: normal).contrastRatio(with: surface(token, in: normal))
                let after = ink.rgba(in: high).contrastRatio(with: surface(token, in: high))
                #expect(after >= min(before, 7) - 0.01, "\(ink) on \(token): \(before) -> \(after)")
            }
        }
        let hairline = PrismColorToken.hairline
        #expect(hairline.rgba(in: high).alpha >= hairline.rgba(in: normal).alpha)
    }

    @Test("A label on an accent fill stays readable in every state", arguments: allVariants)
    func accentFillLabels(_ appearance: PrismAppearance) {
        let label = PrismColorToken.onAccent.rgba(in: appearance)
        #expect([PrismRGBA.lightLabel, .darkLabel].contains(label))
        for state in [nil, PrismForcedInteraction.hover, .pressed] {
            let flags = InteractionFlags(hovered: false, pressed: false, focused: false, enabled: true, forced: state)
            let chrome = ControlChrome(shape: PrismControlSize.regular.shape, flags: flags, solid: .accentFill, hasError: false)
            let ratio = label.contrastRatio(with: chrome.fill(in: appearance))
            #expect(ratio >= 4.5, "\(String(describing: state)): \(ratio) in \(appearance)")
        }
    }

    @Test("Accent ink reads on the accent selection tint", arguments: allVariants)
    func accentTintContrast(_ appearance: PrismAppearance) {
        for token in [PrismColorToken.surface, .glassSurface, .sheetFill] {
            let tint = PrismColorToken.accentSoft.rgba(in: appearance).composited(over: surface(token, in: appearance))
            #expect(PrismColorToken.accent.rgba(in: appearance).contrastRatio(with: tint) >= 4.5, "\(token) in \(appearance)")
            #expect(PrismColorToken.inkPrimary.rgba(in: appearance).contrastRatio(with: tint) >= 4.5, "\(token) in \(appearance)")
        }
    }

    @Test("Named accents fill with a vivid color", arguments: [ColorScheme.light, .dark])
    func vividFills(_ scheme: ColorScheme) {
        for accent in [PrismAccent.violet, .blue, .teal, .green, .orange, .pink] {
            var appearance = PrismAppearance(colorScheme: scheme)
            appearance.accent = accent
            let fill = PrismColorToken.accentFill.rgba(in: appearance)
            #expect(fill.chroma >= (scheme == .dark ? 0.09 : 0.12), "\(accent): \(fill.chroma)")
        }
    }

    @Test("Shadows take the hue of the accent", arguments: [ColorScheme.light, .dark])
    func shadowsFollowTheAccent(_ scheme: ColorScheme) {
        let violet = PrismAppearance(colorScheme: scheme)
        let green = PrismAppearance(colorScheme: scheme, accent: .green)
        for kind in PrismShadow.Kind.allCases {
            let drops = PrismShadow.recipe(kind, in: green).drops
            for (drop, base) in zip(drops, PrismShadow.recipe(kind, in: violet).drops) {
                #expect(drop.color.blue <= drop.color.green)
                #expect(drop.color.alpha == base.color.alpha)
            }
        }
    }

    @Test("Every token resolves in every appearance", arguments: allVariants)
    func resolvesEverywhere(_ appearance: PrismAppearance) {
        for token in PrismColorToken.allCases {
            let value = token.rgba(in: appearance)
            #expect((0...1).contains(value.alpha) && (0...1).contains(value.red))
        }
        let palette = TerminalPalette.resolved(for: appearance)
        #expect(palette.background == PrismColorToken.terminalBackground.rgba(in: appearance))
    }
}

@Suite("Metrics and type")
struct MetricTests {
    @Test func radiiFollowTheNotes() {
        #expect(PrismRadius.window == 16)
        #expect(PrismRadius.windowPanel == PrismRadius.window - PrismRadius.windowPanelInset)
        #expect(PrismRadius.sidebarItem <= PrismRadius.windowPanel)
        #expect(PrismRadius.panel == 18)
        #expect(PrismRadius.card == 16)
        #expect(PrismRadius.group == 12)
        #expect(abs(PrismRadius.tile(50) - 14) < 0.001)
    }

    @Test func spacingScale() {
        #expect(PrismSpacing.scale == [4, 8, 12, 16, 24, 32, 40, 48])
    }

    @Test func typeSizes() {
        #expect(PrismTextStyle.title.size == 32)
        #expect(PrismTextStyle.sectionHead.size == 15)
        #expect(PrismTextStyle.body.size == 13)
        #expect(PrismTextStyle.mono.isMonospaced)
    }

    @Test func blurRecipes() {
        #expect(PrismBlur.bar.radius == 28 && PrismBlur.bar.saturation == 1.9)
        #expect(PrismBlur.sheet.radius == 44 && PrismBlur.sheet.saturation == 2.1)
    }

    @Test func reduceMotionDropsAnimation() {
        #expect(PrismMotion.animation(PrismMotion.standard, reduceMotion: true) == nil)
        #expect(PrismMotion.animation(PrismMotion.standard, reduceMotion: false) != nil)
    }

    @Test func theTopBarRowIsCenteredOnTheWindowButtons() {
        // A unified toolbar puts the 14 point window buttons 19 points from the top.
        let buttonCenter: CGFloat = 19 + 14 / 2
        let rowCenter = PrismWindowLayout.gap + PrismWindowLayout.barHeight / 2
        #expect(rowCenter == buttonCenter)
        #expect(PrismWindowLayout.barControl.height == PrismWindowLayout.barHeight)
    }

    @Test func theRailKeepsTheIconsOfTheExpandedSidebarInPlace() {
        let layout = PrismWindowLayout.self
        #expect(layout.railWidth / 2 == layout.sidebarIconAxis)
        #expect(layout.railItem == layout.sidebarRow)
        #expect((layout.railWidth - layout.railItem) / 2 == layout.sidebarRowInset)
        #expect(layout.railLogo + 2 * layout.railLogoInset == layout.railWidth)
        #expect(layout.railLogo == layout.sidebarIcon)
    }
}
