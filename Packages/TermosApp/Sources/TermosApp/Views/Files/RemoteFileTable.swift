import AppKit
import SwiftUI
import TermosDesign
import TermosSession
import TermosSFTP
import UniformTypeIdentifiers

/// What the listing asks of the panel around it.
struct RemoteFileTableActions {
    var open: (RemoteEntry) -> Void
    var rename: (RemoteEntry) -> Void
    var delete: ([RemoteEntry]) -> Void
    var download: ([RemoteEntry]) -> Void
    var newFolder: () -> Void
    var refresh: () -> Void
    var goUp: () -> Void
    /// Local items dropped on the listing, and the folder they go to: a folder row, or nil
    /// for the folder shown.
    var drop: ([URL], SFTPPath?) -> Void
}

/// Text of the listing, in the interface language.
struct RemoteFileTableText: Equatable {
    var name: String
    var size: String
    var modified: String
    var permissions: String
    var open: String
    var rename: String
    var delete: String
    var download: String
    var copyPath: String
    var newFolder: String
    var refresh: String
    var linkTo: String
}

/// The listing of a remote folder in an NSTableView, which draws only the visible rows, so
/// a folder of tens of thousands of entries scrolls without delay. Rows drag out to Finder
/// as file promises and Finder items drop in to upload.
struct RemoteFileTable: NSViewRepresentable {
    let model: RemoteBrowserModel
    let text: RemoteFileTableText
    let locale: Locale
    let appearance: PrismAppearance
    let actions: RemoteFileTableActions

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = RemoteTableView()
        table.coordinator = coordinator
        table.style = .fullWidth
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 0)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.gridStyleMask = []
        table.headerView = NSTableHeaderView()
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title(text)
            tableColumn.width = column.width
            tableColumn.minWidth = column.minWidth
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            table.addTableColumn(tableColumn)
        }
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.menu = coordinator.menu
        coordinator.applyModifiedWidth(locale: locale)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let table = coordinator.table else { return }
        coordinator.applyModifiedWidth(locale: locale)
        if coordinator.appliedText != text {
            coordinator.appliedText = text
            for column in Column.allCases {
                table.tableColumn(withIdentifier: column.identifier)?.title = column.title(text)
            }
            // A title change alone does not redraw a header AppKit already drew.
            table.headerView?.needsDisplay = true
        }
        let descriptor = NSSortDescriptor(key: model.sort.column.rawValue, ascending: model.sort.ascending)
        if table.sortDescriptors.first != descriptor {
            coordinator.applyingSort = true
            table.sortDescriptors = [descriptor]
            coordinator.applyingSort = false
        }
        // The folder glyphs are AppKit images, so SwiftUI does not repaint them.
        let repaints = coordinator.appliedAppearance != appearance
        coordinator.appliedAppearance = appearance
        if coordinator.rows != model.visible {
            let pathChanged = coordinator.shownPath != model.path
            coordinator.rows = model.visible
            coordinator.shownPath = model.path
            table.reloadData()
            if pathChanged { table.scrollRowToVisible(0) }
        } else if repaints {
            table.reloadData()
        }
        coordinator.syncSelection()
    }

    enum Column: String, CaseIterable {
        case name, size, modified, permissions

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

        var width: CGFloat {
            switch self {
            case .name: 160
            case .size: 62
            case .modified: 108
            case .permissions: 74
            }
        }

        var minWidth: CGFloat {
            switch self {
            case .name: 100
            default: 44
            }
        }

        func title(_ text: RemoteFileTableText) -> String {
            switch self {
            case .name: text.name
            case .size: text.size
            case .modified: text.modified
            case .permissions: text.permissions
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSFilePromiseProviderDelegate, NSMenuDelegate {
        var parent: RemoteFileTable?
        weak var table: NSTableView?
        var rows: [RemoteEntry] = []
        var shownPath: SFTPPath?
        var appliedText: RemoteFileTableText?
        var appliedAppearance: PrismAppearance?
        private var modifiedWidthLocale: Locale?
        var applyingSort = false
        private var syncingSelection = false
        let menu = NSMenu()
        private nonisolated let promiseQueue: OperationQueue = {
            let queue = OperationQueue()
            queue.qualityOfService = .userInitiated
            return queue
        }()

        override init() {
            super.init()
            menu.delegate = self
        }

        private var model: RemoteBrowserModel? { parent?.model }

        func applyModifiedWidth(locale: Locale) {
            guard modifiedWidthLocale != locale, let column = table?.tableColumn(withIdentifier: Column.modified.identifier) else { return }
            modifiedWidthLocale = locale
            let width = Self.modifiedWidth(locale: locale)
            column.minWidth = width
            column.width = width
        }

        /// Fits the widest date the column shows in `locale`: the 28th of every month at
        /// 23:58, this year and the year before.
        static func modifiedWidth(locale: Locale, now: Date = .now) -> CGFloat {
            let calendar = Calendar.current
            let year = calendar.component(.year, from: now)
            var widest: CGFloat = 0
            for shownYear in [year, year - 1] {
                for month in 1...12 {
                    guard let date = calendar.date(from: DateComponents(year: shownYear, month: month, day: 28, hour: 23, minute: 58)) else { continue }
                    widest = max(widest, RemoteCellView.textWidth(shortDate(date, locale: locale, now: now), monospaced: true))
                }
            }
            return ceil(widest) + RemoteCellView.horizontalInsets
        }

        func syncSelection() {
            guard let table, let model else { return }
            let wanted = IndexSet(rows.indices.filter { model.selection.contains(rows[$0].path) })
            guard table.selectedRowIndexes != wanted else { return }
            syncingSelection = true
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            syncingSelection = false
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue), rows.indices.contains(row) else { return nil }
            let entry = rows[row]
            let identifier = NSUserInterfaceItemIdentifier("cell." + column.rawValue)
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? RemoteCellView) ?? RemoteCellView(identifier: identifier, showsIcon: column == .name)
            switch column {
            case .name:
                cell.set(
                    text: entry.name, symbol: Self.symbol(for: entry), secondary: false, monospaced: false,
                    appearance: parent?.appearance ?? .light)
                cell.toolTip = entry.kind == .symlink ? (parent.map { $0.text.linkTo } ?? "") : nil
            case .size:
                let size = entry.kind == .file ? entry.size.map { Int64(clamping: $0).formatted(.byteCount(style: .file).locale(parent?.locale ?? .current)) } : nil
                cell.set(text: size ?? "\u{2013}", symbol: nil, secondary: true, monospaced: true, alignment: .right)
            case .modified:
                let date = entry.modified.map { Self.shortDate($0, locale: parent?.locale ?? .current) }
                cell.set(text: date ?? "", symbol: nil, secondary: true, monospaced: true)
                cell.toolTip = entry.modified.map { $0.formatted(Date.FormatStyle(date: .long, time: .standard).locale(parent?.locale ?? .current)) }
            case .permissions:
                cell.set(text: entry.permissionText, symbol: nil, secondary: true, monospaced: true)
            }
            return cell
        }

        /// "Dec 13 08:10" this year, "Dec 13, 2025" before: fits the narrow column.
        static func shortDate(_ date: Date, locale: Locale, now: Date = .now) -> String {
            guard Calendar.current.isDate(date, equalTo: now, toGranularity: .year) else {
                return date.formatted(Date.FormatStyle().month(.abbreviated).day().year().locale(locale))
            }
            let day = date.formatted(Date.FormatStyle().month(.abbreviated).day().locale(locale))
            // Without .twoDigits the minute of 10:00 is "0" in Russian.
            let time = date.formatted(Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(locale))
            return day + " " + time
        }

        static func symbol(for entry: RemoteEntry) -> String {
            switch entry.kind {
            case .directory: "folder.fill"
            case .symlink: entry.linksToDirectory ? "folder.badge.questionmark" : "arrow.up.right.square"
            case .file: "doc"
            case .other: "questionmark.square.dashed"
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncingSelection, let table, let model else { return }
            model.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].path : nil })
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applyingSort, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let column = RemoteSort.Column(rawValue: key) else { return }
            model?.sort = RemoteSort(column: column, ascending: descriptor.ascending)
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard rows.indices.contains(row) else { return }
            parent?.actions.open(rows[row])
        }

        func activateSelection() {
            guard let model, let first = model.selectedEntries.first else { return }
            parent?.actions.open(first)
        }

        func deleteSelection() {
            guard let model, !model.selectedEntries.isEmpty else { return }
            parent?.actions.delete(model.selectedEntries)
        }

        func goUp() { parent?.actions.goUp() }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard rows.indices.contains(row) else { return nil }
            let entry = rows[row]
            guard entry.kind != .other else { return nil }
            let type: UTType = entry.opensAsDirectory ? .folder : (UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data)
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = PromisedEntry(path: entry.path.bytes, name: entry.name)
            return provider
        }

        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            (provider.userInfo as? PromisedEntry)?.name ?? "file"
        }

        nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            promiseQueue
        }

        /// Finder names the destination; the download finishes before Finder shows the item.
        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
            let promised = provider.userInfo as? PromisedEntry
            Task { @MainActor in
                guard let promised, let model = self.model, let entry = self.rows.first(where: { $0.path.bytes == promised.path }) else {
                    completionHandler(CocoaError(.fileNoSuchFile))
                    return
                }
                completionHandler(await model.fulfillPromise(entry, to: url))
            }
        }

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            if info.draggingSource as? NSTableView === tableView { return [] }
            guard !Self.fileURLs(info).isEmpty, model?.path != nil else { return [] }
            if dropOperation == .on, rows.indices.contains(row), rows[row].opensAsDirectory { return .copy }
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let urls = Self.fileURLs(info)
            guard !urls.isEmpty else { return false }
            let folder = (dropOperation == .on && rows.indices.contains(row) && rows[row].opensAsDirectory) ? rows[row].path : nil
            parent?.actions.drop(urls, folder)
            return true
        }

        static func fileURLs(_ info: any NSDraggingInfo) -> [URL] {
            let objects = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            return (objects as? [URL]) ?? []
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let parent, let table else { return }
            let clicked = table.clickedRow
            var targets: [RemoteEntry] = []
            if rows.indices.contains(clicked) {
                let entry = rows[clicked]
                targets = parent.model.selection.contains(entry.path) ? parent.model.selectedEntries : [entry]
            }
            let text = parent.text
            let actions = parent.actions
            if let first = targets.first {
                if targets.count == 1, first.opensAsDirectory {
                    menu.addItem(ClosureMenuItem(text.open) { actions.open(first) })
                }
                menu.addItem(ClosureMenuItem(text.download) { actions.download(targets) })
                menu.addItem(.separator())
                if targets.count == 1 {
                    menu.addItem(ClosureMenuItem(text.rename) { actions.rename(first) })
                }
                menu.addItem(ClosureMenuItem(text.copyPath) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(targets.map(\.path.string).joined(separator: "\n"), forType: .string)
                })
                menu.addItem(.separator())
                menu.addItem(ClosureMenuItem(text.delete) { actions.delete(targets) })
                menu.addItem(.separator())
            }
            menu.addItem(ClosureMenuItem(text.newFolder) { actions.newFolder() })
            menu.addItem(ClosureMenuItem(text.refresh) { actions.refresh() })
        }
    }
}

