import Foundation

extension AIToolExecutor {
    private func authority(for sessionID: UUID) async -> AISessionAuthority? {
        guard let authority = await dependencies.sessions.authority(for: sessionID) else {
            await broker.revoke(sessionID: sessionID)
            return nil
        }
        return authority
    }

    /// Nil when the operation may proceed, otherwise the result to return to the client.
    private func requireApproval(
        _ operation: AIOperation, _ authority: AISessionAuthority, approvalID: UUID?, generation: UInt64
    ) async -> AIToolResult? {
        let outcome = await broker.authorize(
            operation, policy: authority.policy, revision: authority.revision,
            hostLabel: authority.session.hostLabel, approvalID: approvalID, generation: generation,
            autoRunPrimesSudo: authority.autoRunPrimesSudo,
            autoRunTransfersLocalFiles: authority.autoRunTransfersLocalFiles)
        let refusal: String
        var failure: AIServiceFailure?
        switch outcome {
        case .approved:
            if Task.isCancelled {
                (refusal, failure) = ("The request was cancelled.", .cancelled)
            } else if broker.publicationGate.allows(generation: generation, scope: operation.publicationScope) {
                return nil
            } else {
                refusal = "The approval is no longer valid. Call again to ask again."
            }
        case .awaiting(let request):
            return Self.ok([
                "status": "awaiting_user_approval", "approval_id": .string(request.id.uuidString),
            ])
        // The app records a rejected card itself.
        case .rejected: return .failure("The user rejected the request.")
        case .expired: refusal = "The approval expired with no answer from the user. Call again to ask again."
        case .revoked: refusal = "The approval is no longer valid. Call again to ask again."
        case .mismatch: refusal = "The approval_id belongs to a different request."
        case .busy: refusal = "The approval is already in use by another call."
        case .tooManyPending: refusal = "Too many approvals are waiting for the user."
        case .cancelled: (refusal, failure) = ("The request was cancelled.", .cancelled)
        }
        await abandonUnstarted(operation, failure: failure)
        return .failure(refusal)
    }

    /// Records a transfer that its approval did not let start.
    private func abandonUnstarted(_ operation: AIOperation, failure: AIServiceFailure?) async {
        switch operation.kind {
        case .command:
            return
        case .upload(let remotePath, let source):
            var localPath: String?
            if case .localFile(let file) = source { localPath = file.path }
            await abandon(operation.sessionID, .upload, remotePath, localPath: localPath, failure: failure)
        case .download(let remotePath, let destination):
            var localPath: String?
            if case .localFile(let file) = destination { localPath = file.path }
            await abandon(operation.sessionID, .download, remotePath, localPath: localPath, failure: failure)
        }
    }

    func sshConnect(_ a: AIArguments) async -> AIToolResult {
        guard let hostID = a.uuid("host_id") else { return .failure("host_id is required") }
        switch await dependencies.sessions.connect(hostID: hostID, owner: sessionOwner) {
        case .hostNotFound:
            return Self.notFound("host")
        case .failed(let failure):
            return AIToolResult(AIJSONValue.object([
                "connected": false, "state": "failed", "reason": .string(failure.wireName),
                "error": .string(failure.message),
            ]).encodedString, isError: true)
        case .connected(let info):
            var fields: [String: AIJSONValue] = [
                "session_id": .string(info.id.uuidString), "connected": true, "state": .string(info.state),
            ]
            fields.merge(Self.platformFields(info.platform)) { first, _ in first }
            if let os = info.operatingSystem { fields["os"] = .string(os) }
            return Self.ok(.object(fields))
        }
    }

