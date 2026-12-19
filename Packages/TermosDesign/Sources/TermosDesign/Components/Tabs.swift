import SwiftUI
import UniformTypeIdentifiers

/// One session tab.
public struct TabItem<ID: Hashable & Sendable>: Identifiable {
    public var id: ID
    public var title: String
    public var symbol: HostSymbol
    public var color: HostColor
    public var status: ConnectionStatus
    /// Shown after the status glyph while connecting or failed, such as "Reconnecting 3 s".
    public var statusText: String?
    /// Read by VoiceOver for every status, such as "Connected".
    public var statusAccessibilityText: String
    /// An agent is driving this session.
    public var isAgentActive: Bool
    /// A snapshot of the session; tabs show a neutral placeholder without one.
    public var preview: Image?

    public init(
        id: ID,
        title: String,
        symbol: HostSymbol,
        color: HostColor,
        status: ConnectionStatus,
        statusText: String? = nil,
        statusAccessibilityText: String,
        isAgentActive: Bool = false,
        preview: Image? = nil
    ) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.color = color
        self.status = status
        self.statusText = statusText
        self.statusAccessibilityText = statusAccessibilityText
        self.isAgentActive = isAgentActive
        self.preview = preview
    }
}

/// A session tab: a glass capsule tinted by the host color while active.
public struct TabCapsule<ID: Hashable & Sendable>: View {
    var item: TabItem<ID>
    var isActive: Bool
    var compact: Bool
    var closeLabel: String
    var agentLabel: String?
    var showsPreviewOnHover: Bool
    var onSelect: () -> Void
    var onClose: (() -> Void)?

    @State private var isHovering = false
    @State private var showsPreview = false
    @State private var hoverTask: Task<Void, Never>?
    @Environment(\.prismForcedInteraction) private var forced
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    /// - Parameters:
    ///   - compact: the smaller 28 point capsule used in previews.
    ///   - agentLabel: read by VoiceOver when an agent drives the session.
    public init(
        item: TabItem<ID>,
        isActive: Bool,
        compact: Bool = false,
        closeLabel: String,
        agentLabel: String? = nil,
        showsPreviewOnHover: Bool = false,
        onSelect: @escaping () -> Void,
        onClose: (() -> Void)? = nil
    ) {
        self.item = item
        self.isActive = isActive
        self.compact = compact
        self.closeLabel = closeLabel
        self.agentLabel = agentLabel
        self.showsPreviewOnHover = showsPreviewOnHover
        self.onSelect = onSelect
        self.onClose = onClose
    }

    private var isHovered: Bool { isEnabled && (isHovering || forced == .hover) }

    public var body: some View {
        chrome
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: item.title))
            .accessibilityValue(Text(verbatim: accessibilityValue))
            .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { onSelect() }
            .accessibilityActions {
                if let onClose {
                    Button(action: onClose) { Text(verbatim: closeLabel) }
                }
            }
    }

    private var accessibilityValue: String {
        [item.statusAccessibilityText, item.isAgentActive ? agentLabel : nil]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    private var chrome: some View {
        row
            .padding(.leading, compact ? 5 : 8)
            .padding(.trailing, compact ? 10 : 12)
            .frame(height: compact ? 28 : 36)
            .prismGlass(
                in: Capsule(),
                level: isActive || isHovered ? .strong : .regular,
                tint: isActive ? item.color.rgba : nil,
                interactive: true
            )
            .scaleEffect(forced == .pressed ? 0.97 : 1)
            .prismFocusRing(isFocused || forced == .focused, in: Capsule())
            .contentShape(Capsule())
            .onTapGesture(perform: onSelect)
            .onHover(perform: hover)
            .focusable(!compact, interactions: .activate)
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(.space) { onSelect(); return .handled }
            .onKeyPress(.return) { onSelect(); return .handled }
            .popover(isPresented: $showsPreview, arrowEdge: .bottom) {
                SessionPreview(image: item.preview, color: item.color)
                    .frame(width: 240, height: 150)
                    .padding(8)
            }
            .prismDisabledAppearance()
            .prismAnimation(PrismMotion.quick, value: isHovered)
    }

    private var row: some View {
        HStack(spacing: compact ? 6 : 8) {
            SymbolTile(symbol: item.symbol, color: item.color, size: compact ? 18 : 22)
                .accessibilityHidden(true)
            Text(verbatim: item.title)
                .font(.system(size: compact ? 12 : 13, weight: .semibold))
                .foregroundStyle(isActive || isHovered ? PrismColorToken.inkPrimary : PrismColorToken.inkSecondary)
                .lineLimit(1)
            statusView
            if item.isAgentActive {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PrismColorToken.accent)
            }
            if let onClose, !compact, isActive || isHovered {
                closeButton(onClose)
            }
        }
    }

    private func closeButton(_ action: @escaping () -> Void) -> some View {
        PrismIconButton(
            systemImage: "xmark", accessibilityLabel: closeLabel,
            diameter: PrismControlSize.small.height, action: action
        )
    }

    @ViewBuilder private var statusView: some View {
        switch item.status {
        case .connected:
            Circle()
                .fill(PrismColorToken.statusOkText)
                .frame(width: 7, height: 7)
        case .connecting:
            HStack(spacing: 6) {
                TabSpinner()
                if let text = item.statusText {
                    Text(verbatim: text)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PrismColorToken.statusWarnText)
                }
            }
        case .failed:
            if let text = item.statusText {
                StatusLabel(text, status: .failed, size: .small)
            } else {
                StatusGlyph(status: .failed).foregroundStyle(PrismColorToken.statusBadText)
            }
        case .idle:
            EmptyView()
        }
    }

    private func hover(_ inside: Bool) {
        isHovering = inside
        hoverTask?.cancel()
        guard showsPreviewOnHover else { return }
        if inside {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(700))
                if !Task.isCancelled { showsPreview = true }
            }
        } else {
            showsPreview = false
        }
    }
}

