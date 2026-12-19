import AppKit
import Foundation
import Observation
import TermosDesign
import TermosSession
import TermosSFTP
import UserNotifications

/// Tells the user about a transfer that settled while the app was in the background.
@MainActor
public protocol TransferNotifier: AnyObject {
    /// Asks for permission the first time; later calls do nothing.
    func prepare()
    var appIsActive: Bool { get }
    func post(id: UUID, title: String, body: String)
}

/// Posts through the Notification Center. Needs an app bundle.
@MainActor
public final class SystemTransferNotifier: TransferNotifier {
    private var prepared = false

    public init() {}

    public func prepare() {
        guard !prepared else { return }
        prepared = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public var appIsActive: Bool { NSApp?.isActive ?? true }

    public func post(id: UUID, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = "transfers"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
    }
}

/// For tests, previews and isolated runs.
@MainActor
public final class SilentTransferNotifier: TransferNotifier {
    public private(set) var prepareCount = 0
    public private(set) var posted: [(title: String, body: String)] = []
    public var appIsActive = true

    public init() {}

    public func prepare() { prepareCount += 1 }

    public func post(id: UUID, title: String, body: String) {
        posted.append((title, body))
    }
}

/// Items of one host in the transfers list.
struct TransferGroup: Identifiable {
    var id: String
    var summary: HostSummary
    var items: [TransferItem]
}

/// The transfers of the app: what the UI starts, groups and shows, on the engine of the
/// shared SSH connections.
@MainActor
@Observable
public final class TransferCenter {
    public let engine: TransferEngine
    @ObservationIgnored private let library: Library
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let notifier: any TransferNotifier
    @ObservationIgnored private let reveal: ([URL]) -> Void

    init(
        engine: TransferEngine, library: Library, settings: AppSettings, notifier: any TransferNotifier,
        reveal: @escaping ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    ) {
        self.engine = engine
        self.library = library
        self.settings = settings
        self.notifier = notifier
        self.reveal = reveal
        engine.onItemSettled = { [weak self] item in self?.settled(item) }
    }

    /// Counts settled items, so views can react to the latest one.
    public private(set) var settledCount = 0
    @ObservationIgnored public private(set) var lastSettled: TransferItem?

    public var items: [TransferItem] { engine.items }
    public var activeCount: Int { engine.activeCount }
    public var hasFinished: Bool { engine.items.contains { $0.state.isSettled && !Self.isFailed($0.state) } }

    @discardableResult
    func upload(_ urls: [URL], to directory: SFTPPath, on target: SessionTarget) -> [TransferItem] {
        guard !urls.isEmpty else { return [] }
        notifier.prepare()
        return engine.upload(urls, to: directory, on: target.connectTarget)
    }

    @discardableResult
    func download(_ sources: [RemoteSource], from target: SessionTarget, to directory: URL) -> [TransferItem] {
        guard !sources.isEmpty else { return [] }
        notifier.prepare()
        return engine.download(sources, from: target.connectTarget, to: directory)
    }

    /// A download to a path the user named in a save panel.
    @discardableResult
    func download(_ source: RemoteSource, from target: SessionTarget, toFile url: URL) -> TransferItem {
        notifier.prepare()
        return engine.download(source, from: target.connectTarget, toFile: url, policy: .ask)
    }

    /// Writes a file promise to exactly `url`. Returns nil once the file is there, or an error
    /// when the path already holds data, or the download fails, is cancelled, stays paused past
    /// `pauseGrace`, or ended at another path.
    func fulfillPromise(
        _ source: RemoteSource, from target: SessionTarget, to url: URL, pauseGrace: Duration = .seconds(10)
    ) async -> (any Error)? {
        // Finder passes a free name, but no receiver has to.
        guard !Self.holdsData(url) else { return CocoaError(.fileWriteFileExists) }
        notifier.prepare()
        let item = engine.download(source, from: target.connectTarget, toFile: url, policy: .overwrite)
        return await Self.promiseOutcome(item, promised: url, pauseGrace: pauseGrace)
    }

    /// An empty file is not data: a receiver may create one to hold the name.
    private static func holdsData(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attributes[.type] as? FileAttributeType != .typeRegular || attributes[.size] as? Int != 0
    }

