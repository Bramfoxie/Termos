import Foundation

/// Limits reported by limits@openssh.com. A value of zero means the server
/// states no limit.
public struct SFTPLimits: Sendable, Equatable {
    public var maximumPacketLength: UInt64
    public var maximumReadLength: UInt64
    public var maximumWriteLength: UInt64
    public var maximumOpenHandles: UInt64

    public init(
        maximumPacketLength: UInt64, maximumReadLength: UInt64, maximumWriteLength: UInt64,
        maximumOpenHandles: UInt64
    ) {
        self.maximumPacketLength = maximumPacketLength
        self.maximumReadLength = maximumReadLength
        self.maximumWriteLength = maximumWriteLength
        self.maximumOpenHandles = maximumOpenHandles
    }
}

extension SFTPClient {
    /// Sends an extended request. The payload is appended to the request after
    /// the extension name. The result is the extended reply, or empty data for
    /// a plain OK status.
    public func extendedRequest(_ name: String, payload: Data = Data()) async throws -> Data {
        try await extendedRequest(name, payload: payload, changesTheServer: true)
    }

    func extendedRequest(_ name: String, payload: Data, changesTheServer: Bool) async throws -> Data {
        let response = try await exchange(type: .extended, changesTheServer: changesTheServer) { writer in
            writer.writeString(name)
            writer.writeRaw(payload)
        }
        switch response {
        case .extendedReply(_, let reply):
            return reply
        case .status(_, let code, let message):
            if code == .ok {
                return Data()
            }
            throw SFTPError.serverStatus(code: code, message: message)
        default:
            throw SFTPError.unexpectedResponse
        }
    }

    /// Needs limits@openssh.com.
    public func limits() async throws -> SFTPLimits {
        try requireExtension("limits@openssh.com")
        let reply = try await extendedRequest("limits@openssh.com", payload: Data(), changesTheServer: false)
        var reader = SFTPReader(reply)
        return SFTPLimits(
            maximumPacketLength: try reader.readUInt64(),
            maximumReadLength: try reader.readUInt64(),
            maximumWriteLength: try reader.readUInt64(),
            maximumOpenHandles: try reader.readUInt64()
        )
    }

    /// Resolves a leading tilde on the server. Needs expand-path@openssh.com.
    public func expandPath(_ path: some SFTPPathConvertible) async throws -> SFTPPath {
        try requireExtension("expand-path@openssh.com")
        let entries = try requireName(
            try await exchange(type: .extended, changesTheServer: false) { writer in
                writer.writeString("expand-path@openssh.com")
                writer.writePath(path.sftpPath)
            }
        )
        guard let first = entries.first else {
            throw SFTPError.badMessage
        }
        return first.name
    }

    /// Needs hardlink@openssh.com.
    public func hardlink(at path: some SFTPPathConvertible, to existing: some SFTPPathConvertible) async throws {
        try requireExtension("hardlink@openssh.com")
        try checked(
            try await exchange(type: .extended) { writer in
                writer.writeString("hardlink@openssh.com")
                writer.writePath(existing.sftpPath)
                writer.writePath(path.sftpPath)
            }
        )
    }

    /// Copies bytes between two open remote files on the server. A length of
    /// zero copies to the end of the source. Needs copy-data.
    public func copyData(
        from source: SFTPHandle, offset: UInt64, length: UInt64,
        to destination: SFTPHandle, at destinationOffset: UInt64
    ) async throws {
        try requireExtension("copy-data")
        try checked(
            try await exchange(type: .extended) { writer in
                writer.writeString("copy-data")
                writer.writeHandle(source)
                writer.writeUInt64(offset)
                writer.writeUInt64(length)
                writer.writeHandle(destination)
                writer.writeUInt64(destinationOffset)
            }
        )
    }

    /// False only when the server reports that the path does not exist. A
    /// link counts as existing even when its target is missing. Other
    /// failures, such as a denied directory, are thrown.
    public func exists(_ path: some SFTPPathConvertible) async throws -> Bool {
        do {
            _ = try await lstat(path)
            return true
        } catch SFTPError.serverStatus(let code, _) where code == .noSuchFile {
            return false
        }
    }

    public func setPermissions(_ path: some SFTPPathConvertible, to permissions: UInt32) async throws {
        try await setStat(path, attributes: SFTPAttributes(permissions: permissions & 0o7777))
    }

    public func setOwner(_ path: some SFTPPathConvertible, user: UInt32, group: UInt32) async throws {
        try await setStat(path, attributes: SFTPAttributes(userID: user, groupID: group))
    }

    private func requireExtension(_ name: String) throws {
        guard serverExtensions.keys.contains(name) else {
            throw SFTPError.unsupportedExtension(name)
        }
    }
}
