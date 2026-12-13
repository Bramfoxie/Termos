import SwiftUI
import TermosDesign

struct EditorScreen: View {
    var body: some View {
        MockFrame {
            ZStack(alignment: .topLeading) {
                HomeWindowContent(selectedSidebarItem: "prod")
                Rectangle()
                    .fill(PrismColorToken.scrim)
                    .accessibilityHidden(true)
                HostEditorSheet()
                    .frame(width: 1080, height: 700)
                    .offset(x: 180, y: 100)
            }
        }
    }
}

struct HostEditorSheet: View {
    @State private var color: HostColor = .coral
    @State private var symbol: HostSymbol = .bolt
    @State private var tab = "general"
    @State private var name = "api-eu-1"
    @State private var address = "10.0.4.12"
    @State private var port = "22"
    @State private var fontSize = "13 pt"
    @State private var password = "Tq8#vR2!mW4p-Lz"
    @State private var key = ""
    @State private var palette = "night"
    @State private var aiAccess = "ask"
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        GlassSheet {
            HStack(spacing: 0) {
                identityColumn
                    .frame(width: 340)
                Rectangle().fill(PrismColorToken.hairline).frame(width: 0.5)
                formColumn
            }
        }
    }

    private var identityColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 0) {
                HostTile(symbol: symbol, color: color, size: 96)
                    .statusRing(.connected, tileSize: 96)
                Text(verbatim: name)
                    .prismText(.sheetTitle)
                    .padding(.top, 22)
                Text(verbatim: "deploy@\(address)")
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .padding(.top, 3)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            GroupLabel("Color").padding(.top, 28).padding(.bottom, 4)
            ColorSwatchPicker(selection: $color, spacing: 4, colorName: Sample.colorName)
            GroupLabel("Symbol").padding(.top, 18).padding(.bottom, 4)
            SymbolPickerGrid(selection: $symbol, tint: color, symbolName: Sample.symbolName)
            GroupLabel("Preview").padding(.top, 18).padding(.bottom, 8)
            HostAppearancePreview(
                host: HostSummary(id: "preview", name: name, address: address, symbol: symbol, color: color),
                lines: previewLines
            )
            .frame(height: 118)
            Text(verbatim: "The color tints the tab, the glow above the terminal, the cursor and the status ring.")
                .font(.system(size: 12))
                .lineSpacing(2)
                .foregroundStyle(PrismColorToken.inkTertiary)
                .padding(.top, 10)
                .padding(.horizontal, 4)
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 28, leading: 28, bottom: 24, trailing: 28))
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            LinearGradient(colors: [color.wash(0.2), color.wash(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.55))
        }
    }

    private var previewLines: [AttributedString] {
        let palette = TerminalPalette.resolved(for: appearance)
        return [
            .colored([("deploy@api-eu-1", palette.green), (":", palette.foreground), ("~", palette.blue), ("$ tmux new -A -s main", palette.foreground)]),
            .colored([("[attached to session main]", palette.dim)]),
        ]
    }

    private var formColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 24) {
                Text(verbatim: "Edit host")
                    .prismText(.heading)
                PrismSegmentedControl(selection: $tab, segments: [PrismSegment("general", title: "General"), PrismSegment("advanced", title: "Advanced")])
                Spacer()
            }
            .padding(.horizontal, 24)
            .frame(height: 60)
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel("Connection").padding(.bottom, 8)
                    PrismGroup {
                        FormRow("Name") { PrismTextField(nil, text: $name, labelWidth: nil) }
                        FormRow("Address") {
                            PrismTextField(nil, text: $address, monospaced: true, labelWidth: nil)
                                .prismForcedInteraction(.focused)
                            PrismTextField(nil, text: $port, monospaced: true, labelWidth: nil)
                                .frame(width: 62)
                        }
                        FormRow("Jump host") {
                            PrismMenuField(accessibilityLabel: "Jump host") {
                                Button {} label: { Text(verbatim: "edge-proxy") }
                            } label: {
                                HStack(spacing: 8) {
                                    HostTile(symbol: .globe, color: .amber, size: 20)
                                    Text(verbatim: "edge-proxy")
                                }
                            }
                        }
                        FormRow("Folder") {
                            PrismMenuField(accessibilityLabel: "Folder") {
                                Button {} label: { Text(verbatim: "Production") }
                            } label: {
                                HStack(spacing: 8) {
                                    FolderBadge(symbol: .rack, color: .coral, size: 18)
                                    Text(verbatim: "Production")
                                }
                            }
                        }
                    }
                    GroupLabel("Login").padding(.top, 22).padding(.bottom, 8)
                    PrismGroup {
                        HStack(spacing: 12) {
                            HostTile(symbol: .person, color: .indigo, size: 32)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: "deploy").font(PrismTextStyle.bodyEmphasis.font)
                                Text(verbatim: "6 hosts \u{00B7} key and password")
                                    .font(PrismTextStyle.caption.font)
                                    .foregroundStyle(PrismColorToken.inkTertiary)
                            }
                            Spacer()
                            Button {} label: { Text(verbatim: "Change") }
                                .buttonStyle(.prism(.secondary, size: .small))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        SecretField(
                            "Ed25519 key",
                            systemImage: "key",
                            value: $key,
                            isRevealed: false,
                            concealedText: "SHA256:9vQx3T1mLk0P2wYc8rAe4Zs7uNfH6bJd",
                            labels: Sample.secretLabels,
                            onToggleReveal: {},
                            onCopy: {}
                        )
                        SecretField(
                            "Password",
                            value: $password,
                            isRevealed: true,
                            footnote: "Shown after Touch ID \u{00B7} hides in 24 s",
                            labels: Sample.secretLabels,
                            onToggleReveal: {},
                            onCopy: {}
                        )
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel("Terminal").padding(.bottom, 8)
                    PrismGroup {
                        FormRow("Font") {
                            PrismMenuField(accessibilityLabel: "Font") {
                                Button {} label: { Text(verbatim: "SF Mono") }
                            } label: {
                                Text(verbatim: "SF Mono")
                            }
                            PrismTextField(nil, text: $fontSize, labelWidth: nil)
                                .frame(width: 64)
                        }
                        FormRow("Palette") {
                            HStack(spacing: 8) {
                                TerminalPaletteSwatch(palette: .night, isSelected: palette == "night", accessibilityLabel: "Prism Night") { palette = "night" }
                                TerminalPaletteSwatch(palette: .day, isSelected: palette == "day", accessibilityLabel: "Prism Day") { palette = "day" }
                            }
                            .padding(.vertical, 4)
                        }
                        KeyValueRow("Follows", value: "Night in dark, Day in light")
                    }
                    GroupLabel("Startup command").padding(.top, 22).padding(.bottom, 8)
                    PrismGroup {
                        HStack(spacing: 12) {
                            PromptGlyph()
                                .stroke(PrismColorToken.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                                .frame(width: 16, height: 16)
                            Text(verbatim: "tmux new -A -s main")
                                .font(.system(size: 12.5, design: .monospaced))
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                    }
                    GroupLabel("AI access").padding(.top, 22).padding(.bottom, 8)
                    PrismGroup {
                        VStack(alignment: .leading, spacing: 10) {
                            PrismSegmentedControl(
                                selection: $aiAccess,
                                segments: [PrismSegment("hidden", title: "Hidden"), PrismSegment("read", title: "Read only"), PrismSegment("ask", title: "Ask to run")],
                                fillsWidth: true
                            )
                            Text(verbatim: "Agents can see this host and propose commands. Every command waits for you, unless you allow it for the session.")
                                .font(.system(size: 12))
                                .lineSpacing(2)
                                .foregroundStyle(PrismColorToken.inkTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 22)
            .frame(maxHeight: .infinity, alignment: .top)
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            HStack(spacing: 10) {
                Button {} label: { Text(verbatim: "Delete host") }
                    .buttonStyle(.prismDestructive)
                Spacer()
                Button {} label: { Text(verbatim: "Cancel") }
                    .buttonStyle(.prismSecondary)
                Button {} label: { Text(verbatim: "Save") }
                    .buttonStyle(.prismPrimary)
            }
            .padding(.horizontal, 24)
            .frame(height: 64)
        }
    }
}