struct TabSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                arc(.zero)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    arc(.degrees(t.truncatingRemainder(dividingBy: 1) * 360))
                }
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    private func arc(_ rotation: Angle) -> some View {
        ZStack {
            Circle().inset(by: 1).stroke(PrismColorToken.statusWarnRing.opacity(0.3), lineWidth: 2)
            Circle().inset(by: 1).trim(from: 0, to: 0.5).stroke(PrismColorToken.statusWarnText, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(rotation - .degrees(90))
        }
    }
}

/// The neutral placeholder or snapshot of a session, used on home cards and tab previews.
public struct SessionPreview: View {
    var image: Image?
    var color: HostColor
    var dimmed: Bool

    public init(image: Image?, color: HostColor, dimmed: Bool = false) {
        self.image = image
        self.color = color
        self.dimmed = dimmed
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
        ZStack(alignment: .topLeading) {
            shape.fill(PrismColorToken.terminalBackground)
            Canvas { context, size in
                LightBlob(
                    color: color.rgba.withAlpha(0.5),
                    center: UnitPoint(x: 0.5, y: 0),
                    radiusX: size.width * 0.62,
                    radiusY: 60,
                    fade: 1
                )
                .draw(in: &context, size: size)
            }
            if let image {
                image
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .opacity(dimmed ? 0.62 : 1)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach([0.72, 0.5, 0.84, 0.38, 0.6], id: \.self) { width in
                        Capsule()
                            .fill(PrismColorToken.terminalDim)
                            .opacity(0.22)
                            .frame(width: 180 * width, height: 5)
                    }
                }
                .padding(14)
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// Text for the parts of a tab strip that have no visible title.
public struct TabStripLabels: Sendable {
    public var home: String
    public var newTab: String
    public var close: String
    public var overflow: String
    public var agent: String

    public init(home: String, newTab: String, close: String, overflow: String, agent: String) {
        self.home = home
        self.newTab = newTab
        self.close = close
        self.overflow = overflow
        self.agent = agent
    }
}

/// The custom tab strip of a session window: an optional home button, the tab capsules, a
/// new tab button, and an overflow menu when the tabs do not fit.
///
/// Reordering is a hook: dragging a tab over another calls `onMove(dragged, target)` and the
/// caller moves the item in its own array.
public struct TabStrip<ID: Hashable & Sendable>: View {
    var tabs: [TabItem<ID>]
    @Binding var selection: ID?
    var labels: TabStripLabels
    var onHome: (() -> Void)?
    var onNewTab: () -> Void
    var onClose: (ID) -> Void
    var onMove: ((ID, ID) -> Void)?

    private struct Overflow: Equatable {
        var leading = false
        var trailing = false
        var hasHiddenTabs: Bool { leading || trailing }
    }

    @State private var overflow = Overflow()
    @State private var dragging: ID?
    @State private var isOverflowHovered = false
    @FocusState private var isOverflowFocused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    public init(
        tabs: [TabItem<ID>],
        selection: Binding<ID?>,
        labels: TabStripLabels,
        onHome: (() -> Void)? = nil,
        onNewTab: @escaping () -> Void,
        onClose: @escaping (ID) -> Void,
        onMove: ((ID, ID) -> Void)? = nil
    ) {
        self.tabs = tabs
        self._selection = selection
        self.labels = labels
        self.onHome = onHome
        self.onNewTab = onNewTab
        self.onClose = onClose
        self.onMove = onMove
    }

    public var body: some View {
        HStack(spacing: 8) {
            if let onHome {
                PrismIconButton(systemImage: "square.grid.2x2", accessibilityLabel: labels.home, diameter: 36, action: onHome)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(tabs) { tab in
                            capsule(tab)
                                .id(tab.id)
                        }
                        PrismIconButton(systemImage: "plus", accessibilityLabel: labels.newTab, diameter: 36, action: onNewTab)
                            .id(Self.newTabID)
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 2)
                }
                .scrollIndicators(.never)
                .mask {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.black.opacity(overflow.leading ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing)
                            .frame(width: PrismSpacing.s24)
                        Rectangle()
                        LinearGradient(colors: [.black, .black.opacity(overflow.trailing ? 0 : 1)], startPoint: .leading, endPoint: .trailing)
                            .frame(width: PrismSpacing.s24)
                    }
                }
                .onScrollGeometryChange(for: Overflow.self) { geometry in
                    Overflow(
                        // The 2 pt content padding holds no tab.
                        leading: geometry.visibleRect.minX > 3,
                        trailing: geometry.visibleRect.maxX < geometry.contentSize.width - 3
                    )
                } action: { _, value in
                    overflow = value
                }
                .onChange(of: selection) { _, id in
                    guard let id else { return }
                    withAnimation(PrismMotion.standard) { reveal(id, proxy) }
                }
                // A strip shown with a selection, or one that starts to overflow, must reveal
                // the active tab as well: onChange(of: selection) does not fire for either.
                .onChange(of: overflow.hasHiddenTabs, initial: true) { _, _ in
                    if let selection { reveal(selection, proxy) }
                }
            }
            .padding(.vertical, -12)
            if overflow.hasHiddenTabs {
                let size = PrismControlSize.large
                let flags = InteractionFlags(
                    hovered: isOverflowHovered, pressed: false, focused: isOverflowFocused,
                    enabled: isEnabled, forced: forced
                )
                Menu {
                    ForEach(tabs) { tab in
                        Button { selection = tab.id } label: { Text(verbatim: tab.title) }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: size.fontSize, weight: .semibold))
                        .foregroundStyle(isEnabled ? PrismColorToken.inkSecondary : .disabledInk)
                        .frame(width: size.height, height: size.height)
                        .controlChrome(size: size, flags: flags)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .focused($isOverflowFocused)
                .focusEffectDisabled()
                .onHover { isOverflowHovered = $0 }
                .accessibilityLabel(Text(verbatim: labels.overflow))
            }
        }
        .frame(height: 36)
    }

