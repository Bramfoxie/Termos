import SwiftUI
import TermosDesign

struct IdentityPage: View {
    var body: some View {
        CatalogPage(title: "Host identity") {
            CatalogSection(title: "Host tile", note: "20 to 96 points. Corner radius is 28 percent of the size.") {
                HStack(alignment: .bottom, spacing: 22) {
                    ForEach([20, 28, 36, 44, 56, 72, 96] as [CGFloat], id: \.self) { size in
                        VStack(spacing: 8) {
                            HostTile(symbol: .bolt, color: .coral, size: size)
                            Text(verbatim: String(format: "%g", size)).font(PrismTextStyle.monoCaption.font).foregroundStyle(PrismColorToken.inkTertiary)
                        }
                    }
                }
            }
            CatalogSection(title: "Operating system marks") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 16)], alignment: .leading, spacing: 16) {
                    ForEach(OSGlyph.allCases, id: \.self) { glyph in
                        HStack(spacing: 6) {
                            OSGlyphView(glyph, size: 12)
                            OSGlyphView(glyph, size: 16)
                            Text(verbatim: glyph.rawValue).font(PrismTextStyle.caption.font)
                        }
                        .foregroundStyle(PrismColorToken.inkSecondary)
                    }
                }
            }
            CatalogSection(title: "Symbols") {
                HStack(spacing: 14) {
                    let symbols: [HostSymbol] = [.bolt, .rack, .database, .globe, .flask, .mini, .drive, .hammer, .chart, .house, .briefcase, .laptop, .person, .terminal]
                    ForEach(Array(symbols.enumerated()), id: \.offset) { index, symbol in
                        HostTile(symbol: symbol, color: HostColor.allCases[index % HostColor.allCases.count], size: 52)
                    }
                }
            }
            CatalogSection(title: "Status ring and label", note: "Idle has no ring. Connecting turns a dashed ring; under Reduce Motion it stands still.") {
                HStack(alignment: .top, spacing: 44) {
                    ForEach(ConnectionStatus.allCases, id: \.self) { status in
                        VStack(spacing: 14) {
                            HostTile(symbol: .database, color: .teal, size: 56)
                                .statusRing(status, tileSize: 56)
                            HostTile(symbol: .database, color: .teal, size: 28)
                                .statusRing(status, tileSize: 28)
                            StatusLabel(statusText(status), status: status)
                            StatusLabel(statusText(status), status: status, size: .small)
                        }
                        .frame(minWidth: 120)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        BrandMark(size: 28)
                        BrandMark(size: 56)
                        BrandMark(size: 104)
                    }
                }
            }
            CatalogSection(title: "Ambient wash and host glow", note: "Light behind the window comes from the hosts in use.") {
                HStack(spacing: 20) {
                    ZStack {
                        Rectangle().fill(PrismColorToken.background)
                        AmbientWash(colors: [.coral, .violet, .teal])
                    }
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous))
                    ZStack {
                        Rectangle().fill(PrismColorToken.terminalBackground)
                        HostGlow(color: .coral)
                        FakeTerminalText(lines: Array(FakeTerminal.session.prefix(6)), fontSize: 12, lineHeight: 18)
                            .padding(20)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous))
                }
            }
            CatalogSection(title: "Agent edge", note: "Shown while AI access drives a session. Draws outside layout, takes no clicks, hidden from VoiceOver.") {
                HStack(spacing: 40) {
                    RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous)
                        .fill(PrismColorToken.terminalBackground)
                        .frame(width: 360, height: 160)
                        .agentEdge(true, cornerRadius: PrismRadius.panel)
                    RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous)
                        .fill(PrismColorToken.glassStrong)
                        .frame(width: 360, height: 160)
                        .agentEdge(true, cornerRadius: PrismRadius.panel)
                }
                .padding(12)
            }
        }
    }

    private func statusText(_ status: ConnectionStatus) -> String {
        switch status {
        case .idle: "Idle"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .failed: "Failed"
        }
    }
}

struct GlassPage: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        CatalogPage(title: "Glass") {
            ForEach([GlassBacking.frosted, .liquid], id: \.self) { backing in
                CatalogSection(title: backing == .frosted ? "Frosted backing (default)" : "Liquid Glass backing", note: backing == .frosted ? "Material blur behind translucent surfaces." : "System refraction below the contrast tint.") {
                    surfaces
                        .environment(\.prismGlassBacking, backing)
                }
            }
            CatalogSection(title: "Reduce Transparency", note: "Surfaces turn opaque with the same contrast.") {
                surfaces
                    .environment(\.prismReduceTransparencyOverride, true)
            }
            CatalogSection(title: "Increase Contrast", note: "Stronger hairlines and inks.") {
                surfaces
                    .environment(\.prismIncreasedContrastOverride, true)
            }
        }
    }

    private var surfaces: some View {
        GlassBackdrop(height: 250) {
            HStack(alignment: .center, spacing: 22) {
                GlassPanel {
                    VStack(alignment: .leading, spacing: 6) {
                        PanelHeader("Panel", systemImage: "square.stack.3d.up")
                        Text(verbatim: "Body text on the sidebar").prismText(.body)
                        Text(verbatim: "Secondary text").prismText(.callout).foregroundStyle(PrismColorToken.inkSecondary)
                    }
                    .frame(width: 210, alignment: .leading)
                }
                .frame(width: 250, height: 130)
                GlassCard(wash: .violet) {
                    VStack(alignment: .leading, spacing: 6) {
                        HostTile(symbol: .flask, color: .violet, size: 36)
                        Text(verbatim: "Card with host wash").prismText(.cardTitle)
                        Text(verbatim: "deploy@staging").prismText(.monoSmall).foregroundStyle(PrismColorToken.inkSecondary)
                    }
                    .frame(width: 180, alignment: .leading)
                }
                VStack(spacing: 14) {
                    GlassCapsule {
                        Label { Text(verbatim: "Capsule") } icon: { Image(systemName: "capsule") }
                            .prismText(.callout)
                    }
                    GlassCapsule(level: .strong, tint: .coral) {
                        Label { Text(verbatim: "Tinted") } icon: { Image(systemName: "paintbrush") }
                            .prismText(.callout)
                    }
                }
                GlassSheet(cornerRadius: PrismRadius.panel) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "Sheet").prismText(.cardTitle)
                        PrismGroup {
                            KeyValueRow("State", value: "Ready", keyWidth: 42)
                        }
                    }
                    .padding(18)
                    .frame(width: 200, alignment: .leading)
                }
            }
        }
    }
}