/// Keyboard handling of the listing: Return opens, Delete asks to delete, Cmd-Up goes up.
final class RemoteTableView: NSTableView {
    weak var coordinator: RemoteFileTable.Coordinator?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 36, 76:
            coordinator?.activateSelection()
        case 51 where modifiers.contains(.command), 117:
            coordinator?.deleteSelection()
        case 126 where modifiers.contains(.command):
            coordinator?.goUp()
        case 125 where modifiers.contains(.command):
            coordinator?.activateSelection()
        default:
            super.keyDown(with: event)
        }
    }
}

final class RemoteCellView: NSTableCellView {
    static let monospacedFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let textFont = NSFont.systemFont(ofSize: 12.5)
    /// The label's 2 point margins plus the text field cell's own padding.
    static let horizontalInsets: CGFloat = 4 + 6

    static func textWidth(_ text: String, monospaced: Bool) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: monospaced ? monospacedFont : textFont]).width
    }

    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    init(identifier: NSUserInterfaceItemIdentifier, showsIcon: Bool) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        label.cell?.usesSingleLineMode = true
        addSubview(label)
        textField = label
        if showsIcon {
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            addSubview(icon)
            imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            ])
        } else {
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2).isActive = true
        }
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func set(
        text: String, symbol: String?, secondary: Bool, monospaced: Bool, alignment: NSTextAlignment = .left,
        appearance: PrismAppearance = .light
    ) {
        label.stringValue = text
        label.alignment = alignment
        label.textColor = secondary ? .secondaryLabelColor : .labelColor
        label.font = monospaced ? Self.monospacedFont : Self.textFont
        if let symbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            if symbol.hasPrefix("folder") {
                let accent = PrismColorToken.accent.rgba(in: appearance)
                icon.contentTintColor = NSColor(
                    srgbRed: accent.red, green: accent.green, blue: accent.blue, alpha: accent.alpha)
            } else {
                icon.contentTintColor = .secondaryLabelColor
            }
        }
    }
}

/// The entry a promise stands for. Finder asks for its name off the main thread.
final class PromisedEntry: NSObject, Sendable {
    let path: Data
    let name: String

    init(path: Data, name: String) {
        self.path = path
        self.name = name
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used from a nib") }

    @objc private func run() { handler() }
}