    static func promiseOutcome(
        _ item: TransferItem, promised url: URL, pauseGrace: Duration, poll: Duration = .milliseconds(100)
    ) async -> (any Error)? {
        let clock = ContinuousClock()
        var pausedSince: ContinuousClock.Instant?
        while !item.state.isSettled {
            if item.state == .paused {
                let since = pausedSince ?? clock.now
                pausedSince = since
                if clock.now - since >= pauseGrace { return CocoaError(.userCancelled) }
            } else {
                pausedSince = nil
            }
            do {
                try await Task.sleep(for: poll)
            } catch {
                return CocoaError(.userCancelled)
            }
        }
        switch item.state {
        case .finished where item.revealURL.standardizedFileURL.path == url.standardizedFileURL.path:
            return nil
        case .cancelled:
            return CocoaError(.userCancelled)
        default:
            return CocoaError(.fileWriteUnknown)
        }
    }

    func showInFinder(_ item: TransferItem) {
        let url = item.revealURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            reveal([url.deletingLastPathComponent()])
            return
        }
        reveal([url])
    }

    /// Items that wait for an answer: a conflict or a connection prompt.
    var attention: [TransferItem] {
        engine.items.filter {
            switch $0.state {
            case .conflict, .waitingForUser: true
            default: false
            }
        }
    }

    /// Items by host in the order hosts first appear; inside a host, active items first.
    var groups: [TransferGroup] {
        var order: [String] = []
        var byKey: [String: [TransferItem]] = [:]
        for item in engine.items {
            let key = Self.key(item.target)
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(item)
        }
        return order.compactMap { key in
            guard let items = byKey[key], let first = items.first else { return nil }
            let sorted = items.enumerated().sorted { lhs, rhs in
                let left = Self.rank(lhs.element.state), right = Self.rank(rhs.element.state)
                return left == right ? lhs.offset > rhs.offset : left < right
            }.map(\.element)
            return TransferGroup(id: key, summary: summary(for: first.target), items: sorted)
        }
    }

    func summary(for target: ConnectTarget) -> HostSummary {
        switch target {
        case .host(let id):
            if let host = library.host(id) { return Presentation.summary(for: host, library: library) }
            return HostSummary(id: id.uuidString, name: "", address: "", symbol: Presentation.defaultHostSymbol, color: Presentation.defaultColor(for: id))
        case .address(let host, let port, let user):
            let address = Presentation.address(host: host, port: port, user: user ?? "")
            return HostSummary(id: address, name: host, address: address, symbol: .terminal, color: .blue)
        }
    }

    static func key(_ target: ConnectTarget) -> String {
        switch target {
        case .host(let id): id.uuidString
        case .address(let host, let port, let user): "\(user ?? "")@\(host):\(port)"
        }
    }

    static func rank(_ state: TransferState) -> Int {
        switch state {
        case .conflict, .waitingForUser: 0
        case .connecting, .preparing, .running, .reconnecting: 1
        case .queued: 2
        case .paused: 3
        case .failed: 4
        case .finished, .cancelled: 5
        }
    }

    static func isFailed(_ state: TransferState) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// The file browser of a tab, made on first use.
    func browser(for handle: SessionHandle) -> RemoteBrowserModel {
        if let files = handle.files { return files }
        let files = RemoteBrowserModel(target: handle.target, center: self)
        handle.files = files
        return files
    }

    private func settled(_ item: TransferItem) {
        lastSettled = item
        settledCount += 1
        // Agent transfers are reported to the agent and kept in its activity log.
        guard item.requester == nil, !notifier.appIsActive else { return }
        let l = settings.localizer
        let host = summary(for: item.target).name
        switch item.state {
        case .finished:
            let title = item.direction == .upload ? l(.transferNoticeUploaded, item.destinationName) : l(.transferNoticeDownloaded, item.destinationName)
            notifier.post(id: item.id, title: title, body: host)
        case .failed(let failure):
            notifier.post(id: item.id, title: l(.transferNoticeFailed, item.destinationName), body: host + ": " + l.message(for: failure))
        default:
            break
        }
    }
}