    private static var newTabID: String { "new-tab" }

    /// The new tab button follows the last tab, so revealing that tab reveals the button too.
    private func reveal(_ id: ID, _ proxy: ScrollViewProxy) {
        if id == tabs.last?.id {
            proxy.scrollTo(Self.newTabID, anchor: .trailing)
        } else {
            proxy.scrollTo(id)
        }
    }

    @ViewBuilder private func capsule(_ tab: TabItem<ID>) -> some View {
        let base = TabCapsule(
            item: tab,
            isActive: tab.id == selection,
            closeLabel: labels.close,
            agentLabel: labels.agent,
            showsPreviewOnHover: true,
            onSelect: { selection = tab.id },
            onClose: { onClose(tab.id) }
        )
        .opacity(dragging == tab.id ? 0.5 : 1)
        if let onMove {
            base
                .onDrag {
                    dragging = tab.id
                    return NSItemProvider(object: String(describing: tab.id) as NSString)
                }
                .onDrop(of: [UTType.text], delegate: TabDropDelegate(target: tab.id, dragging: $dragging, onMove: onMove))
        } else {
            base
        }
    }
}

struct TabDropDelegate<ID: Hashable & Sendable>: DropDelegate {
    var target: ID
    @Binding var dragging: ID?
    var onMove: (ID, ID) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        onMove(dragging, target)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}
