import AppKit
import Observation
import SwiftUI
import TermosDesign
import TermosSFTP
import TermosTerminal

/// Follows Finder items dragged over a terminal, so the tab can show where they would go.
@MainActor
@Observable
final class TerminalDropTarget: TerminalDropDelegate {
    struct Hover: Equatable {
        var count: Int
        /// True while Option is held, which sends the items to the folder open in Files.
        var usesBrowserFolder: Bool
    }

    /// The remote folder dropped items go to.
    struct Destination: Equatable {
        var path: SFTPPath
        /// True when it is the folder shown in the Files panel.
        var isBrowserFolder: Bool
    }

    private(set) var hover: Hover?
    @ObservationIgnored var accepts: () -> Bool = { true }
    @ObservationIgnored var onDrop: ([URL]) -> Void = { _ in }
    @ObservationIgnored var optionIsHeld: () -> Bool = { NSEvent.modifierFlags.contains(.option) }

    func terminalDragEntered(_ urls: [URL]) -> NSDragOperation {
        track(urls)
    }

    func terminalDragUpdated(_ urls: [URL]) -> NSDragOperation {
        track(urls)
    }

    func terminalDragExited() {
        hover = nil
    }

    func terminalPerformDrop(_ urls: [URL]) -> Bool {
        hover = nil
        guard accepts(), !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }

    /// With Option held the folder shown in Files wins. Otherwise the shell's directory,
    /// which is known only when the shell reports it (OSC 7), then the Files folder, then
    /// the home folder ("." is home to SFTP).
    static func destination(
        usesBrowserFolder: Bool, browserFolder: SFTPPath?, shellDirectory: String?, home: SFTPPath?
    ) -> Destination {
        if usesBrowserFolder, let browserFolder { return Destination(path: browserFolder, isBrowserFolder: true) }
        if let shellDirectory { return Destination(path: SFTPPath(shellDirectory), isBrowserFolder: false) }
        if let browserFolder { return Destination(path: browserFolder, isBrowserFolder: true) }
        return Destination(path: home ?? ".", isBrowserFolder: false)
    }

    private func track(_ urls: [URL]) -> NSDragOperation {
        guard accepts(), !urls.isEmpty else {
            hover = nil
            return []
        }
        let next = Hover(count: urls.count, usesBrowserFolder: optionIsHeld())
        if hover != next { hover = next }
        return .copy
    }
}

/// Drawn over a terminal while files hover: the host color around the edge and a card that
/// names the host and the folder the files go to.
struct TerminalDropOverlay: View {
    let hover: TerminalDropTarget.Hover
    let summary: HostSummary
    let directory: String
    let isBrowserFolder: Bool
    let canUseBrowserFolder: Bool
    @Environment(\.localizer) private var l

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous)
                .fill(summary.color.wash(0.10))
                .overlay {
                    RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous)
                        .strokeBorder(summary.color.color, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                }
                .padding(10)
            HStack(spacing: 16) {
                HostTile(symbol: .system("arrow.up"), color: summary.color, size: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: l(.terminalDropTitle, hover.count, summary.name))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    HStack(spacing: 6) {
                        Image(systemName: "folder").foregroundStyle(PrismColorToken.inkTertiary)
                        Text(verbatim: directory)
                            .font(PrismTextStyle.monoCaption.font)
                            .foregroundStyle(PrismColorToken.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                        Text(verbatim: "\u{00B7} " + (isBrowserFolder ? l(.terminalDropBrowserFolder) : l(.terminalDropCurrentFolder)))
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                            .lineLimit(1)
                    }
                }
                if canUseBrowserFolder {
                    Spacer(minLength: 12)
                    Rectangle().fill(PrismColorToken.hairline).frame(width: 0.5, height: 40)
                    Text(verbatim: l(.filesDropOptionHint))
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .frame(width: 130, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .frame(maxWidth: 560)
            .fixedSize(horizontal: true, vertical: false)
            .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
            .accessibilityElement(children: .combine)
        }
        .allowsHitTesting(false)
    }
}
