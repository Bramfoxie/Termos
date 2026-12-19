import SwiftUI
import TermosDesign
import TermosStore

/// The context menu of a host wherever it appears.
struct HostContextMenu: View {
    let host: HostSnapshot
    @Bindable var window: WindowModel
    /// The hosts of the current list in manual order; nil hides Move Up and Move Down.
    var reorderScope: [UUID]?
    @Environment(\.localizer) private var l

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        Button { window.actions.connect(.host(host.id)) } label: { Text(verbatim: l(.hostConnect)) }
        Button { window.editHost(host.id) } label: { Text(verbatim: l(.hostEdit)) }
        Button {
            Task { await window.actions.duplicateHost(host, label: l(.hostCopyName, host.label)) }
        } label: { Text(verbatim: l(.hostDuplicate)) }
        let pinned = host.isPinned
        Button { Task { await window.actions.setPinned(!pinned, host: host.id) } } label: {
            Text(verbatim: pinned ? l(.hostUnpin) : l(.hostPin))
        }
        Menu {
            Button { Task { await window.actions.moveHost(host.id, toFolder: nil) } } label: {
                Text(verbatim: l(.hostNoFolder))
            }
            .disabled(host.folderID == nil)
            Divider()
            ForEach(environment.library.hostFolders) { folder in
                Button { Task { await window.actions.moveHost(host.id, toFolder: folder.id) } } label: {
                    Text(verbatim: folder.name)
                }
                .disabled(host.folderID == folder.id)
            }
        } label: { Text(verbatim: l(.hostMoveToFolder)) }
        if let sections = environment.library.folder(host.folderID)?.sections, !sections.isEmpty {
            Menu {
                Button { Task { await window.actions.moveHost(host.id, toSection: nil) } } label: {
                    Text(verbatim: l(.hostNoSection))
                }
                .disabled(host.sectionID == nil)
                Divider()
                ForEach(sections) { section in
                    Button { Task { await window.actions.moveHost(host.id, toSection: section.id) } } label: {
                        Text(verbatim: section.title)
                    }
                    .disabled(host.sectionID == section.id)
                }
            } label: { Text(verbatim: l(.hostMoveToSection)) }
        }
        Button { window.newRoute(toHost: host.id) } label: { Text(verbatim: l(.hostAddRoute)) }
        if let scope = reorderScope {
            Divider()
            Button { Task { await window.actions.stepHost(host.id, by: -1, visible: scope) } } label: { Text(verbatim: l(.commonMoveUp)) }
                .disabled(scope.first == host.id)
            Button { Task { await window.actions.stepHost(host.id, by: 1, visible: scope) } } label: { Text(verbatim: l(.commonMoveDown)) }
                .disabled(scope.last == host.id)
        }
        Divider()
        Button(role: .destructive) { window.pendingDeletion = .host(host) } label: { Text(verbatim: l(.hostDelete)) }
    }
}

/// A host as a card: the pinned card of the mockup, also used by the grid layout.
struct HostCard: View {
    let host: HostSnapshot
    @Bindable var window: WindowModel
    var reorderScope: [UUID]?
    /// True in a folder shown by section: hosts of other sections dropped here join this one.
    var takesSectionDrops = false
    var now: Date
    @Environment(\.localizer) private var l

    var body: some View {
        let environment = window.environment
        let summary = host.listSummary(library: environment.library)
        let status = HostStatus(host: host.id, environment: environment, localizer: l)
        PinnedHostCard(
            host: summary,
            status: status.status,
            statusText: status.status == .idle ? nil : status.text,
            lastSeen: Presentation.lastSeen(host.lastConnectedAt, now: now, localizer: l) ?? l(.hostNotConnectedYet),
            pinLabel: host.isPinned ? l(.hostPinned) : nil,
            action: { window.actions.connect(.host(host.id)) }
        )
        .hostInteractions(host: host, window: window, reorderScope: reorderScope, takesSectionDrops: takesSectionDrops)
        .accessibilityHint(Text(verbatim: l(.hostConnectHint)))
    }
}

/// A host as a list row.
struct HostRow: View {
    let host: HostSnapshot
    @Bindable var window: WindowModel
    var reorderScope: [UUID]?
    /// True in a folder shown by section: hosts of other sections dropped here join this one.
    var takesSectionDrops = false
    var now: Date
    @Environment(\.localizer) private var l

