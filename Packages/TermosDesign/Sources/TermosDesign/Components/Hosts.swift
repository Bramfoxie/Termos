import SwiftUI

/// An OS glyph with its name, such as "Ubuntu 24.04".
public struct OSLabel: View {
    var glyph: OSGlyph
    var text: String
    var lineLimit: Int?

    public init(_ text: String, glyph: OSGlyph, lineLimit: Int? = 1) {
        self.text = text
        self.glyph = glyph
        self.lineLimit = lineLimit
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 5) {
            OSGlyphView(glyph, size: 14)
            Text(verbatim: text)
                .font(.system(size: 12))
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .truncationMode(.middle)
        }
        .foregroundStyle(PrismColorToken.inkSecondary)
        .accessibilityElement(children: .combine)
    }
}

/// Lays out children in columns of fixed widths and weighted shares of the rest.
public struct ColumnsLayout: Layout {
    public enum Column: Sendable {
        case fixed(CGFloat)
        case flexible(CGFloat)
    }

    var columns: [Column]
    var spacing: CGFloat

    public init(_ columns: [Column], spacing: CGFloat = 14) {
        self.columns = columns
        self.spacing = spacing
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        let widths = columnWidths(total: width, count: subviews.count)
        let height = zip(subviews, widths).map { $0.sizeThatFits(ProposedViewSize(width: $1, height: proposal.height)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = columnWidths(total: bounds.width, count: subviews.count)
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths) {
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }

    private func columnWidths(total: CGFloat, count: Int) -> [CGFloat] {
        let used = Array(columns.prefix(count))
        let fixed = used.reduce(CGFloat(0)) { if case .fixed(let w) = $1 { $0 + w } else { $0 } }
        let weights = used.reduce(CGFloat(0)) { if case .flexible(let w) = $1 { $0 + w } else { $0 } }
        let free = max(0, total - fixed - spacing * CGFloat(max(0, used.count - 1)))
        return used.map {
            switch $0 {
            case .fixed(let w): w
            case .flexible(let w): weights > 0 ? free * w / weights : 0
            }
        }
    }
}

struct CardButtonStyle<S: InsettableShape>: ButtonStyle {
    var shape: S

    func makeBody(configuration: Configuration) -> some View {
        CardButtonBody(configuration: configuration, shape: shape)
    }
}

struct CardButtonBody<S: InsettableShape>: View {
    var configuration: ButtonStyleConfiguration
    var shape: S

    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: configuration.isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        configuration.label
            .overlay {
                if flags.isPressed {
                    shape.fill(PrismColorToken.hairline)
                } else if flags.isHovered {
                    shape.fill(PrismColorToken.rimSoft)
                }
            }
            .offset(y: flags.isHovered && !flags.isPressed ? -1 : 0)
            .scaleEffect(flags.isPressed ? 0.985 : 1)
            .prismFocusRing(flags.isFocused, in: shape)
            .contentShape(shape)
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismDisabledAppearance()
            .prismAnimation(PrismMotion.quick, value: flags)
    }
}

/// A host for the live session, pinned and recent views.
public struct HostSummary: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public var symbol: HostSymbol
    public var color: HostColor
    public var os: OSGlyph?
    public var osName: String?

    public init(id: String, name: String, address: String, symbol: HostSymbol, color: HostColor, os: OSGlyph? = nil, osName: String? = nil) {
        self.id = id
        self.name = name
        self.address = address
        self.symbol = symbol
        self.color = color
        self.os = os
        self.osName = osName
    }
}

/// A live session on home: preview on top, host and status below.
public struct LiveSessionCard: View {
    var host: HostSummary
    var subtitle: String
    var status: ConnectionStatus
    var statusText: String
    var thumbnail: Image?
    var action: () -> Void

