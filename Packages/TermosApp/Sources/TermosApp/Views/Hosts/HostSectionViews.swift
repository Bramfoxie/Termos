import CoreTransferable
import SwiftUI
import TermosDesign
import TermosStore

/// A section heading being dragged. It travels as plain text like `LibraryItemReference`, so one
/// text drop target in the host list takes both, and other drop targets reject it.
struct SectionReference: Transferable, Hashable, Sendable {
    static let prefix = "termos-section:"

    let id: UUID

    var payload: String { Self.prefix + id.uuidString }

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.payload)
    }
}

/// What a text drop on the host list carries: a host or a section heading.
enum HostListDrop: Equatable {
    case host(UUID)
    case section(UUID)

    init?(_ text: String) {
        if text.hasPrefix(SectionReference.prefix) {
            guard let id = UUID(uuidString: String(text.dropFirst(SectionReference.prefix.count))) else { return nil }
            self = .section(id)
        } else if case .host(let id) = LibraryItemReference(payload: text) {
            self = .host(id)
        } else {
            return nil
        }
    }
}

/// The heading of a section in a folder: collapse chevron, title, host count and a menu. The
/// title is edited in place after a double-click or Rename. Hosts dropped on it move into the
/// section; a heading dropped on it moves before it.
struct SectionHeading: View {
    let group: HostsViewModel.HostGroup
    let section: FolderSectionSnapshot
    let folderID: UUID
    @Bindable var model: HostsViewModel
    let window: WindowModel
    @State private var draft = ""
    @State private var isTargeted = false
    @FocusState private var fieldFocused: Bool
    @Environment(\.localizer) private var l

    private var actions: LibraryActions { window.actions }
    private var isRenaming: Bool { model.renamingSection == section.id }
    private var order: [UUID] { model.sections.map(\.id) }

    var body: some View {
        HStack(spacing: PrismSpacing.s8) {
            Button { toggle() } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .rotationEffect(.degrees(group.isCollapsed ? 0 : 90))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(PrismColorToken.inkSecondary)
            .disabled(model.isSearching)
            .accessibilityLabel(Text(verbatim: group.isCollapsed ? l(.sectionExpand) : l(.sectionCollapse)))
            .help(Text(verbatim: group.isCollapsed ? l(.sectionExpand) : l(.sectionCollapse)))

            if isRenaming {
                titleField
            } else {
                title
            }
            Text(verbatim: "\(group.count)")
                .font(PrismTextStyle.caption.font.monospacedDigit())
                .foregroundStyle(PrismColorToken.inkTertiary)
                .accessibilityHidden(true)
            Spacer(minLength: PrismSpacing.s8)
            Menu { menuItems } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(PrismColorToken.inkSecondary)
                .accessibilityLabel(Text(verbatim: l(.sectionActions)))
                .help(Text(verbatim: l(.sectionActions)))
        }
        .padding(PrismSpacing.s4)
        .background {
            RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
                .fill(isTargeted ? AnyShapeStyle(PrismColorToken.accentSoft) : AnyShapeStyle(Color.clear))
        }
        .padding(.horizontal, -PrismSpacing.s4)
        .contentShape(Rectangle())
        .contextMenu { menuItems }
        .draggable(SectionReference(id: section.id)) { dragPreview }
        .dropDestination(for: String.self) { items, _ in
            drop(items)
        } isTargeted: { isTargeted = $0 }
    }

    private var title: some View {
        Text(verbatim: section.title)
            .prismText(.sectionHead)
            .foregroundStyle(PrismColorToken.inkPrimary)
            .lineLimit(1)
            .truncationMode(.tail)
            .onTapGesture(count: 2) { startRenaming() }
            .accessibilityLabel(Text(verbatim: "\(section.title), \(l(.hostsCount, group.count))"))
            .accessibilityValue(Text(verbatim: group.isCollapsed ? l(.sectionCollapsed) : l(.sectionExpanded)))
            .accessibilityAddTraits(.isHeader)
            .accessibilityAction(named: Text(verbatim: group.isCollapsed ? l(.sectionExpand) : l(.sectionCollapse))) { toggle() }
            .accessibilityAction(named: Text(verbatim: l(.sectionRename))) { startRenaming() }
            .accessibilityAction(named: Text(verbatim: l(.commonMoveUp))) { step(-1) }
            .accessibilityAction(named: Text(verbatim: l(.commonMoveDown))) { step(1) }
            .accessibilityAction(named: Text(verbatim: l(.sectionDelete))) { delete() }
    }

