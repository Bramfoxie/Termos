import Foundation

public struct SFTPClientConfiguration: Sendable {
    /// Longest time a request may wait for its reply after it was written,
    /// and a channel write may take to finish. The connection then fails
    /// with timedOut. A server that is slower than this to answer a deep
    /// pipeline needs a larger value. Nil disables the check.
    public let stallTimeout: Duration?
    /// Requests that may wait for a reply at the same time. Further callers
    /// wait their turn.
    public let maximumOutstandingRequests: Int

    public init(stallTimeout: Duration? = .seconds(60), maximumOutstandingRequests: Int = 256) {
        self.stallTimeout = stallTimeout
        self.maximumOutstandingRequests = max(1, maximumOutstandingRequests)
    }
}

/// SFTP version 3 client (draft-ietf-secsh-filexfer-02) over an abstract byte
/// channel. Replies are matched to requests by id, so any number of requests
/// can be in flight; cancelling one request leaves the others running.
/// A request that was cancelled before its packet was written is dropped. One
/// that was cancelled after that may still run on the server: a request that
/// changes the server, such as remove, rename or mkdir, then fails with
/// SFTPError.cancelledAfterSend instead of CancellationError. A cancelled
/// request keeps its place against maximumOutstandingRequests until its
/// packet has left the queue, and a cancelled open until the server has
/// answered and the handle has been closed.
/// Channel writes are serialized by the client. A failure of the connection
/// fails every pending request with the same error and closes the channel.
///
/// Transfers can run in parallel on one client. All requests share the limit
/// set by SFTPClientConfiguration.maximumOutstandingRequests.
///
/// Call close() when done. A client that is dropped ends the connection in the
/// background.
public actor SFTPClient {
    public private(set) var serverVersion: UInt32 = 0
    public private(set) var serverExtensions: [String: String] = [:]

    private enum Phase {
        case idle
        case starting
        case running
        case failed(SFTPError)
        case closed
    }

    private let connection: SFTPConnection
    private var phase = Phase.idle
    private struct StartWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private var startWaiters: [StartWaiter] = []
    private var nextWaiterID: UInt64 = 0
    struct LimitsWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<SFTPLimits?, Error>
    }

    enum LimitsState {
        case unknown
        case looking([LimitsWaiter])
        case known(SFTPLimits?)
    }

    var limitsState = LimitsState.unknown
    var limitsWaiterCounter: UInt64 = 0
    nonisolated let resumeRegistry = ResumeRegistry()

    public init(channel: SFTPChannel, configuration: SFTPClientConfiguration = SFTPClientConfiguration()) {
        connection = SFTPConnection(
            channel: channel,
            maximumOutstandingRequests: configuration.maximumOutstandingRequests,
            stallTimeout: configuration.stallTimeout
        )
    }

    deinit {
        connection.abandon()
    }

    /// Exchanges SSH_FXP_INIT and SSH_FXP_VERSION and starts the background
    /// tasks. Concurrent and repeated calls wait for the first one and return
    /// its outcome. After a failure the client is unusable and the channel is
    /// closed, and a client whose connection has ended throws the error that
    /// ended it.
    public func start() async throws {
        switch phase {
        case .running:
            if let error = connection.pending.terminalError {
                throw error
            }
            return
        case .failed(let error):
            throw error
        case .closed:
            throw SFTPError.closed
        case .starting:
            try await waitForStart()
            return
        case .idle:
            break
        }
        phase = .starting
        do {
            try await handshake()
            if case .closed = phase {
                throw SFTPError.closed
            }
            if let error = connection.pending.terminalError {
                throw error
            }
            phase = .running
            let waiters = startWaiters
            startWaiters = []
            for waiter in waiters {
                waiter.continuation.resume()
            }
        } catch {
            let failure = connection.pending.terminalError
                ?? (error as? SFTPError) ?? .connectionLost
            if case .closed = phase {
            } else {
                phase = .failed(failure)
            }
            await connection.fail(failure)
            let waiters = startWaiters
            startWaiters = []
            for waiter in waiters {
                waiter.continuation.resume(throwing: failure)
            }
            throw (error is CancellationError) ? error : failure
        }
    }

    private func waitForStart() async throws {
        nextWaiterID += 1
        let id = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    startWaiters.append(StartWaiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelStartWaiter(id) }
        }
    }

    private func cancelStartWaiter(_ id: UInt64) {
        guard let index = startWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        startWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    public func close() async {
        phase = .closed
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters {
            waiter.continuation.resume(throwing: SFTPError.closed)
        }
        await connection.fail(.closed)
    }

    private func handshake() async throws {
        connection.setHandshaking(true)
        connection.startWatchdog()
        do {
            try await connection.channel.write(SFTPProtocol.initializePacket())
        } catch {
            throw SFTPError.connectionLost
        }
        let (version, extensions) = try await readVersion()
        if let error = connection.pending.terminalError {
            throw error
        }
        guard version >= SFTPProtocol.version else {
            throw SFTPError.unsupportedServerVersion(version)
        }
        serverVersion = version
        serverExtensions = extensions
        connection.pending.markRunning()
        connection.setHandshaking(false)
        connection.startWriter()
        connection.startPump()
    }

    private func readVersion() async throws -> (UInt32, [String: String]) {
        var parser = SFTPPacketParser()
        while true {
            let chunk: Data?
            do {
                chunk = try await connection.channel.read()
            } catch let error as CancellationError {
                throw error
            } catch {
                throw connection.pending.terminalError ?? .connectionLost
            }
            guard let chunk else {
                throw SFTPError.connectionLost
            }
            connection.touch()
            parser.append(chunk)
            if let packet = try parser.nextPacket() {
                guard packet.type == SFTPPacketType.version.rawValue else {
                    throw SFTPError.unexpectedResponse
                }
                return try SFTPProtocol.parseVersion(packet.payload)
            }
        }
    }

    public func realpath(_ path: some SFTPPathConvertible) async throws -> SFTPPath {
        let entries = try requireName(try await exchange(type: .realpath) { $0.writePath(path.sftpPath) })
        guard let first = entries.first else {
            throw SFTPError.badMessage
        }
        return first.name
    }

    public func stat(_ path: some SFTPPathConvertible) async throws -> SFTPAttributes {
        try requireAttributes(try await exchange(type: .stat) { $0.writePath(path.sftpPath) })
    }

    public func lstat(_ path: some SFTPPathConvertible) async throws -> SFTPAttributes {
        try requireAttributes(try await exchange(type: .lstat) { $0.writePath(path.sftpPath) })
    }

    public func fstat(_ handle: SFTPHandle) async throws -> SFTPAttributes {
        try requireAttributes(try await exchange(type: .fstat) { $0.writeHandle(handle) })
    }

    public func setStat(_ path: some SFTPPathConvertible, attributes: SFTPAttributes) async throws {
        try checked(
            try await exchange(type: .setstat) { writer in
                writer.writePath(path.sftpPath)
                writer.writeAttributes(attributes)
            }
        )
    }

    public func setStat(_ handle: SFTPHandle, attributes: SFTPAttributes) async throws {
        try checked(
            try await exchange(type: .fsetstat) { writer in
                writer.writeHandle(handle)
                writer.writeAttributes(attributes)
            }
        )
    }

    public func open(
        _ path: some SFTPPathConvertible,
        flags: SFTPOpenFlags,
        attributes: SFTPAttributes = SFTPAttributes()
    ) async throws -> SFTPHandle {
        let mutating = !flags.intersection([.write, .append, .create, .truncate]).isEmpty
        let response = try await exchange(type: .open, returnsHandle: true, changesTheServer: mutating) { writer in
            writer.writePath(path.sftpPath)
            writer.writeUInt32(flags.rawValue)
            writer.writeAttributes(attributes)
        }
        return try requireHandle(response)
    }

    /// Closes a handle even when the calling task is cancelled, so cleanup
    /// code can call it without a shield.
    public func closeHandle(_ handle: SFTPHandle) async throws {
        try checked(
            try await exchange(type: .close, cancellable: false) { $0.writeHandle(handle) }
        )
    }

    /// Opens a file, runs body and closes the handle on every path.
    public func withFile<T: Sendable>(
        _ path: some SFTPPathConvertible,
        flags: SFTPOpenFlags,
        attributes: SFTPAttributes = SFTPAttributes(),
        body: (SFTPHandle) async throws -> T
    ) async throws -> T {
        let handle = try await open(path, flags: flags, attributes: attributes)
        let result: T
        do {
            result = try await body(handle)
        } catch {
            await closeQuietly(handle)
            throw error
        }
        try await closeHandle(handle)
        return result
    }

    /// Reads up to length bytes. An empty result means end of file.
    public func read(_ handle: SFTPHandle, offset: UInt64, length: Int) async throws -> Data {
        let response = try await exchange(type: .read) { writer in
            writer.writeHandle(handle)
            writer.writeUInt64(offset)
            writer.writeUInt32(UInt32(clamping: length))
        }
        switch response {
        case .data(_, let bytes):
            return bytes
        case .status(_, let code, let message):
            if code == .endOfFile {
                return Data()
            }
            if code == .ok {
                throw SFTPError.unexpectedResponse
            }
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    /// Writes at most 255 KiB per call, the largest request servers accept
    /// with room for the header.
    public func write(_ handle: SFTPHandle, offset: UInt64, data: Data) async throws {
        guard data.count <= SFTPProtocol.maximumWriteLength else {
            throw SFTPError.requestTooLarge(length: data.count)
        }
        try checked(
            try await exchange(type: .write) { writer in
                writer.writeHandle(handle)
                writer.writeUInt64(offset)
                writer.writeBytes(data)
            }
        )
    }

    /// Creates a directory. The permissions, when given, are subject to the
    /// server's umask.
    public func makeDirectory(_ path: some SFTPPathConvertible, permissions: UInt32? = nil) async throws {
        try checked(
            try await exchange(type: .mkdir) { writer in
                writer.writePath(path.sftpPath)
                writer.writeAttributes(SFTPAttributes(permissions: permissions.map { $0 & 0o7777 }))
            }
        )
    }

    public func removeDirectory(_ path: some SFTPPathConvertible) async throws {
        try checked(try await exchange(type: .rmdir) { $0.writePath(path.sftpPath) })
    }

    public func remove(_ path: some SFTPPathConvertible) async throws {
        try checked(try await exchange(type: .remove) { $0.writePath(path.sftpPath) })
    }

    /// Uses posix-rename@openssh.com when the server offers it.
    public func rename(_ path: some SFTPPathConvertible, to newPath: some SFTPPathConvertible) async throws {
        if serverExtensions.keys.contains("posix-rename@openssh.com") {
            try checked(
                try await exchange(type: .extended) { writer in
                    writer.writeString("posix-rename@openssh.com")
                    writer.writePath(path.sftpPath)
                    writer.writePath(newPath.sftpPath)
                }
            )
            return
        }
        try checked(
            try await exchange(type: .rename) { writer in
                writer.writePath(path.sftpPath)
                writer.writePath(newPath.sftpPath)
            }
        )
    }

    public func readlink(_ path: some SFTPPathConvertible) async throws -> SFTPPath {
        let entries = try requireName(try await exchange(type: .readlink) { $0.writePath(path.sftpPath) })
        guard let first = entries.first else {
            throw SFTPError.badMessage
        }
        return first.name
    }

    /// Creates a link at path that points to target. The request carries the
    /// target first, as OpenSSH servers expect. Servers that follow the draft
    /// order create the link the wrong way round.
    public func symlink(at path: some SFTPPathConvertible, to target: some SFTPPathConvertible) async throws {
        // Wire order is target first, then the link, matching OpenSSH.
        try checked(
            try await exchange(type: .symlink) { writer in
                writer.writePath(target.sftpPath)
                writer.writePath(path.sftpPath)
            }
        )
    }

    public func statVFS(at path: some SFTPPathConvertible) async throws -> SFTPStatVFS {
        guard serverExtensions.keys.contains("statvfs@openssh.com") else {
            throw SFTPError.unsupportedExtension("statvfs@openssh.com")
        }
        let response = try await exchange(type: .extended, changesTheServer: false) { writer in
            writer.writeString("statvfs@openssh.com")
            writer.writePath(path.sftpPath)
        }
        return try SFTPProtocol.decodeStatVFS(requireExtendedReply(response))
    }

    public func fsync(_ handle: SFTPHandle) async throws {
        guard serverExtensions.keys.contains("fsync@openssh.com") else {
            throw SFTPError.unsupportedExtension("fsync@openssh.com")
        }
        try checked(
            try await exchange(type: .extended) { writer in
                writer.writeString("fsync@openssh.com")
                writer.writeHandle(handle)
            }
        )
    }

    func openDirectory(_ path: some SFTPPathConvertible) async throws -> SFTPHandle {
        try requireHandle(
            try await exchange(type: .opendir, returnsHandle: true) { $0.writePath(path.sftpPath) }
        )
    }

    /// Reads one directory batch. Returns nil at end of directory.
    func readDirectory(_ handle: SFTPHandle) async throws -> [SFTPEntry]? {
        let response = try await exchange(type: .readdir) { $0.writeHandle(handle) }
        switch response {
        case .name(_, let entries):
            return entries
        case .status(_, let code, let message):
            if code == .endOfFile {
                return nil
            }
            if code == .ok {
                throw SFTPError.unexpectedResponse
            }
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    /// Closes a handle on a cleanup path. Never throws and runs to completion
    /// when the calling task is cancelled.
    func closeQuietly(_ handle: SFTPHandle) async {
        _ = try? await exchange(type: .close, cancellable: false) { $0.writeHandle(handle) }
    }

    /// Packets waiting for the writer and callers waiting for a permit.
    nonisolated var transportBacklog: (queued: Int, outstanding: Int, waiting: Int) {
        (connection.pending.queuedCount, connection.pending.count, connection.limiter.waiterCount)
    }

    /// Replies are matched by id, so concurrent exchanges never wait for each
    /// other. With cancellable false the call ignores cancellation of the
    /// calling task and ends with the reply or a failure of the connection.
    /// With returnsHandle a cancelled caller does not leak the handle: when
    /// the reply arrives later, the client closes the handle it carries.
    nonisolated func exchange(
        type: SFTPPacketType,
        cancellable: Bool = true,
        returnsHandle: Bool = false,
        removesLateFile: SFTPPath? = nil,
        changesTheServer: Bool? = nil,
        fill: (inout SFTPWriter) -> Void
    ) async throws -> SFTPResponse {
        try await Self.exchange(
            on: connection, type: type, cancellable: cancellable, returnsHandle: returnsHandle,
            removesLateFile: removesLateFile,
            changesTheServer: changesTheServer ?? type.changesTheServer, fill: fill
        )
    }

    /// Opens a file that this call must create. A handle in the reply proves
    /// that it did, so if the caller is cancelled first, the late handle is
    /// closed and the new file is removed again.
    func openNewFile(
        _ path: SFTPPath, flags: SFTPOpenFlags, attributes: SFTPAttributes
    ) async throws -> SFTPHandle {
        precondition(flags.contains(.create) && flags.contains(.exclusive))
        let response = try await exchange(
            type: .open, returnsHandle: true, removesLateFile: path, changesTheServer: true
        ) { writer in
            writer.writePath(path)
            writer.writeUInt32(flags.rawValue)
            writer.writeAttributes(attributes)
        }
        return try requireHandle(response)
    }

    nonisolated private static func lateHandleCloser(
        on connection: SFTPConnection, removing path: SFTPPath?
    ) -> @Sendable (SFTPHandle) async -> Void {
        { handle in
            _ = try? await exchange(
                on: connection, type: .close, cancellable: false, returnsHandle: false,
                removesLateFile: nil, changesTheServer: false, usesHeldPermit: true
            ) { $0.writeHandle(handle) }
            if let path {
                _ = try? await exchange(
                    on: connection, type: .remove, cancellable: false, returnsHandle: false,
                    removesLateFile: nil, changesTheServer: true, usesHeldPermit: true
                ) { $0.writePath(path) }
            }
        }
    }

    nonisolated private static func exchange(
        on connection: SFTPConnection,
        type: SFTPPacketType,
        cancellable: Bool,
        returnsHandle: Bool,
        removesLateFile: SFTPPath?,
        changesTheServer: Bool,
        usesHeldPermit: Bool = false,
        fill: (inout SFTPWriter) -> Void
    ) async throws -> SFTPResponse {
        let limiter = connection.limiter
        let release: (@Sendable () -> Void)?
        if usesHeldPermit {
            release = nil
        } else if cancellable {
            try Task.checkCancellation()
            try await limiter.acquire()
            release = { limiter.release() }
        } else {
            await limiter.acquireIgnoringCancellation()
            release = { limiter.release() }
        }
        let pending = connection.pending
        let claim: (id: UInt32, slot: ExchangeSlot)
        do {
            claim = try pending.claim(
                mutating: changesTheServer,
                onLateHandle: returnsHandle ? lateHandleCloser(on: connection, removing: removesLateFile) : nil,
                release: release
            )
        } catch {
            release?()
            throw error
        }
        let packet: Data
        do {
            packet = try SFTPProtocol.requestPacket(type: type, id: claim.id, fill: fill)
        } catch {
            pending.abandon(id: claim.id)
            throw error
        }
        let send: @Sendable () async throws -> SFTPResponse = {
            try await withCheckedThrowingContinuation { continuation in
                claim.slot.setWaiter(continuation)
                pending.enqueue(id: claim.id, slot: claim.slot, packet: packet)
            }
        }
        guard cancellable else {
            return try await send()
        }
        return try await withTaskCancellationHandler {
            try await send()
        } onCancel: {
            pending.cancel(id: claim.id, slot: claim.slot)
        }
    }

    nonisolated func checked(_ response: SFTPResponse) throws {
        switch response {
        case .status(_, let code, let message):
            if code != .ok {
                throw SFTPError.serverStatus(code: code, message: message)
            }
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated func requireHandle(_ response: SFTPResponse) throws -> SFTPHandle {
        switch response {
        case .handle(_, let handle):
            return handle
        case .status(_, let code, let message):
            if code == .ok {
                throw SFTPError.unexpectedResponse
            }
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated func requireName(_ response: SFTPResponse) throws -> [SFTPEntry] {
        switch response {
        case .name(_, let entries):
            return entries
        case .status(_, let code, let message):
            if code == .ok {
                throw SFTPError.unexpectedResponse
            }
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated func requireAttributes(_ response: SFTPResponse) throws -> SFTPAttributes {
        switch response {
        case .attributes(_, let attributes):
            return attributes
        case .status(_, let code, let message):
            if code == .ok {
                throw SFTPError.unexpectedResponse
            }
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated func requireExtendedReply(_ response: SFTPResponse) throws -> Data {
        switch response {
        case .extendedReply(_, let payload):
            return payload
        case .status(_, let code, let message):
            if code == .ok {
                throw SFTPError.unexpectedResponse
            }
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }
}