    public init(host: HostSummary, subtitle: String, status: ConnectionStatus, statusText: String, thumbnail: Image? = nil, action: @escaping () -> Void) {
        self.host = host
        self.subtitle = subtitle
        self.status = status
        self.statusText = statusText
        self.thumbnail = thumbnail
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous)
        Button(action: action) {
            VStack(spacing: 0) {
                SessionPreview(image: thumbnail, color: host.color, dimmed: status != .connected)
                    .frame(height: 104)
                HStack(spacing: 10) {
                    HostTile(symbol: host.symbol, color: host.color, size: 32)
                        .statusRing(status, tileSize: 32, showsFailureBadge: false)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: host.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(PrismColorToken.inkPrimary)
                        Text(verbatim: subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(PrismColorToken.inkSecondary)
                            .truncationMode(.middle)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    StatusLabel(statusText, status: status)
                }
                .padding(EdgeInsets(top: 10, leading: 6, bottom: 4, trailing: 6))
            }
            .padding(6)
            .prismGlass(in: shape)
        }
        .buttonStyle(CardButtonStyle(shape: shape))
        .accessibilityElement(children: .combine)
    }
}

/// A pinned host on home: tile with status ring, name, address and OS.
public struct PinnedHostCard: View {
    var host: HostSummary
    var status: ConnectionStatus
    var statusText: String?
    var lastSeen: String?
    var pinLabel: String?
    var action: () -> Void

    /// `pinLabel` names the pin mark for VoiceOver. Passing nil hides the mark.
    public init(host: HostSummary, status: ConnectionStatus, statusText: String? = nil, lastSeen: String? = nil, pinLabel: String?, action: @escaping () -> Void) {
        self.host = host
        self.status = status
        self.statusText = statusText
        self.lastSeen = lastSeen
        self.pinLabel = pinLabel
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    HostTile(symbol: host.symbol, color: host.color, size: 44)
                        .overlay { StatusRing(status: status, tileSize: 44) }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 6) {
                        if let pinLabel {
                            Image(systemName: "pin")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(PrismColorToken.inkTertiary)
                                .accessibilityLabel(Text(verbatim: pinLabel))
                        }
                        if let statusText {
                            StatusLabel(statusText, status: status, size: .small)
                        }
                    }
                }
                .padding(.bottom, 10)
                Text(verbatim: host.name)
                    .font(.system(size: 15, weight: .semibold))
                    .tracking(-0.15)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                Text(verbatim: host.address)
                    .font(PrismTextStyle.monoSmall.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    if let os = host.os, let osName = host.osName {
                        OSLabel(osName, glyph: os, lineLimit: nil)
                    }
                    if let lastSeen {
                        Text(verbatim: lastSeen)
                            .font(.system(size: 12))
                            .foregroundStyle(PrismColorToken.inkTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 6)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                CornerWash(color: host.color).clipShape(shape)
            }
            .prismGlass(in: shape)
        }
        .buttonStyle(CardButtonStyle(shape: shape))
        .accessibilityElement(children: .combine)
    }
}

/// A host in a list: tile, name, address, the status or the last use of a host without one,
/// and the OS at the trailing end.
public struct HostListRow: View {
    var host: HostSummary
    var status: ConnectionStatus
    var statusText: String?
    var lastSeen: String
    var addressButton: HostAddressButton?
    var action: () -> Void

