import AppKit
import SwiftUI
import Testing
import TermosDesign

/// One rendering condition: appearance plus a forced interaction state.
struct RenderState: Sendable, CustomTestStringConvertible {
    var scheme: ColorScheme
    var interaction: PrismForcedInteraction?
    var isSelected: Bool
    var isDisabled: Bool
    var increasedContrast: Bool
    var reduceTransparency: Bool

    var testDescription: String {
        let parts = [
            scheme == .dark ? "dark" : "light",
            interaction.map { "\($0)" } ?? (isSelected ? "selected" : isDisabled ? "disabled" : "normal"),
            increasedContrast ? "contrast" : nil,
            reduceTransparency ? "opaque" : nil,
        ]
        return parts.compactMap(\.self).joined(separator: " ")
    }

    static let all: [RenderState] = [ColorScheme.light, .dark].flatMap { scheme in
        let interactions: [PrismForcedInteraction?] = [nil, .hover, .pressed, .focused]
        let base = interactions.map {
            RenderState(scheme: scheme, interaction: $0, isSelected: false, isDisabled: false, increasedContrast: false, reduceTransparency: false)
        }
        return base + [
            RenderState(scheme: scheme, interaction: nil, isSelected: true, isDisabled: false, increasedContrast: false, reduceTransparency: false),
            RenderState(scheme: scheme, interaction: nil, isSelected: false, isDisabled: true, increasedContrast: false, reduceTransparency: false),
            RenderState(scheme: scheme, interaction: nil, isSelected: false, isDisabled: false, increasedContrast: true, reduceTransparency: true),
        ]
    }
}

