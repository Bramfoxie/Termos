import Foundation

/// A transfer target that may have resumable partial files beside it.
public struct SFTPPartialTarget: Hashable, Sendable {
    /// The file name of the target.
    public let name: Data
    /// The remote path the transfer named: the target of an upload, the source of a download.
    public let remotePath: SFTPPath

    public init(name: Data, remotePath: SFTPPath) {
        self.name = name
        self.remotePath = remotePath
    }
}

extension SFTPClient {
    /// Removes what interrupted resumable downloads of `target` under `resumeIdentity` left in
    /// the local `directory`. A file without a matching record is left alone. False when the
    /// directory could not be read or a matching file stayed.
    @discardableResult
    public nonisolated static func removePartialDownloads(
        of target: SFTPPartialTarget, in directory: String, resumeIdentity: String
    ) -> Bool {
        let folder: LocalDirectory
        var names: [Data] = []
        do {
            folder = try LocalDirectory.open(path: directory)
            let reader = try folder.nameReader()
            defer { reader.close() }
            while let batch = try reader.nextBatch(limit: 1024) {
                names += batch.filter { ResumeKey.isRecordName($0, of: target.name) }
            }
        } catch {
            return !FileManager.default.fileExists(atPath: directory)
        }
        var removed = true
        for name in names {
            guard (try? folder.stat(name))?.isRegularFile == true,
                let file = try? folder.openFile(name, flags: O_RDONLY)
            else { continue }
            let record = try? file.read(offset: 0, length: ResumeKey.maximumRecordSize + 1)
            try? file.close()
            guard let record, ResumeKey.names(record, recordName: name, of: target, identity: resumeIdentity) else {
                continue
            }
            let partial = ResumeKey.stagingName(ofRecord: name)
            if (try? folder.stat(partial))?.isRegularFile ?? true, !folder.removeIfPresent(partial) {
                removed = false
            }
            if !folder.removeIfPresent(name) { removed = false }
        }
        return removed
    }

    /// Removes what interrupted resumable uploads under `resumeIdentity` left in the remote
    /// `directory`. Returns the targets whose files may still be there: the directory could
    /// not be listed or a removal failed. A missing directory counts as removed.
    public func removePartialUploads(
        of targets: [SFTPPartialTarget], in directory: SFTPPath, resumeIdentity: String
    ) async -> [SFTPPartialTarget] {
        let entries: [SFTPEntry]
        do {
            entries = try await contentsOfDirectory(at: directory, limit: 2_000_000)
        } catch SFTPError.serverStatus(let code, _) where code == .noSuchFile {
            return []
        } catch {
            return targets
        }
        var left: [SFTPPartialTarget] = []
        for target in targets {
            var removed = true
            for entry in entries
            where entry.attributes.isRegularFile && ResumeKey.isRecordName(entry.name.bytes, of: target.name) {
                let path = directory.appending(entry.name)
                guard let record = try? await readRecord(path, chunk: 32 * 1024) else {
                    removed = false
                    continue
                }
                guard ResumeKey.names(record, recordName: entry.name.bytes, of: target, identity: resumeIdentity)
                else { continue }
                let partial = SFTPPath(bytes: ResumeKey.stagingName(ofRecord: entry.name.bytes))
                if !(await removeIfPresent(directory.appending(partial))) { removed = false }
                if !(await removeIfPresent(path)) { removed = false }
            }
            if !removed { left.append(target) }
        }
        return left
    }

    private func removeIfPresent(_ path: SFTPPath) async -> Bool {
        do {
            try await remove(path)
            return true
        } catch SFTPError.serverStatus(let code, _) where code == .noSuchFile {
            return true
        } catch {
            return false
        }
    }
}

private extension LocalDirectory {
    func removeIfPresent(_ name: Data) -> Bool {
        do {
            try unlink(name)
            return true
        } catch SFTPError.localFailure(_, ENOENT) {
            return true
        } catch {
            return false
        }
    }
}
