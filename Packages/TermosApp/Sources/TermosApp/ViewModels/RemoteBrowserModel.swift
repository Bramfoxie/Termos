import Foundation
import Observation
import TermosSession
import TermosSFTP

/// The order of a remote listing. Folders always come before files.
public struct RemoteSort: Equatable, Sendable {
    public enum Column: String, Sendable { case name, size, modified, permissions }
    public var column: Column = .name
    public var ascending = true

    public init(column: Column = .name, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }

    func sorted(_ entries: [RemoteEntry]) -> [RemoteEntry] {
        entries.sorted { lhs, rhs in
            if lhs.opensAsDirectory != rhs.opensAsDirectory { return lhs.opensAsDirectory }
            let order: ComparisonResult
            switch column {
            case .name: order = lhs.name.localizedStandardCompare(rhs.name)
            case .size: order = Self.compare(lhs.size ?? 0, rhs.size ?? 0)
            case .modified: order = Self.compare(lhs.modified ?? .distantPast, rhs.modified ?? .distantPast)
            case .permissions: order = Self.compare(lhs.permissions ?? 0, rhs.permissions ?? 0)
            }
            if order == .orderedSame { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }
}

/// The file browser of one terminal tab: the folder shown, its entries, and the actions on them.
@MainActor
@Observable
public final class RemoteBrowserModel {
    public enum Failure: Equatable {
        case transfer(TransferFailure)
        case sftp(SFTPError)
    }

    public let target: SessionTarget
    public let files: RemoteFileSession
    public private(set) var path: SFTPPath?
    public private(set) var entries: [RemoteEntry] = []
    /// Entries after the hidden filter and the sort, as the table shows them.
    public private(set) var visible: [RemoteEntry] = []
    public private(set) var isLoading = false
    public var failure: Failure?
    public var showsHidden = false { didSet { if showsHidden != oldValue { refilter() } } }
    public var sort = RemoteSort() { didSet { if sort != oldValue { refilter() } } }
    public var selection: Set<SFTPPath> = []
    /// Entries waiting for the user to confirm their deletion.
    public var pendingDeletion: [RemoteEntry]?

    @ObservationIgnored private let center: TransferCenter
    @ObservationIgnored private var history: [SFTPPath] = []
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var isOpening = false

    init(target: SessionTarget, center: TransferCenter) {
        self.target = target
        self.center = center
        files = center.engine.fileSession(for: target.connectTarget)
    }

    public var canGoBack: Bool { !history.isEmpty }
    public var canGoUp: Bool { path.map { $0.string != "/" } ?? false }

    public var selectedEntries: [RemoteEntry] { visible.filter { selection.contains($0.path) } }

    /// Connects and shows `start`, or the home folder. Does nothing while a folder is shown
    /// or an open is under way; after a failed open it tries again.
    public func open(at start: String? = nil) async {
        guard path == nil, !isOpening else { return }
        isOpening = true
        defer { isOpening = false }
        failure = nil
        isLoading = true
        await files.connect()
        if case .failed(let failure) = files.state {
            isLoading = false
            self.failure = .transfer(failure)
            return
        }
        let target = start.map { SFTPPath($0) } ?? files.home ?? "/"
        await load(target, remember: false)
    }

    public func navigate(to path: SFTPPath) async {
        await load(path, remember: true)
    }

    public func open(_ entry: RemoteEntry) async {
        guard entry.opensAsDirectory else { return }
        await navigate(to: entry.path)
    }

    public func goBack() async {
        guard let previous = history.popLast() else { return }
        await load(previous, remember: false)
    }

    public func goUp() async {
        guard let path, canGoUp else { return }
        await navigate(to: path.parent)
    }

    public func refresh() async {
        guard let path else { return }
        await load(path, remember: false, keepSelection: true)
    }

    /// Opens a typed path; "~" is the home folder. On a Windows host `C:\Users` and
    /// backslashes are accepted.
    public func go(to text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let target = Self.typedPath(text, home: files.home, current: path)
        do {
            let resolved = try await files.resolve(SFTPPath(target))
            await navigate(to: resolved)
        } catch {
            show(error)
        }
    }

    /// The SFTP path for typed `text`. OpenSSH for Windows names a drive `/C:` over SFTP, so a
    /// home folder of that form marks a Windows host, where `C:\x` means `/C:/x`.
    static func typedPath(_ text: String, home: SFTPPath?, current: SFTPPath?) -> String {
        var text = text
        if let home, isWindowsDrivePath(home.string) {
            text = text.replacingOccurrences(of: "\\", with: "/")
            if isWindowsDrivePath("/" + text) { text = "/" + text }
        }
        if text == "~" || text.hasPrefix("~/"), let home { return home.string + text.dropFirst() }
        if !text.hasPrefix("/"), let current { return current.appending(text).string }
        return text
    }

    /// True for `/C:` and paths below it.
    static func isWindowsDrivePath(_ path: String) -> Bool {
        let scalars = Array(path.unicodeScalars.prefix(4))
        guard scalars.count >= 3, scalars[0] == "/", scalars[1].isASCII, scalars[1].properties.isAlphabetic,
              scalars[2] == ":" else { return false }
        return scalars.count == 3 || scalars[3] == "/"
    }

    public func makeFolder(named name: String) async -> Bool {
        guard let path, let child = Self.child(named: name, in: path) else { return false }
        do {
            try await files.makeDirectory(child)
            await refresh()
            selection = [child]
            return true
        } catch {
            show(error)
            return false
        }
    }

    public func rename(_ entry: RemoteEntry, to name: String) async -> Bool {
        guard name != entry.name, let child = Self.child(named: name, in: entry.path.parent) else { return name == entry.name }
        do {
            try await files.rename(entry.path, to: child)
            await refresh()
            selection = [child]
            return true
        } catch {
            show(error)
            return false
        }
    }

    /// Takes the entries before returning, because an alert clears `pendingDeletion` right after
    /// its button action.
    @discardableResult
    public func confirmDeletion() -> Task<Void, Never>? {
        guard let entries = pendingDeletion else { return nil }
        pendingDeletion = nil
        return Task { await delete(entries) }
    }

    private func delete(_ entries: [RemoteEntry]) async {
        do {
            let summary = try await files.remove(entries.map(\.path))
            if summary.failedCount > 0, case .failed(let error)? = summary.failed.first?.result {
                failure = .sftp(error)
            }
        } catch {
            show(error)
        }
        selection.subtract(entries.map(\.path))
        await refresh()
    }

    /// Uploads local files and folders into `directory`, or into the folder shown.
    @discardableResult
    public func upload(_ urls: [URL], into directory: SFTPPath? = nil) -> Bool {
        guard let destination = directory ?? path, !urls.isEmpty else { return false }
        center.upload(urls, to: destination, on: target)
        return true
    }

    public func download(_ entries: [RemoteEntry], to directory: URL) {
        center.download(entries.map(Self.source), from: target, to: directory)
    }

    @discardableResult
    public func download(_ entry: RemoteEntry, toFile url: URL) -> TransferItem {
        center.download(Self.source(entry), from: target, toFile: url)
    }

    /// See `TransferCenter.fulfillPromise`.
    func fulfillPromise(_ entry: RemoteEntry, to url: URL) async -> (any Error)? {
        await center.fulfillPromise(Self.source(entry), from: target, to: url)
    }

    public func close() {
        files.close()
    }

    /// Refreshes the folder when a transfer into it finished.
    func transferSettled(_ item: TransferItem) {
        guard item.direction == .upload, item.target == target.connectTarget, item.remotePath == path else { return }
        Task { await refresh() }
    }

    static func source(_ entry: RemoteEntry) -> RemoteSource {
        RemoteSource(path: entry.path, isDirectory: entry.opensAsDirectory, size: entry.kind == .file ? entry.size : nil)
    }

    /// A single path component, or nil for an empty name or one with a slash.
    static func child(named name: String, in directory: SFTPPath) -> SFTPPath? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/"), !trimmed.contains("\0") else { return nil }
        return directory.appending(trimmed)
    }

    private func load(_ target: SFTPPath, remember: Bool, keepSelection: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let listing = try await files.list(target)
            guard generation == loadGeneration else { return }
            if remember, let path, path != target { history.append(path) }
            path = target
            entries = listing
            failure = nil
            if !keepSelection { selection = [] } else { selection.formIntersection(listing.map(\.path)) }
            refilter()
        } catch {
            guard generation == loadGeneration else { return }
            show(error)
        }
    }

    private func refilter() {
        let shown = showsHidden ? entries : entries.filter { !$0.isHidden }
        visible = sort.sorted(shown)
    }

    private func show(_ error: any Error) {
        if let error = error as? SFTPError {
            failure = .sftp(error)
        } else if let error = error as? TransferFailure {
            failure = .transfer(error)
        } else if case .failed(let failure) = files.state {
            self.failure = .transfer(failure)
        } else {
            failure = .sftp(.closed)
        }
    }
}
