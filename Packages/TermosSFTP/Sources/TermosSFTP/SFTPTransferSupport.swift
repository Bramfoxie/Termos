import Foundation

extension SFTPClient {
    /// Progress stream that keeps the newest value. The transfer call
    /// finishes it.
    public static func makeProgressStream() -> (
        AsyncStream<SFTPTransferProgress>, AsyncStream<SFTPTransferProgress>.Continuation
    ) {
        AsyncStream<SFTPTransferProgress>.makeStream(
            of: SFTPTransferProgress.self, bufferingPolicy: .bufferingNewest(1)
        )
    }

    /// Server limits when limits@openssh.com is offered. The lookup runs once
    /// and every caller, including concurrent ones, waits for the same
    /// answer. A caller that is cancelled leaves at once and does not cancel
    /// it.
    func transferLimits() async throws -> SFTPLimits? {
        guard serverExtensions.keys.contains("limits@openssh.com") else {
            return nil
        }
        switch limitsState {
        case .known(let limits):
            return limits
        case .looking:
            break
        case .unknown:
            limitsState = .looking([])
            Task {
                let limits = try? await self.limits()
                self.finishLimitsLookup(limits)
            }
        }
        limitsWaiterCounter += 1
        let id = limitsWaiterCounter
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SFTPLimits?, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if case .known(let limits) = limitsState {
                    continuation.resume(returning: limits)
                } else if case .looking(var waiters) = limitsState {
                    waiters.append(LimitsWaiter(id: id, continuation: continuation))
                    limitsState = .looking(waiters)
                }
            }
        } onCancel: {
            Task { await self.cancelLimitsWaiter(id) }
        }
    }

    private func finishLimitsLookup(_ limits: SFTPLimits?) {
        guard case .looking(let waiters) = limitsState else {
            return
        }
        limitsState = .known(limits)
        for waiter in waiters {
            waiter.continuation.resume(returning: limits)
        }
    }

    private func cancelLimitsWaiter(_ id: UInt64) {
        guard case .looking(var waiters) = limitsState,
            let index = waiters.firstIndex(where: { $0.id == id })
        else {
            return
        }
        let waiter = waiters.remove(at: index)
        limitsState = .looking(waiters)
        waiter.continuation.resume(throwing: CancellationError())
    }

    /// Nil only when the server reports that the path does not exist.
    func lstatIfPresent(_ path: SFTPPath) async throws -> SFTPAttributes? {
        do {
            return try await lstat(path)
        } catch SFTPError.serverStatus(let code, _) where code == .noSuchFile {
            return nil
        }
    }

    /// Plain rename that fails when the target exists, on servers that
    /// implement version 3 rename as the draft describes.
    func renameWithoutReplacing(_ path: SFTPPath, to newPath: SFTPPath, cancellable: Bool = true) async throws {
        try checked(
            try await exchange(type: .rename, cancellable: cancellable) { writer in
                writer.writePath(path)
                writer.writePath(newPath)
            }
        )
    }

    func publishRemoteFile(from temporary: SFTPPath, to remote: SFTPPath, replacing: Bool) async throws {
        if replacing {
            if serverExtensions.keys.contains("posix-rename@openssh.com") {
                try await rename(temporary, to: remote)
            } else {
                guard let existing = try await lstatIfPresent(remote) else {
                    try await renameWithoutReplacing(temporary, to: remote)
                    return
                }
                guard !existing.isDirectory else {
                    throw SFTPError.typeMismatch(path: remote.string)
                }
                let backup = remote.parent.appending(SFTPPath(bytes: PartialName.random(for: remote.lastComponent.bytes)))
                try Task.checkCancellation()
                try await renameWithoutReplacing(remote, to: backup, cancellable: false)
                do {
                    try await renameWithoutReplacing(temporary, to: remote, cancellable: false)
                } catch {
                    do {
                        try await renameWithoutReplacing(backup, to: remote, cancellable: false)
                    } catch {
                        throw SFTPError.replacementRecoveryRequired(backup: backup)
                    }
                    throw error
                }
                await removeQuietly(backup)
            }
            return
        }
        do {
            try await renameWithoutReplacing(temporary, to: remote)
        } catch SFTPError.serverStatus(let code, _) where code == .failure {
            if (try? await lstatIfPresent(remote)) != nil {
                throw SFTPError.conflict(path: remote.string)
            }
            throw SFTPError.serverStatus(code: code, message: "")
        }
    }

    /// Removes a file during cleanup, also for a task that is cancelled.
    func removeQuietly(_ path: SFTPPath) async {
        _ = try? await exchange(type: .remove, cancellable: false) { $0.writePath(path) }
    }

    /// Bytes per request: the caller's size within what the server accepts
    /// for one read or write and within its packet length, which also has to
    /// hold the request or reply header.
    func effectiveChunk(_ options: SFTPTransferOptions, limits: SFTPLimits?, writing: Bool) -> Int {
        var chunk = min(options.chunkSize, SFTPProtocol.maximumWriteLength)
        if let limits {
            let limit = writing ? limits.maximumWriteLength : limits.maximumReadLength
            if limit > 0 {
                chunk = min(chunk, Int(clamping: limit))
            }
            if limits.maximumPacketLength > 0 {
                let room = Int(clamping: limits.maximumPacketLength) - Self.packetHeaderAllowance
                chunk = min(chunk, max(1, room))
            }
        }
        return max(1, chunk)
    }

    static var packetHeaderAllowance: Int { 1024 }
}

/// Temporary names for partial transfers. They start with a dot and end in
/// .sftp-part, with the target name cut so the whole name stays short.
enum PartialName {
    static func make(for name: Data, identifier: String) -> Data {
        var prefix = Data(name.prefix(100))
        if prefix.count < name.count, String(data: name, encoding: .utf8) != nil {
            while String(data: prefix, encoding: .utf8) == nil {
                prefix.removeLast()
            }
        }
        var result = Data([0x2E])
        result.append(prefix)
        result.append(Data(".\(identifier).sftp-part".utf8))
        return result
    }

    static func random(for name: Data) -> Data {
        make(for: name, identifier: String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)))
    }

    /// Stable for one source, size and modification time, so an interrupted
    /// transfer finds its partial and another source does not.
    static func deterministic(for name: Data, source: Data, size: UInt64, modified: UInt32) -> Data {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ bytes: some Sequence<UInt8>) {
            for byte in bytes {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        mix(source)
        mix(withUnsafeBytes(of: size.bigEndian, Array.init))
        mix(withUnsafeBytes(of: modified.bigEndian, Array.init))
        return make(for: name, identifier: String(hash, radix: 16))
    }
}