    public init(
        host: HostSummary, status: ConnectionStatus, statusText: String? = nil, lastSeen: String,
        addressButton: HostAddressButton? = nil, action: @escaping () -> Void
    ) {
        self.host = host
        self.status = status
        self.statusText = statusText
        self.lastSeen = lastSeen
        self.addressButton = addressButton
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            ColumnsLayout([.fixed(28), .flexible(1.3), .fixed(164), .flexible(0.8), .fixed(132)]) {
                HostTile(symbol: host.symbol, color: host.color, size: 28)
                Text(verbatim: host.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: host.address)
                    .font(PrismTextStyle.monoSmall.font)
                    .foregroundStyle(addressButton == nil ? AnyShapeStyle(PrismColorToken.inkSecondary) : AnyShapeStyle(Color.clear))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .anchorPreference(key: AddressCellBounds.self, value: .bounds) { $0 }
                Group {
                    if let statusText {
                        StatusLabel(statusText, status: status)
                    } else {
                        Text(verbatim: lastSeen)
                            .font(.system(size: 12))
                            .foregroundStyle(PrismColorToken.inkTertiary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
                Group {
                    if let os = host.os, let osName = host.osName {
                        OSLabel(osName, glyph: os)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(9)
        }
        .buttonStyle(ListRowButtonStyle())
        .accessibilityElement(children: .combine)
        .overlayPreferenceValue(AddressCellBounds.self) { bounds in
            if let addressButton, let bounds {
                GeometryReader { geometry in
                    let rect = geometry[bounds]
                    addressButton.frame(width: rect.width, alignment: .leading)
                        .offset(x: rect.minX, y: rect.midY - max(rect.height, 28) / 2)
                }
            }
        }
    }
}

private struct AddressCellBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct ListRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ListRowBody(configuration: configuration)
    }
}

struct ListRowBody: View {
    var configuration: ButtonStyleConfiguration
    @State private var isHovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.prismForcedInteraction) private var forced

    var body: some View {
        let flags = InteractionFlags(hovered: isHovering && isEnabled, pressed: configuration.isPressed, focused: isFocused, enabled: isEnabled, forced: forced)
        // The highlight keeps the same gap to the list edge and to the separators, so the
        // first and last rows stay concentric with the list corners.
        let shape = RoundedRectangle(cornerRadius: PrismRadius.listRow, style: .continuous)
        let inset = PrismRadius.listRowInset
        configuration.label
            .background {
                if flags.isPressed {
                    shape.fill(PrismColorToken.hairlineStrong).padding(inset)
                } else if flags.isHovered {
                    shape.fill(PrismColorToken.hairline).padding(inset)
                }
            }
            .overlay {
                // Inside the highlight: the usual ring outside the shape would cover the separators.
                if flags.isFocused {
                    shape.strokeBorder(PrismColorToken.accent, lineWidth: PrismStroke.focus)
                        .padding(inset)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .focusEffectDisabled()
            .prismDisabledAppearance()
    }
}

/// A compact row of a side panel: a tinted symbol square, two lines and a trailing view,
/// as in the forwards summary on home.
public struct SummaryRow<Trailing: View>: View {
    var title: String
    var detail: String
    var systemImage: String
    var color: HostColor
    var detailLineLimit: Int
    var horizontalPadding: CGFloat
    var trailing: Trailing

    public init(
        _ title: String, detail: String, systemImage: String, color: HostColor,
        detailLineLimit: Int = 1, horizontalPadding: CGFloat = 0, @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
        self.color = color
        self.detailLineLimit = detailLineLimit
        self.horizontalPadding = horizontalPadding
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color.rgba.contrastingInk.color)
                .frame(width: PrismControlSize.small.height, height: PrismControlSize.small.height)
                .background(PrismControlSize.small.shape.fill(color.color))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                Text(verbatim: detail)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .lineLimit(detailLineLimit)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, PrismSpacing.s8)
        .accessibilityElement(children: .combine)
    }
}

/// A floating hint next to the terminal cursor, such as the saved sudo password offer.
public struct InlineHintCapsule: View {
    var systemImage: String
    var text: Text
    var tint: HostColor
    var keys: [String]
    var actionTitle: String
    var dismissKey: String
    var onAction: () -> Void

    /// - Parameter text: may mix weights, for example a bold user name.
    public init(systemImage: String, text: Text, tint: HostColor, keys: [String], actionTitle: String, dismissKey: String, onAction: @escaping () -> Void) {
        self.systemImage = systemImage
        self.text = text
        self.tint = tint
        self.keys = keys
        self.actionTitle = actionTitle
        self.dismissKey = dismissKey
        self.onAction = onAction
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PrismColorToken.inkPrimary)
            text
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(PrismColorToken.inkPrimary)
            PrismHairline(.vertical, color: .hairlineStrong).frame(height: 18)
            Button(action: onAction) {
                HStack(spacing: 4) {
                    ForEach(keys, id: \.self) { KeyHint($0) }
                    Text(verbatim: actionTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .padding(.leading, 6)
                }
            }
            .buttonStyle(.plain)
            PrismHairline(.vertical, color: .hairlineStrong).frame(height: 18)
            KeyHint(dismissKey)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 34)
        .prismGlass(in: Capsule(), level: .strong)
        .accessibilityElement(children: .combine)
    }
}

/// The small glass pill at the bottom of the terminal with connection facts.
public struct TerminalStatusPill: View {
    var items: [String]