@MainActor
private func components(selected: Bool) -> [(String, AnyView)] {
    let host = HostSummary(id: "a", name: "api-eu-1", address: "deploy@10.0.4.12", symbol: .bolt, color: .coral, os: .ubuntu, osName: "Ubuntu 24.04")
    let tab = TabItem(id: "a", title: "api-eu-1", symbol: .bolt, color: .coral, status: .connecting, statusText: "Reconnecting", statusAccessibilityText: "Reconnecting", isAgentActive: true)
    let labels = TabStripLabels(newTab: "New", close: "Close", overflow: "All", agent: "Agent")
    let secretLabels = SecretField.Labels(reveal: "Show", hide: "Hide", copy: "Copy")
    var items: [(String, AnyView)] = []
    func add(_ name: String, _ view: some View) { items.append((name, AnyView(view))) }

    for size in [20, 44, 96] as [CGFloat] {
        add("HostTile \(size)", HostTile(symbol: .bolt, color: .coral, size: size, accessibilityLabel: "api"))
    }
    for glyph in OSGlyph.allCases {
        add("HostTile \(glyph)", HostTile(symbol: .os(glyph), color: .slate, size: 44))
    }
    for status in ConnectionStatus.allCases {
        add("StatusRing \(status)", HostTile(symbol: .bolt, color: .teal, size: 44).statusRing(status, tileSize: 44))
        add("StatusLabel \(status)", StatusLabel("Status", status: status))
    }
    add("BrandMark", BrandMark(size: 56))
    add("GlassPanel", GlassPanel { Text(verbatim: "Panel") })
    add("GlassCard", GlassCard(wash: .violet) { Text(verbatim: "Card") })
    add("GlassCapsule", GlassCapsule(tint: .coral) { Text(verbatim: "Capsule") })
    add("GlassSheet", GlassSheet { Text(verbatim: "Sheet").padding() })
    add("AmbientWash", AmbientWash(colors: [.coral, .violet, .teal]).frame(width: 300, height: 200))
    add("HostGlow", HostGlow(color: .coral).frame(width: 300, height: 200))
    add("AgentEdge", Color.clear.frame(width: 200, height: 100).agentEdge(true, cornerRadius: 18))
    add("TabCapsule", TabCapsule(item: tab, isActive: selected, closeLabel: "Close", agentLabel: "Agent", onSelect: {}, onClose: {}))
    add("TabStrip", TabStrip(tabs: [tab], selection: .constant(selected ? "a" : nil), labels: labels, onNewTab: {}, onClose: { _ in }, onMove: { _, _ in }).frame(width: 500))
    add("SidebarRow", SidebarRow("Production", icon: .folder(.rack, .coral), trailing: .count("4"), isSelected: selected) {})
    add("SidebarRow host", SidebarRow("api-eu-1", icon: .host(.bolt, .coral), trailing: .live("Live"), isSelected: selected) {})
    add("SidebarRailButton", SidebarRailButton("Sessions", icon: .symbol("apple.terminal"), badge: .live("2"), isSelected: selected) {})
    add("SidebarRailButton folder", SidebarRailButton("Production", icon: .folder(.rack, .coral), badge: .attention("3"), isSelected: selected) {})
    add("SectionHeader", SectionHeader("Recent", actionTitle: "Show all") {})
    add("PrismSearchField", PrismSearchField(text: .constant("prod"), prompt: "Search", clearLabel: "Clear").frame(width: 240))
    add("QuickConnectField", QuickConnectField(text: .constant(""), prompt: Text(verbatim: "Connect"), accessibilityLabel: "Quick connect", onSubmit: {}).frame(width: 400))
    add("Fields with caller focus", CallerFocusedFields())
    for kind in PrismButtonStyle.Kind.allCases {
        add("Button \(kind)", Button {} label: { Text(verbatim: "Action") }.buttonStyle(.prism(kind)))
    }
    add("PrismIconButton", PrismIconButton(systemImage: "plus", accessibilityLabel: "Add", isActive: selected) {})
    add("PrismSegmentedControl", PrismSegmentedControl(selection: .constant(selected ? 1 : 0), segments: [PrismSegment(0, title: "One"), PrismSegment(1, title: "Two")]))
    add("Top bar controls", HStack {
        PrismSearchField(text: .constant(""), prompt: "Search", clearLabel: "Clear", size: PrismWindowLayout.barControl)
        PrismSegmentedControl(selection: .constant(0), segments: [PrismSegment(0, title: "All"), PrismSegment(1, title: "Local")], size: PrismWindowLayout.barControl)
        ToolbarTextButton("New", systemImage: "plus", size: PrismWindowLayout.barControl) {}
        ToolbarMenuButton(accessibilityLabel: "More", systemImage: "ellipsis", size: PrismWindowLayout.barControl) { Text(verbatim: "Item") }
    }.frame(width: 700))
    add("ToggleRow", ToggleRow("Keep alive", isOn: .constant(selected)))
    add("MenuRow", MenuRow("Connect", systemImage: "bolt", shortcut: "\u{21A9}", isChecked: selected) {})
    add("PrismTextField", PrismTextField("Port", text: .constant("70000"), error: "Out of range").frame(width: 300))
    add("PrismTextField secure", PrismTextField("Password", text: .constant("secret"), error: "Rejected", isSecure: true).frame(width: 300))
    add("SecretField", SecretField("Password", value: .constant("secret"), isRevealed: selected, labels: secretLabels, onToggleReveal: {}, onCopy: {}).frame(width: 360))
    add("ColorSwatchPicker", ColorSwatchPicker(selection: .constant(.coral)) { $0.rawValue })
    add("SymbolPickerGrid", SymbolPickerGrid(selection: .constant(.bolt), tint: .coral) { _ in "Symbol" })
    add("KeyValueRow", KeyValueRow("Host", value: "10.0.4.12", monospaced: true))
    for kind in Banner.Kind.allCases {
        add("Banner \(kind)", Banner(kind, title: "Title", message: "Message", actionTitle: "Act", action: {}, dismissLabel: "Dismiss", onDismiss: {}).frame(width: 500))
    }
    add("EmptyState", EmptyState(title: "No hosts", message: "Add one") { Button {} label: { Text(verbatim: "Add") }.buttonStyle(.prismPrimary) })
    add("PrismProgressBar", PrismProgressBar(value: selected ? nil : 0.4, accessibilityLabel: "Progress").frame(width: 200))
    let states: [TransferRow.State] = [.running, .paused, .failed("Lost"), .finished]
    for (index, state) in states.enumerated() {
        add("TransferRow \(index)", TransferRow(fileName: "a.tar", direction: .download, color: .teal, progress: 0.5, state: state, detail: "1 MB").frame(width: 400))
        add("TransferRow compact \(index)", TransferRow(fileName: "a.tar", direction: .upload, color: .teal, progress: 0.5, state: state, detail: "1 MB", style: .compact).frame(width: 300))
    }
    add("ApprovalCard", ApprovalCard(
        title: "Run", reason: "Because", command: "ls", effects: [.init(systemImage: "lock.open", text: "Root", isWarning: true)],
        labels: .init(reject: "Reject", rejectHint: "Explain", allowForSession: "Session", allowOnce: "Once"),
        deadline: Date(timeIntervalSinceNow: 30), onReject: {}, onAllowForSession: {}, onAllowOnce: {}
    ).frame(width: 700))
    for variant in HostKeyCard.Variant.allCases {
        add("HostKeyCard \(variant)", HostKeyCard(
            variant: variant, title: "Key", message: "Compare",
            fingerprint: .init(caption: "SHA256", value: "abc"),
            trustedFingerprint: variant == .changed ? .init(caption: "Old", value: "def") : nil,
            actions: [.init("Reject", role: .secondary) {}, .init("Accept", role: variant == .changed ? .destructive : .primary) {}]
        ))
    }
    add("LiveSessionCard", LiveSessionCard(host: host, subtitle: "htop", status: .connected, statusText: "Live") {}.frame(width: 300))
    add("PinnedHostCard", PinnedHostCard(host: host, status: .idle, lastSeen: "2 h", pinLabel: "Pinned") {}.frame(width: 220))
    add("PinnedHostCard unpinned", PinnedHostCard(host: host, status: .idle, lastSeen: "2 h", pinLabel: nil) {}.frame(width: 220))
    add("HostListRow", HostListRow(host: host, status: .failed, statusText: "Failed", lastSeen: "Yesterday") {}.frame(width: 800))
    add("HostAppearancePreview", HostAppearancePreview(host: host, lines: [AttributedString("$ ls")]).frame(width: 300))
    return items
}