    func sshRun(_ a: AIArguments) async -> AIToolResult {
        guard let sessionID = a.uuid("session_id"), let command = a.string("command") else {
            return .failure("session_id and command are required")
        }
        let generation = await broker.generation
        guard let authority = await authority(for: sessionID) else { return Self.notFound("session") }
        let hostID = authority.session.hostID
        let primesSudo = authority.offersSudoPriming && AIOperation.mentionsSudo(command)
        let windows = authority.session.platform?.family == .windows
        if primesSudo, windows { return Self.failure(.sudoUnsupported) }
        let operation = AIOperation(
            hostID: hostID, sessionID: sessionID, kind: .command(command),
            primesSudo: primesSudo)
        if let response = await requireApproval(
            operation, authority, approvalID: a.uuid("approval_id"), generation: generation) {
            return response
        }
        let limit = min(configuration.maxOutputBytes, Self.maxCommandOutputForWire)
        let collection = AIOutputCollection(limit: limit)
        let outcome = await dependencies.sessions.run(
            AIRunRequest(
                sessionID: sessionID, command: command, revision: authority.revision,
                primesSudo: primesSudo),
            makeOutput: { collection.makeSink(for: $0) })
        switch outcome {
        case .notFound: return Self.notFound("session")
        case .stale: return .failure("The host settings changed. Call again.")
        case .failed(let failure): return Self.failure(failure)
        case .finished(let exitCode):
            guard let output = collection.finish() else { return Self.failure(.unavailable) }
            let isError = exitCode != 0
            var payload: [String: AIJSONValue] = [
                "output": .string(output.text), "is_error": .bool(isError),
                "exit_code": exitCode.map { .integer(Int64($0)) } ?? .null,
            ]
            if output.truncated {
                payload["truncated"] = true
                payload["omitted_bytes"] = .integer(Int64(output.omittedBytes))
            }
            if windows { payload.merge(Self.platformFields(authority.session.platform)) { first, _ in first } }
            return AIToolResult(AIJSONValue.object(payload).encodedString, isError: isError)
        }
    }

    private func abandon(
        _ sessionID: UUID, _ direction: AIAbandonedTransfer.Direction, _ remotePath: String,
        localPath: String? = nil, failure: AIServiceFailure? = nil
    ) async {
        await dependencies.transfers.abandon(AIAbandonedTransfer(
            sessionID: sessionID, direction: direction, remotePath: remotePath, localPath: localPath, failure: failure))
    }

    private enum UploadSource {
        case inline(Data)
        case local(AILocalFile)
    }

    private func inlineUploadBytes(_ a: AIArguments) throws(AIToolFailure) -> Data {
        let data: Data
        if let text = a.string("content") {
            data = Data(text.utf8)
        } else if let encoded = a.string("content_base64") {
            guard let decoded = Data(base64Encoded: encoded) else {
                throw AIToolFailure(result: .failure("content_base64 is not valid base64"))
            }
            data = decoded
        } else {
            throw AIToolFailure(result: .failure("Provide exactly one of 'content', 'content_base64', or 'local_path'."))
        }
        return data
    }

    func sshUpload(_ a: AIArguments) async -> AIToolResult {
        guard let sessionID = a.uuid("session_id"), let remotePath = a.string("remote_path").map(AIRemotePath.normalized)
        else {
            return .failure("session_id and remote_path are required")
        }
        let generation = await broker.generation
        guard let authority = await authority(for: sessionID) else {
            await abandon(sessionID, .upload, remotePath, localPath: a.string("local_path"))
            return Self.notFound("session")
        }
        let source: UploadSource
        let operationSource: AIOperation.Source
        if let localPath = a.string("local_path") {
            let file = (try? await AIFileIO.run { AILocalPaths.resolveSource(localPath) })
                ?? AILocalFile(path: localPath)
            source = .local(file)
            operationSource = .localFile(file)
        } else {
            do throws(AIToolFailure) {
                let data = try inlineUploadBytes(a)
                guard data.count <= configuration.maxInlineBytes else {
                    await abandon(sessionID, .upload, remotePath, failure: .limitExceeded)
                    return .failure("File exceeds the \(configuration.maxInlineBytes)-byte inline transfer limit.")
                }
                source = .inline(data)
                operationSource = .inline(byteCount: data.count, sha256: AIOperation.digest(data))
            } catch {
                return error.result
            }
        }
        let operation = AIOperation(
            hostID: authority.session.hostID, sessionID: sessionID,
            kind: .upload(remotePath: remotePath, source: operationSource))
        if let response = await requireApproval(
            operation, authority, approvalID: a.uuid("approval_id"), generation: generation) {
            return response
        }
        if case .local = source, !(await jobs.hasRoom(session: sessionID)) {
            await abandonUnstarted(operation, failure: .limitExceeded)
            return .failure(Self.tooManyTransfers)
        }
        let reader: any AIByteSource
        var localReader: AIFileReader?
        var localPath: String?
        let byteCount: Int64
        switch source {
        case .inline(let data):
            reader = AIMemorySource(data)
            byteCount = Int64(data.count)
        case .local(let file):
            do {
                let opened = try await AIFileIO.run { try AILocalPaths.openSource(file) }
                reader = opened
                localReader = opened
                localPath = file.path
                byteCount = file.byteCount ?? 0
            } catch {
                await abandon(sessionID, .upload, remotePath, localPath: file.path, failure: .localIO)
                return .failure((error as? AILocalFileError) == .changed
                    ? "The local file changed after approval."
                    : "Could not read the local file.")
            }
        }
        let request = AIUploadRequest(
            sessionID: sessionID, remotePath: remotePath,
            revision: authority.revision, byteCount: byteCount, localPath: localPath)
        let opened = localReader
        let work: @Sendable () async -> AIToolResult = {
            defer { opened?.close() }
            return await self.finishUpload(request, source: reader, localReader: opened, byteCount: byteCount)
        }
        guard localPath != nil else { return await work() }
        let info = AITransferJobs.Info(
            id: request.id, sessionID: sessionID, hostID: authority.session.hostID,
            direction: .upload, remotePath: remotePath)
        if let result = await runJob(info, work) { return result }
        opened?.close()
        await abandonUnstarted(operation, failure: .limitExceeded)
        return .failure(Self.tooManyTransfers)
    }

