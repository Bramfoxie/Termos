import Foundation
import Observation
import TermosSFTP
import TermosSSH

/// One entry of a remote directory listing.
public struct RemoteEntry: Sendable, Identifiable, Hashable {
    public enum Kind: Sendable, Hashable {
        case file
        case directory
        case symlink
        case other
    }

    public var id: SFTPPath { path }
    public var path: SFTPPath
    /// Display name. Names that are not UTF-8 show replacement characters.
    public var name: String
    public var kind: Kind
    /// For a link: whether it points to a directory, when that could be checked.
    public var linksToDirectory: Bool
    public var size: UInt64?
    public var modified: Date?
    /// The permission bits, without the file type.
    public var permissions: UInt32?

    public init(
        path: SFTPPath, name: String, kind: Kind, linksToDirectory: Bool = false, size: UInt64? = nil,
        modified: Date? = nil, permissions: UInt32? = nil
    ) {
        self.path = path
        self.name = name
        self.kind = kind
        self.linksToDirectory = linksToDirectory
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }

    public var isHidden: Bool { name.hasPrefix(".") }
    /// True for a directory and a link to one: opening it navigates.
    public var opensAsDirectory: Bool { kind == .directory || (kind == .symlink && linksToDirectory) }

    /// "rwxr-xr-x" for the permission bits.
    public var permissionText: String {
        guard let permissions else { return "" }
        let symbols: [Character] = ["r", "w", "x"]
        return String((0..<9).map { index in
            permissions & (1 << (8 - index)) != 0 ? symbols[index % 3] : "-"
        })
    }

    init(_ entry: SFTPEntry, in directory: SFTPPath) {
        let attributes = entry.attributes
        path = directory.appending(entry.name)
        name = entry.name.string
        switch attributes.fileType {
        case .directory: kind = .directory
        case .symbolicLink: kind = .symlink
        case .regularFile, nil: kind = .file
        default: kind = .other
        }
        linksToDirectory = false
        size = attributes.isDirectory ? nil : attributes.size
        modified = attributes.modifiedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        permissions = attributes.permissions.map { $0 & 0o7777 }
    }
}

public enum RemoteFileState: Sendable, Equatable {
    case idle
    case connecting(ConnectProgress?)
    case waitingForUser(SessionPrompt)
    case ready
    case failed(TransferFailure)
}

/// File operations on one host for a file browser, over its own sftp subsystem on the
/// pooled connection. The client opens on first use and again after a loss.
@MainActor
@Observable
public final class RemoteFileSession {
    public let target: ConnectTarget
    public private(set) var state: RemoteFileState = .idle
    /// The account's home directory, known after the first connect.
    public private(set) var home: SFTPPath?
    /// Listings longer than this fail with directoryTooLarge.
    @ObservationIgnored public var listingLimit = 500_000

    @ObservationIgnored private let context: SessionContext
    @ObservationIgnored private let user = UUID()
    @ObservationIgnored private var key: RouteKey?
    @ObservationIgnored private var client: SFTPClient?
    @ObservationIgnored private var opening: Task<SFTPClient, any Error>?
    @ObservationIgnored private var closed = false

    init(target: ConnectTarget, context: SessionContext) {
        self.target = target
        self.context = context
    }

    /// Answers the prompt shown in `state`.
    public func answer(_ answer: PromptAnswer) {
        guard case .waitingForUser(let prompt) = state else { return }
        self.answer(answer, to: prompt)
    }

    /// Answers `shown` if the browser still waits for it.
    public func answer(_ answer: PromptAnswer, to shown: SessionPrompt) {
        guard let key, state == .waitingForUser(shown) else { return }
        context.pool.answer(answer, to: shown, key: key)
    }

    /// Connects now, so prompts show before the first listing.
    public func connect() async {
        _ = try? await ensureClient()
    }

    /// Entries of a directory, without "." and "..". Links are checked once so that a
    /// link to a directory can be opened.
    public func list(_ path: SFTPPath) async throws -> [RemoteEntry] {
        let limit = listingLimit
        return try await withClient { client in
            var entries: [RemoteEntry] = []
            var links: [Int] = []
            let reader = client.directoryBatches(at: path)
            var count = 0
            for try await batch in reader {
                for entry in batch {
                    let bytes = entry.name.bytes
                    if bytes == Data([0x2E]) || bytes == Data([0x2E, 0x2E]) || !entry.name.isSingleComponent { continue }
                    count += 1
                    if count > limit { throw SFTPError.directoryTooLarge(path: path.string) }
                    let value = RemoteEntry(entry, in: path)
                    if value.kind == .symlink { links.append(entries.count) }
                    entries.append(value)
                }
            }
            try await withThrowingTaskGroup(of: (Int, Bool).self) { group in
                var running = 0
                for index in links {
                    if running >= 16, let (done, isDirectory) = try await group.next() {
                        entries[done].linksToDirectory = isDirectory
                        running -= 1
                    }
                    let linkPath = entries[index].path
                    running += 1
                    group.addTask {
                        let attributes = try? await client.stat(linkPath)
                        return (index, attributes?.isDirectory ?? false)
                    }
                }
                for try await (done, isDirectory) in group { entries[done].linksToDirectory = isDirectory }
            }
            return entries
        }
    }