/// Search and quick connect fields whose focus is owned by the caller.
private struct CallerFocusedFields: View {
    @FocusState private var searchFocused: Bool
    @FocusState private var quickConnectFocused: Bool
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack {
            PrismSearchField(text: .constant(""), prompt: "Search", clearLabel: "Clear", focus: $searchFocused)
                .frame(width: 240)
            QuickConnectField(text: .constant(""), prompt: Text(verbatim: "Connect"), accessibilityLabel: "Quick connect", focus: $quickConnectFocused, onSubmit: {})
                .frame(width: 400)
            PrismTextField("Password", text: .constant(""), isSecure: true, focus: $passwordFocused)
                .frame(width: 300)
        }
    }
}

@MainActor
private func render(_ view: AnyView, in state: RenderState) -> CGImage? {
    let content = view
        .prismForcedInteraction(state.interaction)
        .disabled(state.isDisabled)
        .padding(20)
        .background(PrismColorToken.background)
        .environment(\.colorScheme, state.scheme)
        .environment(\.prismIncreasedContrastOverride, state.increasedContrast)
        .environment(\.prismReduceTransparencyOverride, state.reduceTransparency)
    let renderer = ImageRenderer(content: content)
    renderer.scale = 1
    return renderer.cgImage
}

@Suite("Components")
@MainActor
struct ComponentTests {
    @Test("Every component builds in every state", arguments: RenderState.all)
    func everyComponentRenders(_ state: RenderState) {
        for (name, view) in components(selected: state.isSelected) {
            let image = render(view, in: state)
            #expect(image != nil, "\(name)")
            if let image {
                #expect(image.width > 20 && image.height > 20, "\(name)")
            }
        }
    }