    private func finishUpload(
        _ request: AIUploadRequest, source: any AIByteSource, localReader: AIFileReader?, byteCount: Int64
    ) async -> AIToolResult {
        let remotePath = request.remotePath
        let outcome = await dependencies.transfers.upload(request, source: source)
        switch outcome {
        case .notFound: return Self.notFound("session")
        case .stale: return .failure("The host settings changed. Call again.")
        case .recoveryRequired(let backup): return Self.recoveryRequired(remotePath, backup: backup)
        case .failed(let failure): return Self.failure(failure)
        case .completed(let bytes):
            guard bytes == byteCount else { return Self.failure(.unavailable) }
            do { try await localReader?.validate() }
            catch { return .failure("The local file changed during the upload.") }
            return Self.ok(["ok": true, "remote_path": .string(remotePath), "bytes": .integer(bytes)])
        }
    }

    private static func recoveryRequired(_ path: String, backup: String) -> AIToolResult {
        .failure(
            "Replacing \(path) was interrupted. Its previous version may now be at \(backup). "
                + "Check both paths on the server before trying again.")
    }

    static func inlineText(_ data: Data) -> String? {
        guard let text = String(validating: data, as: UTF8.self) else { return nil }
        let allowed: Set<Unicode.Scalar> = ["\n", "\r", "\t"]
        for scalar in text.unicodeScalars
        where scalar.properties.generalCategory == .control && !allowed.contains(scalar) {
            return nil
        }
        return text
    }

    func sshDownload(_ a: AIArguments) async -> AIToolResult {
        guard let sessionID = a.uuid("session_id"), let remotePath = a.string("remote_path").map(AIRemotePath.normalized)
        else {
            return .failure("session_id and remote_path are required")
        }
        let generation = await broker.generation
        guard let authority = await authority(for: sessionID) else {
            await abandon(sessionID, .download, remotePath, localPath: a.string("local_path"))
            return Self.notFound("session")
        }
        let destination: AIOperation.Destination
        if let localPath = a.string("local_path") {
            let file = (try? await AIFileIO.run { AILocalPaths.resolveDestination(localPath) })
                ?? AILocalFile(path: localPath)
            destination = .localFile(file)
        } else {
            destination = .inline
        }
        let operation = AIOperation(
            hostID: authority.session.hostID, sessionID: sessionID,
            kind: .download(remotePath: remotePath, destination: destination))
        if let response = await requireApproval(
            operation, authority, approvalID: a.uuid("approval_id"), generation: generation) {
            return response
        }
        var localPath: String?
        if case .localFile(let file) = destination { localPath = file.path }
        let request = AIDownloadRequest(
            sessionID: sessionID, remotePath: remotePath, revision: authority.revision, localPath: localPath)
        switch destination {
        case .inline: return await downloadInline(request)
        case .localFile(let file): return await downloadToFile(request, file: file, generation: generation, operation: operation)
        }
    }

