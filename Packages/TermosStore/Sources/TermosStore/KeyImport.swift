import Darwin
import Dispatch
import Foundation
import os
import TermosCore

public struct ImportedKey: Sendable, Equatable {
    public let isEncrypted: Bool
    public let keyType: String
    public let fingerprint: String

    public init(isEncrypted: Bool, keyType: String, fingerprint: String) {
        self.isEncrypted = isEncrypted
        self.keyType = keyType
        self.fingerprint = fingerprint
    }
}

public enum KeyImport {
    public static let sshKeygenPath = "/usr/bin/ssh-keygen"
    public static let importTimeout: TimeInterval = 30

    static var sshKeygenOverride: String? {
        get { overrideBox.value }
        set { overrideBox.value = newValue }
    }

    private final class OverrideBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        var value: String? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return stored
            }
            set {
                lock.lock()
                defer { lock.unlock() }
                stored = newValue
            }
        }
    }

    private static let overrideBox = OverrideBox()

    private static var sshKeygen: String { sshKeygenOverride ?? sshKeygenPath }
    private static var log: Logger { AppLog(category: .store).logger }

    public static func importKey(at url: URL, timeout: TimeInterval = importTimeout) async throws -> ImportedKey {
        try await importKey(readKeyFile(at: url), timeout: timeout)
    }

    public static func importKey(_ data: Data, timeout: TimeInterval = importTimeout) async throws -> ImportedKey {
        try Task.checkCancellation()
        let holder = Invocation()
        let task = Task.detached(priority: .utility) {
            try workerImport(data, timeout: timeout, holder: holder)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            holder.requestCancel()
        }
    }

    private static func workerImport(_ data: Data, timeout: TimeInterval, holder: Invocation) throws -> ImportedKey {
        guard data.count <= StoreValidation.maxKeyBytes else { throw StoreError.keyTooLarge }
        guard let text = String(data: data, encoding: .utf8),
              text.contains("PRIVATE KEY"),
              text.components(separatedBy: "-----BEGIN ").count - 1 == 1,
              text.components(separatedBy: "-----END ").count - 1 == 1 else {
            throw StoreError.notPrivateKey
        }
        if holder.cancelRequested { throw CancellationError() }
        let staging = try makeStaging()
        do {
            let key = try runImport(text: text, staging: staging, timeout: timeout, holder: holder)
            do {
                try FileManager.default.removeItem(at: staging.directory)
            } catch {
                Self.log.error("Key staging removal failed")
                throw StoreError.keyImportFailed
            }
            return key
        } catch {
            try? FileManager.default.removeItem(at: staging.directory)
            throw error
        }
    }

    private static func runImport(
        text: String,
        staging: Staging,
        timeout: TimeInterval,
        holder: Invocation
    ) throws -> ImportedKey {
        sweepAbandonedStaging()
        if timeout.isFinite {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                holder.expire()
            }
        }
        try writeExclusive(Data(text.utf8), to: staging.key)
        try writeExclusive(Data(), to: staging.out)
        try writeExclusive(Data(), to: staging.err)
        let fingerprintLine = try fingerprintLine(staging: staging, holder: holder)
        let keyType = try keyType(from: fingerprintLine)
        let fingerprint = try fingerprint(from: fingerprintLine)
        let isEncrypted = try detectEncryption(staging: staging, holder: holder)
        return ImportedKey(isEncrypted: isEncrypted, keyType: keyType, fingerprint: fingerprint)
    }

    private static func fingerprintLine(staging: Staging, holder: Invocation) throws -> String {
        if holder.cancelRequested { throw CancellationError() }
        let output = try runSSHKeygen(
            arguments: ["-l", "-E", "sha256", "-f", staging.key.path],
            staging: staging,
            holder: holder
        )
        if holder.timedOut { throw StoreError.keyImportTimeout }
        if holder.cancelRequested { throw CancellationError() }
        guard output.status == 0,
              let line = output.stdout.split(separator: "\n").map(String.init).last(
                  where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
              ) else {
            throw StoreError.notPrivateKey
        }
        return line
    }

    private static func keyType(from line: String) throws -> String {
        guard let open = line.lastIndex(of: "("),
              let close = line.lastIndex(of: ")"),
              open < close else {
            throw StoreError.notPrivateKey
        }
        let type = String(line[line.index(after: open)..<close])
        guard !type.isEmpty,
              type.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw StoreError.notPrivateKey
        }
        return type
    }

    private static func fingerprint(from line: String) throws -> String {
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 2, tokens[1].hasPrefix("SHA256:") else {
            throw StoreError.notPrivateKey
        }
        return tokens[1]
    }

    private static func detectEncryption(staging: Staging, holder: Invocation) throws -> Bool {
        if holder.cancelRequested { throw CancellationError() }
        let output = try runSSHKeygen(
            arguments: ["-y", "-f", staging.key.path, "-P", ""],
            staging: staging,
            holder: holder
        )
        if holder.timedOut { throw StoreError.keyImportTimeout }
        if holder.cancelRequested { throw CancellationError() }
        if output.status == 0 { return false }
        if output.stderr.localizedCaseInsensitiveContains("incorrect passphrase") { return true }
        throw StoreError.keyImportFailed
    }

    private static func runSSHKeygen(
        arguments: [String],
        staging: Staging,
        holder: Invocation
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshKeygen, isDirectory: false)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outHandle: FileHandle
        let errHandle: FileHandle
        do {
            outHandle = try FileHandle(forWritingTo: staging.out)
            errHandle = try FileHandle(forWritingTo: staging.err)
        } catch {
            throw StoreError.keyImportFailed
        }
        defer {
            try? outHandle.close()
            try? errHandle.close()
        }
        process.standardOutput = outHandle
        process.standardError = errHandle
        holder.set(process)
        do {
            try process.run()
        } catch {
            throw StoreError.keyImportFailed
        }
        process.waitUntilExit()
        holder.markFinished()
        return (process.terminationStatus, try readCapped(staging.out), try readCapped(staging.err))
    }

    private static func readCapped(_ url: URL, cap: Int = 65536) throws -> String {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = handle.readData(ofLength: cap + 1)
            guard data.count <= cap else { throw StoreError.keyImportFailed }
            guard let text = String(data: data, encoding: .utf8) else { throw StoreError.keyImportFailed }
            return text
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.keyImportFailed
        }
    }

    private static func readKeyFile(at url: URL) throws -> Data {
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
        guard fd >= 0 else { throw StoreError.notPrivateKey }
        defer { Darwin.close(fd) }
        var status = stat()
        guard Darwin.fstat(fd, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG else {
            throw StoreError.notPrivateKey
        }
        let cap = StoreValidation.maxKeyBytes + 1
        var data = Data()
        data.reserveCapacity(min(Int(status.st_size), cap))
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count < cap {
            let count = read(fd, &buffer, min(buffer.count, cap - data.count))
            if count < 0 {
                guard errno == EINTR else { throw StoreError.notPrivateKey }
                continue
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count < cap else { throw StoreError.keyTooLarge }
        return data
    }

    private struct Staging {
        let directory: URL
        let key: URL
        let out: URL
        let err: URL
    }

    private static var stagingParent: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("termos-keyimport", isDirectory: true)
    }

    private static func sweepAbandonedStaging() {
        let parent = stagingParent
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries {
            guard let date = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  Date().timeIntervalSince(date) > 3600 else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    private static func makePrivateDirectory(at url: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            throw StoreError.keyImportFailed
        }
    }

    private static func makeStaging() throws -> Staging {
        let parent = stagingParent
        try makePrivateDirectory(at: parent)
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try makePrivateDirectory(at: directory)
        return Staging(
            directory: directory,
            key: directory.appendingPathComponent("key", isDirectory: false),
            out: directory.appendingPathComponent("out", isDirectory: false),
            err: directory.appendingPathComponent("err", isDirectory: false)
        )
    }

    private static func writeExclusive(_ data: Data, to url: URL) throws {
        let fd = url.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
        guard fd >= 0 else { throw StoreError.keyImportFailed }
        defer { Darwin.close(fd) }
        guard Darwin.fchmod(fd, 0o600) == 0 else { throw StoreError.keyImportFailed }
        var failed = false
        data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard let base = ptr.baseAddress else { return }
            var written = 0
            while written < data.count {
                let count = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if count < 0 {
                    guard errno == EINTR else {
                        failed = true
                        return
                    }
                    continue
                }
                written += count
            }
        }
        guard !failed else { throw StoreError.keyImportFailed }
    }

    private final class Invocation: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var finished = false
        private var expired = false
        private var cancelled = false

        var timedOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return expired
        }

        var cancelRequested: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func set(_ process: Process) {
            lock.lock()
            self.process = process
            let stop = cancelled || expired
            lock.unlock()
            if stop, process.isRunning {
                process.terminate()
            }
        }

        func markFinished() {
            lock.lock()
            finished = true
            lock.unlock()
        }

        func expire() {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            expired = true
            let process = self.process
            lock.unlock()
            if let process, process.isRunning {
                process.terminate()
            }
        }

        func requestCancel() {
            lock.lock()
            cancelled = true
            let process = self.process
            lock.unlock()
            if let process, process.isRunning {
                process.terminate()
            }
        }
    }
}
