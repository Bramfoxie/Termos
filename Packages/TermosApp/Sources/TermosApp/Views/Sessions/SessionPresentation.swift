import SwiftUI
import TermosDesign
import TermosSession
import TermosStore

/// How an open session looks in tabs, cards and lists.
@MainActor
enum SessionPresentation {
    /// Which hop of a route with jump hosts failed, or nil for a direct connection.
    static func failedHop(_ progress: ConnectProgress?, localizer l: Localizer) -> String? {
        guard let progress, progress.hops.count > 1 else { return nil }
        let index = min(progress.activeHop ?? 0, progress.hops.count - 1)
        let isTarget = index == progress.hops.count - 1
        let role = l(isTarget ? .sessionConnectingHopTarget : .sessionConnectingHopJump).lowercased(with: l.locale)
        return l(.sessionFailedHop, String(index + 1), String(progress.hops.count), role, progress.hops[index].name)
    }

    static func summary(_ handle: SessionHandle, library: Library) -> HostSummary {
        if let id = handle.hostID, let host = library.host(id) {
            var summary = Presentation.summary(for: host, library: library)
            if let os = handle.session.detectedOS, summary.osName == nil {
                summary.osName = os
                summary.os = Presentation.osGlyph(
                    osReleaseID: handle.session.detectedOSID,
                    idLike: handle.session.detectedOSIDLike,
                    detectedName: os)
            }
            return summary
        }
        let name: String
        let address: String
        switch handle.target {
        case .address(let target):
            name = target.host
            address = target.displayString
        case .host:
            name = handle.session.title
            address = handle.session.title
        }
        return HostSummary(
            id: handle.id.uuidString, name: name, address: address, symbol: .terminal,
            color: Presentation.defaultColor(for: handle.id),
            os: Presentation.osGlyph(
                osReleaseID: handle.session.detectedOSID,
                idLike: handle.session.detectedOSIDLike,
                detectedName: handle.session.detectedOS),
            osName: handle.session.detectedOS)
    }

    /// The time connected and the running command, or the state while not connected.
    /// The time comes first so a long title truncates instead of it.
    static func subtitle(_ handle: SessionHandle, summary: HostSummary, now: Date, localizer l: Localizer) -> String {
        let session = handle.session
        guard session.state == .connected, let since = session.connectedAt else {
            return SessionStatusText(session.state, localizer: l, now: now).text
        }
        let title = handle.terminal.title.trimmingCharacters(in: .whitespaces)
        return l.elapsed(since: since, now: now) + " \u{00B7} " + (title.isEmpty ? summary.address : title)
    }

    static func tab(_ handle: SessionHandle, library: Library, localizer l: Localizer, now: Date) -> TabItem<UUID> {
        let summary = summary(handle, library: library)
        let status = SessionStatusText(handle.session.state, localizer: l, now: now)
        return TabItem(
            id: handle.id,
            title: summary.name,
            symbol: summary.symbol,
            color: summary.color,
            status: status.status,
            statusText: status.tabText,
            statusAccessibilityText: status.text,
            isAgentActive: false)
    }

    /// A small picture of the visible terminal rows for cards and tab previews.
    static func thumbnail(_ handle: SessionHandle) -> Image? {
        let rows = handle.terminal.visibleRows.prefix(14)
        guard rows.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let palette = handle.terminal.appearance.palette.swiftUIColors
        let content = VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Text(verbatim: String(row.prefix(90)))
                    .font(.system(size: 8, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .foregroundStyle(palette.foreground)
        .padding(8)
        .frame(width: 360, height: 150, alignment: .topLeading)
        .background(palette.background)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        return renderer.nsImage.map { Image(nsImage: $0) }
    }
}