    private static let tooManyTransfers =
        "Too many transfers are running. Wait for one of them to end with ssh_transfer_status."

    /// Runs a transfer of a local file as a job and waits a while for it. Nil when there is no
    /// room for another job.
    private func runJob(
        _ info: AITransferJobs.Info, _ work: @escaping @Sendable () async -> AIToolResult
    ) async -> AIToolResult? {
        // A request given up on while it waits must still keep its download from being saved.
        let lifetime = AIRequestLifetime.current
        let started = await jobs.start(info) {
            await AIRequestLifetime.$current.withValue(lifetime) { await work() }
        }
        guard started else { return nil }
        await jobs.wait(for: info.id, atMost: .seconds(configuration.transferWait), clock: clock)
        if let result = await jobs.result(info.id) { return result }
        if Task.isCancelled, let result = await jobs.cancel(info.id) { return result }
        return await runningStatus(info)
    }

    private func runningStatus(_ info: AITransferJobs.Info) async -> AIToolResult {
        let progress = await dependencies.transfers.progress(of: info.id)
        func number(_ value: Int64?) -> AIJSONValue { value.map { .integer($0) } ?? .null }
        return Self.ok([
            "status": "running", "transfer_id": .string(info.id.uuidString),
            "direction": .string(info.direction == .upload ? "upload" : "download"),
            "remote_path": .string(info.remotePath),
            "bytes_done": number(progress?.bytesDone ?? 0), "bytes_total": number(progress?.bytesTotal),
            "bytes_per_second": number(progress?.bytesPerSecond),
            "average_bytes_per_second": number(progress?.averageBytesPerSecond),
            "seconds_left": number(progress?.secondsLeft),
            "message": "The transfer goes on in the app. Call ssh_transfer_status with this transfer_id until it ends. Do not start it again.",
        ])
    }

    /// The job, when the agent may still learn about its host.
    private func visibleJob(_ a: AIArguments) async -> Result<AITransferJobs.Info, AIToolFailure> {
        guard let id = a.uuid("transfer_id"), let info = await jobs.info(id) else {
            return .failure(AIToolFailure(result: Self.notFound("transfer")))
        }
        do throws(AIServiceFailure) {
            guard try await dependencies.hosts.host(id: info.hostID) != nil else {
                return .failure(AIToolFailure(result: Self.notFound("transfer")))
            }
            return .success(info)
        } catch {
            return .failure(AIToolFailure(result: Self.failure(error)))
        }
    }

    func sshTransferStatus(_ a: AIArguments) async -> AIToolResult {
        switch await visibleJob(a) {
        case .failure(let failure): return failure.result
        case .success(let info):
            let seconds = a.integer("wait_seconds").map(TimeInterval.init) ?? configuration.transferWait
            await jobs.wait(for: info.id, atMost: .seconds(seconds), clock: clock)
            if let result = await jobs.result(info.id) { return result }
            return await runningStatus(info)
        }
    }

    func sshTransferCancel(_ a: AIArguments) async -> AIToolResult {
        switch await visibleJob(a) {
        case .failure(let failure): return failure.result
        case .success(let info):
            if let result = await jobs.result(info.id) { return result }
            guard let result = await jobs.cancel(info.id) else { return Self.notFound("transfer") }
            guard result.isError else { return result }
            return Self.ok(["status": "cancelled", "transfer_id": .string(info.id.uuidString)])
        }
    }

    private func downloadInline(_ request: AIDownloadRequest) async -> AIToolResult {
        let sink = AIMemorySink(limit: configuration.maxInlineBytes)
        let outcome = await dependencies.transfers.download(request, sink: sink)
        guard !sink.overflowed else {
            return .failure("File exceeds the \(configuration.maxInlineBytes)-byte inline limit. Use local_path to save it.")
        }
        switch outcome {
        case .notFound: return Self.notFound("session")
        case .stale: return .failure("The host settings changed. Call again.")
        case .recoveryRequired(let backup): return Self.recoveryRequired(request.remotePath, backup: backup)
        case .failed(let failure): return Self.failure(failure)
        case .completed(let bytes):
            let data = sink.contents
            guard bytes == Int64(data.count) else { return Self.failure(.unavailable) }
            if let text = Self.inlineText(data) {
                return Self.ok(["content": .string(text), "encoding": "utf8", "bytes": .integer(bytes)])
            }
            return Self.ok([
                "content_base64": .string(data.base64EncodedString()), "encoding": "base64",
                "bytes": .integer(bytes),
            ])
        }
    }