    public init(items: [String]) {
        self.items = items
    }

    public var body: some View {
        HStack(spacing: 14) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Circle().fill(PrismColorToken.inkTertiary).frame(width: 3, height: 3)
                }
                Text(verbatim: item)
            }
        }
        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
        .foregroundStyle(PrismColorToken.inkSecondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .prismGlass(in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// A selectable sample of a terminal palette.
public struct TerminalPaletteSwatch: View {
    var palette: TerminalPalette
    var isSelected: Bool
    var accessibilityLabel: String
    var action: () -> Void

    public init(palette: TerminalPalette, isSelected: Bool, accessibilityLabel: String, action: @escaping () -> Void) {
        self.palette = palette
        self.isSelected = isSelected
        self.accessibilityLabel = accessibilityLabel
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                Text(AttributedString.colored([("$ ", palette.green), ("ls ", palette.foreground), ("src", palette.blue)]))
                Text(AttributedString.colored([("err ", palette.red), ("warn", palette.yellow)]))
            }
            .font(.system(size: 10.5, design: .monospaced))
            .lineSpacing(2)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(palette.background.color))
            .overlay(shape.strokeBorder(PrismColorToken.controlOutline, lineWidth: 1))
            .overlay {
                if isSelected {
                    shape.inset(by: -2).stroke(PrismColorToken.accent, lineWidth: 2)
                }
            }
        }
        .buttonStyle(CardButtonStyle(shape: shape))
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension AttributedString {
    /// Concatenates runs of text, each in its own color.
    public static func colored(_ runs: [(String, PrismRGBA)]) -> AttributedString {
        runs.reduce(into: AttributedString()) { result, run in
            var part = AttributedString(run.0)
            part.foregroundColor = run.1.color
            result += part
        }
    }
}

/// A small terminal with the host's tab capsule, glow and cursor, as in the host editor.
public struct HostAppearancePreview: View {
    var host: HostSummary
    var lines: [AttributedString]

    @Environment(\.prismAppearance) private var appearance

    /// - Parameter lines: sample terminal lines; the cursor follows the last one.
    public init(host: HostSummary, lines: [AttributedString]) {
        self.host = host
        self.lines = lines
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.preview, style: .continuous)
        ZStack(alignment: .topLeading) {
            shape.fill(PrismColorToken.terminalBackground)
            Canvas { context, size in
                LightBlob(color: host.color.rgba.withAlpha(0.5), center: UnitPoint(x: 0.5, y: -20 / size.height), radiusX: 260, radiusY: 90, fade: 0.75)
                    .draw(in: &context, size: size)
            }
            TabCapsule(
                item: TabItem(id: host.id, title: host.name, symbol: host.symbol, color: host.color, status: .connected, statusAccessibilityText: ""),
                isActive: true,
                compact: true,
                closeLabel: "",
                onSelect: {}
            )
            .padding(.leading, 12)
            .padding(.top, 10)
            .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    HStack(spacing: 4) {
                        Text(line)
                        if index == lines.count - 1 {
                            TerminalCursor(color: host.color, width: 7, height: 13)
                        }
                    }
                }
            }
            .font(.system(size: 10.5, design: .monospaced))
            .lineSpacing(5.5)
            .foregroundStyle(PrismColorToken.terminalForeground)
            .padding(.leading, 14)
            .padding(.top, 54)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(PrismColorToken.hairlineStrong, lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// The block cursor in the host color.
public struct TerminalCursor: View {
    var color: HostColor
    var width: CGFloat
    var height: CGFloat

    public init(color: HostColor, width: CGFloat = 8, height: CGFloat = 17) {
        self.color = color
        self.width = width
        self.height = height
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
            .fill(color.color)
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }
}