    private var titleField: some View {
        TextField(text: $draft, prompt: Text(verbatim: l(.sectionTitle))) {
            Text(verbatim: l(.sectionTitle))
        }
        .textFieldStyle(.plain)
        .prismText(.sectionHead)
        .foregroundStyle(PrismColorToken.inkPrimary)
        .padding(.horizontal, 6)
        .frame(height: 26)
        .frame(maxWidth: 320)
        .background {
            RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
                .fill(PrismColorToken.field)
            RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous)
                .strokeBorder(PrismColorToken.accent, lineWidth: 1.5)
        }
        .focused($fieldFocused)
        .onAppear {
            draft = section.title
            fieldFocused = true
        }
        .onSubmit { finish() }
        .onExitCommand { model.renamingSection = nil }
        .onChange(of: fieldFocused) { _, focused in
            if !focused && isRenaming { finish() }
        }
    }

    @ViewBuilder private var menuItems: some View {
        Button { toggle() } label: {
            Text(verbatim: group.isCollapsed ? l(.sectionExpand) : l(.sectionCollapse))
        }
        .disabled(model.isSearching)
        Button { startRenaming() } label: { Text(verbatim: l(.sectionRename)) }
        Divider()
        Button { step(-1) } label: { Text(verbatim: l(.commonMoveUp)) }
            .disabled(order.first == section.id)
        Button { step(1) } label: { Text(verbatim: l(.commonMoveDown)) }
            .disabled(order.last == section.id)
        Divider()
        Button(role: .destructive) { delete() } label: { Text(verbatim: l(.sectionDelete)) }
    }

    private var dragPreview: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.grid.1x2")
                .foregroundStyle(PrismColorToken.accent)
            Text(verbatim: section.title).font(PrismTextStyle.bodyEmphasis.font)
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .prismGlass(in: Capsule(), level: .strong)
    }

    private func toggle() {
        guard !model.isSearching else { return }
        let collapsed = !section.isCollapsed
        Task { await actions.setSectionCollapsed(collapsed, section: section.id) }
    }

    private func startRenaming() {
        draft = section.title
        model.renamingSection = section.id
    }

    private func finish() {
        let title = draft
        Task { await model.finishRenaming(section.id, title: title, actions: actions) }
    }

    private func step(_ offset: Int) {
        Task { await actions.stepSection(section.id, by: offset, in: folderID) }
    }

    private func delete() {
        Task { await actions.deleteSection(section.id) }
    }

    private func drop(_ items: [String]) -> Bool {
        var accepted = false
        for item in items.compactMap(HostListDrop.init) {
            switch item {
            case .host(let id):
                guard let host = window.environment.library.host(id), host.folderID == folderID else { continue }
                accepted = true
                Task { await actions.moveHost(id, toSection: section.id) }
            case .section(let id):
                guard id != section.id, order.contains(id) else { continue }
                accepted = true
                Task { await actions.moveSection(id, before: section.id, in: folderID) }
            }
        }
        return accepted
    }
}

/// The dashed place of an empty, expanded section, which also takes dropped hosts.
struct EmptySectionDropArea: View {
    let section: FolderSectionSnapshot
    let folderID: UUID
    let window: WindowModel
    @State private var isTargeted = false
    @Environment(\.localizer) private var l

    var body: some View {
        Text(verbatim: l(.sectionEmpty))
            .font(PrismTextStyle.caption.font)
            .foregroundStyle(PrismColorToken.inkTertiary)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background {
                RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
                    .fill(isTargeted ? AnyShapeStyle(PrismColorToken.accentSoft) : AnyShapeStyle(Color.clear))
                RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
                    .strokeBorder(PrismColorToken.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            }
            .dropDestination(for: String.self) { items, _ in
                var accepted = false
                for case .host(let id) in items.compactMap(HostListDrop.init) {
                    guard window.environment.library.host(id)?.folderID == folderID else { continue }
                    accepted = true
                    Task { await window.actions.moveHost(id, toSection: section.id) }
                }
                return accepted
            } isTargeted: { isTargeted = $0 }
    }
}

/// Adds a section at the end of the folder and opens its title for editing.
struct NewSectionButton: View {
    let model: HostsViewModel
    let window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        Button {
            Task { await model.newSection(title: l(.sectionNew), actions: window.actions) }
        } label: {
            Label { Text(verbatim: l(.sectionNew)) } icon: { Image(systemName: "plus") }
        }
        .buttonStyle(.prismLink)
    }
}