    @Test("Host symbols and component glyphs exist in SF Symbols")
    func symbolNamesResolve() {
        var names = HostSymbol.pickerSet.compactMap { symbol -> String? in
            if case .system(let name) = symbol { return name }
            return nil
        }
        names += ["apple.terminal", "person", "apple.logo", "server.rack", "cylinder.split.1x2", "macmini", "externaldrive",
                  "chart.line.uptrend.xyaxis", "laptopcomputer", "flask", "hammer", "briefcase", "house", "globe", "bolt",
                  "arrow.down", "arrow.up", "checkmark", "chevron.down", "chevron.up.chevron.down", "doc", "doc.on.doc",
                  "exclamationmark.shield", "exclamationmark.triangle.fill", "eye", "eye.slash", "info.circle.fill",
                  "lock", "sparkles", "square.grid.2x2", "xmark", "xmark.circle.fill", "xmark.octagon.fill",
                  "magnifyingglass", "pin", "plus"]
        for name in Set(names) {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }

    @Test func hostGridUsesTheTallestTileForEachRow() throws {
        let grid = HostTileGrid(minimumColumnWidth: 100) {
            Color.red.frame(minHeight: 24)
            Color.green.frame(minHeight: 28)
            Color.blue.frame(minHeight: 40)
        }
        let renderer = ImageRenderer(content: grid)
        renderer.proposedSize = ProposedViewSize(width: 216, height: nil)

        let image = try #require(renderer.cgImage)
        #expect(image.width == 216)
        #expect(image.height == 96)
    }

    @Test("Host tile clamps its size to 20...96")
    func tileClamp() {
        #expect(HostTile.sizeRange == 20...96)
        let small = ImageRenderer(content: HostTile(symbol: .bolt, color: .coral, size: 4))
        small.scale = 1
        let large = ImageRenderer(content: HostTile(symbol: .bolt, color: .coral, size: 400))
        large.scale = 1
        #expect(small.cgImage.map { $0.width >= 20 } ?? false)
        #expect(large.cgImage.map { $0.width <= 140 } ?? false)
    }

#if DEBUG
    @Test func sidebarItemsReportTheFrameOfTheirSelection() {
        final class Frames { var value: [SidebarItemFrame] = [] }
        let frames = Frames()
        let view = NSHostingView(rootView: VStack(spacing: 0) {
            SidebarRow("Home", icon: .symbol("square.grid.2x2"), isSelected: true) {}
            SidebarRailButton("Sessions", icon: .symbol("apple.terminal"), side: PrismWindowLayout.railItem) {}
        }
        .frame(width: 220)
        .onPreferenceChange(SidebarItemFramesKey.self) { value in
            MainActor.assumeIsolated { frames.value = value }
        })
        view.frame = CGRect(x: 0, y: 0, width: 220, height: 200)
        view.layoutSubtreeIfNeeded()
        let row = frames.value.first { $0.title == "Home" }
        let rail = frames.value.first { $0.title == "Sessions" }
        #expect(row?.kind == .row && row?.isSelected == true)
        #expect(row?.frame.size == CGSize(width: 220, height: PrismWindowLayout.sidebarRow))
        #expect(rail?.kind == .railButton && rail?.isSelected == false)
        #expect(rail?.frame.size == CGSize(width: PrismWindowLayout.railItem, height: PrismWindowLayout.sidebarRow))
        #expect(rail?.frame.midX == 110)
    }
#endif

    @Test func aTransferRowWrapsItsDetailAndKeepsItsAction() {
        func size(name: String, detail: String, title: String?) -> CGSize {
            let action = TransferRow.Action(title: title, systemImage: "pause.fill", accessibilityLabel: "Pause") {}
            let row = TransferRow(
                fileName: name, direction: .upload, color: .teal, progress: 0.4, state: .running,
                detail: detail, action: action)
            let view = NSHostingView(rootView: row.frame(width: 372))
            return view.fittingSize
        }
        let short = size(name: "a.bin", detail: "1 MB", title: nil)
        let long = size(
            name: "a.bin",
            detail: "1,23\u{00A0}ГБ\u{00A0}из\u{00A0}4,29\u{00A0}ГБ\u{00A0}\u{00B7} файлов:\u{00A0}12\u{00A0}из\u{00A0}300\u{00A0}\u{00B7} web-1\u{00A0}\u{00B7} 12,3\u{00A0}МБ/с\u{00A0}\u{00B7} осталось\u{00A0}5\u{00A0}мин\u{00A0}12\u{00A0}с",
            title: nil)
        #expect(long.height > short.height + 8)
        #expect(long.width <= 372)

        let named = size(name: String(repeating: "very-long-file-name-", count: 8) + ".bin", detail: "1 MB", title: "Show in Finder")
        #expect(named.width <= 372)
        #expect(named.height == size(name: "a.bin", detail: "1 MB", title: "Show in Finder").height)
    }
}
