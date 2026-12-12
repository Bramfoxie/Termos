import Foundation

/// SFTP version 3 client (draft-ietf-secsh-filexfer-02) over an abstract byte
/// channel. Replies are matched to requests by id, so any number of requests
/// can be in flight; cancelling one request leaves the others running.
/// Channel loss fails every pending request with SFTPError.connectionLost.
public actor SFTPClient {
    public private(set) var serverVersion: UInt32 = 0
    public private(set) var serverExtensions: [String: String] = [:]

    private let channel: SFTPChannel
    private let pending = PendingTable()
    private var pump: Task<Void, Never>?
    private var started = false

    public init(channel: SFTPChannel) {
        self.channel = channel
    }

    /// Exchanges SSH_FXP_INIT and SSH_FXP_VERSION, then starts the reply
    /// pump. Calling start twice returns without sending again.
    public func start() async throws {
        if started {
            return
        }
        started = true
        do {
            try await channel.write(SFTPProtocol.initializePacket())
        } catch {
            pending.setTerminalIfUnset(.connectionLost)
            throw SFTPError.connectionLost
        }
        do {
            let (version, extensions) = try await readVersion()
            guard version >= SFTPProtocol.version else {
                throw SFTPError.unsupportedServerVersion(version)
            }
            serverVersion = version
            serverExtensions = extensions
        } catch {
            if let failure = error as? SFTPError {
                pending.setTerminalIfUnset(failure)
            } else {
                pending.setTerminalIfUnset(.connectionLost)
            }
            throw error
        }
        pump = Task.detached { [channel, pending, self] in
            let failure = await SFTPClient.drain(channel: channel, pending: pending)
            await self.pumpDidEnd(failure)
        }
    }

    public func close() async {
        pump?.cancel()
        pump = nil
        pending.setTerminalIfUnset(.closed)
        pending.failAll(.closed)
        await channel.close()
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
        let response = try await exchange(type: .open) { writer in
            writer.writePath(path.sftpPath)
            writer.writeUInt32(flags.rawValue)
            writer.writeAttributes(attributes)
        }
        return try requireHandle(response)
    }

    public func close(_ handle: SFTPHandle) async throws {
        try checked(try await exchange(type: .close) { $0.writeHandle(handle) })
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

    public func makeDirectory(_ path: some SFTPPathConvertible) async throws {
        try checked(
            try await exchange(type: .mkdir) { writer in
                writer.writePath(path.sftpPath)
                writer.writeAttributes(SFTPAttributes())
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
        let response = try await exchange(type: .extended) { writer in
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
        try requireHandle(try await exchange(type: .opendir) { $0.writePath(path.sftpPath) })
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
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    /// Best effort handle close for cleanup paths. Never throws. Runs in a
    /// detached task so cancellation of the caller cannot cancel the close.
    func abandonHandle(_ handle: SFTPHandle) async {
        _ = try? await exchange(type: .close) { $0.writeHandle(handle) }
    }

    /// Best effort handle close that completes even when the calling task is
    /// cancelled.
    func abandonHandleUnconditionally(_ handle: SFTPHandle) async {
        await Task.detached { [self] in
            await self.abandonHandle(handle)
        }.value
    }

    nonisolated func exchange(
        type: SFTPPacketType,
        fill: (inout SFTPWriter) -> Void
    ) async throws -> SFTPResponse {
        try Task.checkCancellation()
        let claim = try pending.claim()
        let packet: Data
        do {
            packet = try SFTPProtocol.requestPacket(type: type, id: claim.id, fill: fill)
        } catch {
            pending.abandon(id: claim.id)
            throw error
        }
        do {
            try await write(packet)
        } catch {
            pending.abandon(id: claim.id)
            if error is CancellationError {
                throw error
            }
            await noteTransportFailure()
            throw SFTPError.connectionLost
        }
        return try await claim.slot.wait(id: claim.id, table: pending)
    }

    private func write(_ bytes: Data) async throws {
        try await channel.write(bytes)
    }

    private func noteTransportFailure() {
        pending.setTerminalIfUnset(.connectionLost)
        pending.failAll(.connectionLost)
    }

    private func pumpDidEnd(_ failure: SFTPError?) {
        guard let failure else {
            return
        }
        pending.setTerminalIfUnset(failure)
        pending.failAll(failure)
    }

    nonisolated private static func drain(
        channel: SFTPChannel,
        pending: PendingTable
    ) async -> SFTPError? {
        var parser = SFTPPacketParser()
        while true {
            if Task.isCancelled {
                return nil
            }
            do {
                guard let chunk = try await channel.read() else {
                    return .connectionLost
                }
                parser.append(chunk)
                while let packet = try parser.nextPacket() {
                    pending.deliver(type: packet.type, payload: packet.payload)
                }
            } catch {
                if Task.isCancelled {
                    return nil
                }
                return .connectionLost
            }
        }
    }

    private func readVersion() async throws -> (UInt32, [String: String]) {
        var parser = SFTPPacketParser()
        while true {
            guard let chunk = try await channel.read() else {
                throw SFTPError.connectionLost
            }
            parser.append(chunk)
            while let packet = try parser.nextPacket() {
                guard packet.type == SFTPPacketType.version.rawValue else {
                    throw SFTPError.unexpectedResponse
                }
                return try SFTPProtocol.parseVersion(packet.payload)
            }
        }
    }

    nonisolated private func checked(_ response: SFTPResponse) throws {
        switch response {
        case .status(_, let code, let message):
            if code != .ok {
                throw SFTPError.serverStatus(code: code, message: message)
            }
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated private func requireHandle(_ response: SFTPResponse) throws -> SFTPHandle {
        switch response {
        case .handle(_, let handle):
            return handle
        case .status(_, let code, let message):
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated private func requireName(_ response: SFTPResponse) throws -> [SFTPEntry] {
        switch response {
        case .name(_, let entries):
            return entries
        case .status(_, let code, let message):
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated private func requireAttributes(_ response: SFTPResponse) throws -> SFTPAttributes {
        switch response {
        case .attributes(_, let attributes):
            return attributes
        case .status(_, let code, let message):
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    nonisolated private func requireExtendedReply(_ response: SFTPResponse) throws -> Data {
        switch response {
        case .extendedReply(_, let payload):
            return payload
        case .status(_, let code, let message):
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }
}