    private func downloadToFile(
        _ request: AIDownloadRequest, file: AILocalFile, generation: UInt64, operation: AIOperation
    ) async -> AIToolResult {
        guard await jobs.hasRoom(session: request.sessionID) else {
            await abandonUnstarted(operation, failure: .limitExceeded)
            return .failure(Self.tooManyTransfers)
        }
        let writer: AIFileWriter
        do {
            writer = try await AIFileIO.run { try AILocalPaths.openDestination(file) }
        } catch {
            await abandon(request.sessionID, .download, request.remotePath, localPath: file.path, failure: .localIO)
            return .failure("Could not write the local file.")
        }
        let scope = operation.publicationScope
        let info = AITransferJobs.Info(
            id: request.id, sessionID: request.sessionID, hostID: operation.hostID,
            direction: .download, remotePath: request.remotePath)
        let result = await runJob(info) {
            let (result, failure) = await self.finishDownload(
                request, file: file, writer: writer, generation: generation, scope: scope)
            await writer.discard()
            await self.dependencies.transfers.saved(request.id, failure: failure)
            return result
        }
        if let result { return result }
        await writer.discard()
        await abandonUnstarted(operation, failure: .limitExceeded)
        return .failure(Self.tooManyTransfers)
    }

    /// The result, and why the file was not saved when a completed download did not reach disk.
    private func finishDownload(
        _ request: AIDownloadRequest, file: AILocalFile, writer: AIFileWriter,
        generation: UInt64, scope: AIPublicationGate.Scope
    ) async -> (AIToolResult, AIServiceFailure?) {
        let outcome = await dependencies.transfers.download(request, sink: writer)
        switch outcome {
        case .notFound: return (Self.notFound("session"), .unavailable)
        case .stale: return (.failure("The host settings changed. Call again."), .unavailable)
        case .recoveryRequired(let backup):
            return (Self.recoveryRequired(request.remotePath, backup: backup), .remoteRejected)
        case .failed(let failure): return (Self.failure(failure), failure)
        case .completed(let bytes):
            guard bytes == writer.bytesWritten else { return (Self.failure(.unavailable), .localIO) }
            guard let current = await authority(for: request.sessionID), current.revision == request.revision else {
                return (.failure("The session changed. Nothing was saved."), .unavailable)
            }
            do throws(AILocalFileError) {
                try await writer.commit(gate: broker.publicationGate, generation: generation, scope: scope)
            } catch {
                switch error {
                case .changed:
                    return (.failure("The destination changed after approval. Nothing was saved."), .localIO)
                case .cancelled: return (.failure("The download was cancelled. Nothing was saved."), .cancelled)
                case .io, .unavailable: return (.failure("Could not write the local file."), .localIO)
                }
            }
            let result = Self.ok([
                "ok": true, "saved_to": .string(file.path), "bytes": .integer(bytes),
                "replaced": .bool(file.replacesExisting),
            ])
            return (result, nil)
        }
    }

    func sshDisconnect(_ a: AIArguments) async -> AIToolResult {
        guard let sessionID = a.uuid("session_id") else { return .failure("session_id is required") }
        guard await dependencies.sessions.disconnect(sessionID: sessionID) else {
            return Self.notFound("session")
        }
        await broker.revoke(sessionID: sessionID)
        return Self.ok(["ok": true, "message": "Session closed."])
    }

    func listSSHSessions(_ a: AIArguments) async -> AIToolResult {
        let sessions = await dependencies.sessions.listSessions()
            .sorted { $0.id.uuidString < $1.id.uuidString }
        return Self.listing(sessions, arguments: a) { session in
            let fields: [String: AIJSONValue] = [
                "session_id": .string(session.id.uuidString), "host": .string(session.hostLabel),
                "state": .string(session.state),
            ]
            return .object(fields.merging(Self.platformFields(session.platform)) { first, _ in first })
        }
    }
}