    /// The absolute form of a path, resolving "." and links.
    public func resolve(_ path: SFTPPath) async throws -> SFTPPath {
        try await withClient { try await $0.realpath(path) }
    }

    public func info(_ path: SFTPPath) async throws -> SFTPAttributes {
        try await withClient { try await $0.stat(path) }
    }

    public func makeDirectory(_ path: SFTPPath) async throws {
        try await withClient { try await $0.makeDirectory(path) }
    }

    /// Renames without replacing an existing item.
    public func rename(_ path: SFTPPath, to newPath: SFTPPath) async throws {
        try await withClient { client in
            if try await client.exists(newPath) { throw SFTPError.conflict(path: newPath.string) }
            try await client.rename(path, to: newPath)
        }
    }

    /// Removes files, links and directories with everything below them.
    public func remove(_ paths: [SFTPPath]) async throws -> SFTPRemoveSummary {
        try await withClient { client in
            var total = SFTPRemoveSummary()
            for path in paths {
                let summary = try await client.removeTree(path)
                total.removedFiles += summary.removedFiles
                total.removedDirectories += summary.removedDirectories
                total.failedCount += summary.failedCount
                total.failed.append(contentsOf: summary.failed.prefix(SFTPRemoveSummary.retainedFailureLimit - total.failed.count))
            }
            return total
        }
    }

    /// Ends the session and gives up its place on the connection.
    public func close() {
        closed = true
        opening?.cancel()
        opening = nil
        let client = self.client
        self.client = nil
        if let client { Task { await client.close() } }
        if let key { context.pool.release(user: user, key: key) }
        state = .idle
    }

    /// Runs `body` on the client and, when the connection was lost under it, once more
    /// on a new client.
    private func withClient<T: Sendable>(_ body: @Sendable (SFTPClient) async throws -> T) async throws -> T {
        let client = try await ensureClient()
        do {
            return try await body(client)
        } catch let error as SFTPError where error.endsConnection {
            drop(client)
            let fresh = try await ensureClient()
            return try await body(fresh)
        }
    }

    private func drop(_ old: SFTPClient) {
        guard client === old else { return }
        client = nil
        Task { await old.close() }
    }

    private func ensureClient() async throws -> SFTPClient {
        guard !closed else { throw SFTPError.closed }
        if let client { return client }
        if let opening { return try await opening.value }
        let task = Task { try await open() }
        opening = task
        defer { opening = nil }
        do {
            let client = try await task.value
            guard !closed else {
                Task { await client.close() }
                throw SFTPError.closed
            }
            self.client = client
            state = .ready
            return client
        } catch {
            let failure = TransferRunner.failure(error)
            if !closed, !(error is CancellationError) { state = .failed(failure) }
            throw failure
        }
    }

    private func open() async throws -> SFTPClient {
        state = .connecting(nil)
        let route: ConnectionRoute
        do {
            route = try await context.resolver.route(for: target)
        } catch {
            throw TransferFailure.connection(sessionFailure(error))
        }
        // close() released the lease it knew of; an opening that resumes after it takes none.
        guard !closed else { throw CancellationError() }
        if let key, key != route.key { context.pool.release(user: user, key: key) }
        key = route.key
        state = .connecting(ConnectProgress(hops: route.hops))
        let connection: any SSHConnection
        do {
            connection = try await context.pool.acquire(route, user: user) { [weak self] event in
                self?.poolEvent(event)
            }
        } catch {
            throw TransferFailure.connection(sessionFailure(error))
        }
        guard !closed else {
            context.pool.release(user: user, key: route.key)
            throw CancellationError()
        }
        let client: SFTPClient
        do {
            let channel = try await connection.openSubsystem("sftp")
            client = SFTPClient(
                channel: SubsystemSFTPChannel(channel: channel),
                configuration: SFTPClientConfiguration(stallTimeout: .seconds(30)))
            try await client.start()
        } catch {
            if error is CancellationError { throw error }
            if context.pool.connection(for: route.key) != nil { throw TransferFailure.sftpUnavailable }
            throw TransferFailure.sftp(.connectionLost)
        }
        guard !closed else {
            await client.close()
            context.pool.release(user: user, key: route.key)
            throw CancellationError()
        }
        if home == nil { home = try? await client.realpath(".") }
        return client
    }

    private func poolEvent(_ event: PoolEvent) {
        switch event {
        case .progress(let progress, let prompt):
            guard state != .ready else { return }
            state = prompt.map { .waitingForUser($0) } ?? .connecting(progress)
        case .lost:
            if let client { drop(client) }
            if state == .ready { state = .idle }
        }
    }
}

extension TransferEngine {
    /// A file session for a browser. The caller closes it.
    public func fileSession(for target: ConnectTarget) -> RemoteFileSession {
        RemoteFileSession(target: target, context: context)
    }
}