    var body: some View {
        let environment = window.environment
        let summary = host.listSummary(library: environment.library)
        let status = HostStatus(host: host.id, environment: environment, localizer: l)
        HostListRow(
            host: summary,
            status: status.status,
            statusText: status.status == .idle ? nil : status.text,
            lastSeen: Presentation.lastSeen(host.lastConnectedAt, now: now, localizer: l) ?? "",
            addressButton: hostAddressButton(host, localizer: l, pasteboard: environment.pasteboard),
            action: { window.actions.connect(.host(host.id)) }
        )
        .hostInteractions(host: host, window: window, reorderScope: reorderScope, takesSectionDrops: takesSectionDrops)
        .accessibilityHint(Text(verbatim: l(.hostConnectHint)))
    }
}

extension HostSnapshot {
    var listAddress: String {
        Presentation.address(host: hostname, port: port, user: "")
    }

    @MainActor
    func listSummary(library: Library) -> HostSummary {
        var summary = Presentation.summary(for: self, library: library)
        summary.address = listAddress
        summary.os = OSGlyph(detectedName: detectedOS)
        return summary
    }
}

@MainActor
func hostAddressButton(_ host: HostSnapshot, localizer: Localizer, pasteboard: any Pasteboard) -> HostAddressButton {
    let address = host.listAddress
    return HostAddressButton(
        address: address, copyLabel: localizer(.hostCopyAddress, address), copiedLabel: localizer(.hostAddressCopied)
    ) {
        pasteboard.write(address)
    }
}

extension View {
    /// Context menu, drag source and drop target for reordering, plus accessibility actions.
    func hostInteractions(
        host: HostSnapshot, window: WindowModel, reorderScope: [UUID]?, takesSectionDrops: Bool = false
    ) -> some View {
        modifier(HostInteractions(host: host, window: window, reorderScope: reorderScope, takesSectionDrops: takesSectionDrops))
    }
}

private struct HostInteractions: ViewModifier {
    let host: HostSnapshot
    let window: WindowModel
    let reorderScope: [UUID]?
    let takesSectionDrops: Bool
    @State private var isTargeted = false
    @Environment(\.localizer) private var l

    private var acceptsDrops: Bool { reorderScope != nil || takesSectionDrops }

    /// Reorders a host of this list before this one, or moves a host of another section of the
    /// same folder into this host's section, before it when the list is in manual order.
    private func drop(_ items: [String]) -> Bool {
        var moved = false
        for case .host(let id) in items.compactMap(HostListDrop.init) where id != host.id {
            if let scope = reorderScope, scope.contains(id) {
                moved = true
                Task { await window.actions.moveHost(id, before: host.id, visible: scope) }
            } else if takesSectionDrops, let dragged = window.environment.library.host(id),
                      dragged.folderID == host.folderID, dragged.sectionID != host.sectionID {
                moved = true
                let target = reorderScope == nil ? nil : host.id
                Task { await window.actions.moveHost(id, toSection: host.sectionID, before: target) }
            }
        }
        return moved
    }

    func body(content: Content) -> some View {
        content
            .contextMenu { HostContextMenu(host: host, window: window, reorderScope: reorderScope) }
            .draggable(LibraryItemReference.host(host.id)) {
                HostDragPreview(host: host, window: window)
            }
            .dropDestination(for: String.self) { items, _ in
                drop(items)
            } isTargeted: { isTargeted = $0 && acceptsDrops }
            .overlay(alignment: .leading) {
                if isTargeted {
                    Capsule().fill(PrismColorToken.accent).frame(width: 3).padding(.vertical, 6).offset(x: -8)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityAction(named: Text(verbatim: l(.hostEdit))) { window.editHost(host.id) }
            .accessibilityAction(named: Text(verbatim: l(.hostDuplicate))) {
                Task { await window.actions.duplicateHost(host, label: l(.hostCopyName, host.label)) }
            }
            .accessibilityAction(named: Text(verbatim: l(.hostDelete))) { window.pendingDeletion = .host(host) }
    }
}

private struct HostDragPreview: View {
    let host: HostSnapshot
    let window: WindowModel

    var body: some View {
        let summary = Presentation.summary(for: host, library: window.environment.library)
        HStack(spacing: 8) {
            HostTile(symbol: summary.symbol, color: summary.color, size: 24)
            Text(verbatim: host.label).font(PrismTextStyle.bodyEmphasis.font)
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .prismGlass(in: Capsule(), level: .strong)
    }
}
