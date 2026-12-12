import Foundation

public struct AIToolResult: Sendable, Equatable {
    public var text: String
    public var isError: Bool

    public init(_ text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }

    public static func failure(_ text: String) -> AIToolResult {
        AIToolResult(text, isError: true)
    }
}

struct AIToolFailure: Error, Sendable {
    var result: AIToolResult
}

public actor AIToolExecutor {
    public struct Configuration: Sendable {
        public var maxInlineBytes: Int
        public var maxOutputBytes: Int
        public var approvalTimeout: TimeInterval

        public init(
            maxInlineBytes: Int = 8 * 1024 * 1024,
            maxOutputBytes: Int = 1024 * 1024,
            approvalTimeout: TimeInterval = 180
        ) {
            self.maxInlineBytes = maxInlineBytes
            self.maxOutputBytes = maxOutputBytes
            self.approvalTimeout = approvalTimeout
        }
    }

    private struct SessionGate: Sendable {
        var hostID: UUID
        var policy: AICommandPolicy
        var sessionApproved: Bool
    }

    private enum GateOutcome: Sendable {
        case approved
        case awaiting(AIApprovalRequest)
        case denied(String)
    }

    private final class PendingApproval: Sendable {
        let request: AIApprovalRequest
        let task: Task<AIApprovalDecision, Never>

        init(request: AIApprovalRequest, task: Task<AIApprovalDecision, Never>) {
            self.request = request
            self.task = task
        }
    }

    private let dependencies: AIToolDependencies
    private let configuration: Configuration
    private var pending: [UUID: PendingApproval] = [:]
    private var sessionGates: [UUID: SessionGate] = [:]

    public init(dependencies: AIToolDependencies, configuration: Configuration = Configuration()) {
        self.dependencies = dependencies
        self.configuration = configuration
    }

    // MARK: - Catalogue

    public nonisolated static func toolDescriptors() -> [[String: Any]] {
        [
            [
                "name": "list_hosts",
                "description": "List saved hosts exposed to AI. Hidden hosts never appear.",
                "inputSchema": AIJSON.schemaObject([:]),
            ],
            [
                "name": "get_host",
                "description": "Get one host by id. Hidden hosts report as not found.",
                "inputSchema": AIJSON.schemaObject(
                    ["host_id": AIJSON.str("Host UUID")], required: ["host_id"]),
            ],
            [
                "name": "create_host",
                "description": "Create a host. Credentials cannot be set here; the user adds them in the app.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "label": AIJSON.str("Display name"),
                        "hostname": AIJSON.str("Hostname or IP"),
                        "port": AIJSON.int("SSH port (default 22)"),
                        "username": AIJSON.str("SSH username"),
                        "group_id": AIJSON.str("Optional group UUID"),
                    ], required: ["hostname"]),
            ],
            [
                "name": "update_host",
                "description": "Update a host's non-secret fields (label, hostname, port, username, os, group).",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "host_id": AIJSON.str("Host UUID"),
                        "label": AIJSON.str("Display name"),
                        "hostname": AIJSON.str("Hostname or IP"),
                        "port": AIJSON.int("SSH port"),
                        "username": AIJSON.str("SSH username"),
                        "os": AIJSON.str("Operating system label"),
                        "group_id": AIJSON.str("Group UUID, or empty string to ungroup"),
                    ], required: ["host_id"]),
            ],
            [
                "name": "delete_host",
                "description": "Delete a host.",
                "inputSchema": AIJSON.schemaObject(
                    ["host_id": AIJSON.str("Host UUID")], required: ["host_id"]),
            ],
            [
                "name": "move_host",
                "description": "Move a host into a group, or ungroup it with an empty group_id.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "host_id": AIJSON.str("Host UUID"),
                        "group_id": AIJSON.str("Group UUID, empty to ungroup"),
                    ], required: ["host_id"]),
            ],
            [
                "name": "list_groups",
                "description": "List host groups that contain at least one AI-visible host.",
                "inputSchema": AIJSON.schemaObject([:]),
            ],
            [
                "name": "create_group",
                "description": "Create a host group.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "name": AIJSON.str("Group name"),
                        "symbol": AIJSON.str("Optional SF Symbol name"),
                    ], required: ["name"]),
            ],
            [
                "name": "delete_group",
                "description": "Delete a group. Its hosts become ungrouped.",
                "inputSchema": AIJSON.schemaObject(
                    ["group_id": AIJSON.str("Group UUID")], required: ["group_id"]),
            ],
            [
                "name": "list_port_forwards",
                "description": "List port forwards tied to AI-visible hosts, with live status.",
                "inputSchema": AIJSON.schemaObject([:]),
            ],
            [
                "name": "create_port_forward",
                "description": "Create a port forward through a host.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "name": AIJSON.str("Display name"),
                        "direction": [
                            "type": "string",
                            "enum": ["local_to_remote", "remote_to_local"],
                            "description": "local_to_remote (this Mac listens) or remote_to_local (the server listens)",
                        ],
                        "host_id": AIJSON.str("Host UUID to tunnel through"),
                        "rules": [
                            "type": "array",
                            "description": "Port mappings",
                            "items": AIJSON.schemaObject(
                                [
                                    "listen_port": AIJSON.int("Port bound on the source side"),
                                    "dest_host": AIJSON.str("Destination host (default per direction)"),
                                    "dest_port": AIJSON.int("Destination port"),
                                ], required: ["listen_port", "dest_port"]),
                        ],
                    ], required: ["direction", "host_id", "rules"]),
            ],
            [
                "name": "delete_port_forward",
                "description": "Delete a port forward.",
                "inputSchema": AIJSON.schemaObject(
                    ["forward_id": AIJSON.str("Port-forward UUID")], required: ["forward_id"]),
            ],
            [
                "name": "set_port_forward_enabled",
                "description": "Turn a port forward on or off.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "forward_id": AIJSON.str("Port-forward UUID"),
                        "enabled": AIJSON.bool("On/off"),
                    ], required: ["forward_id", "enabled"]),
            ],
            [
                "name": "ssh_connect",
                "description": "Open an SSH session to a host. Returns a session_id.",
                "inputSchema": AIJSON.schemaObject(
                    ["host_id": AIJSON.str("Host UUID")], required: ["host_id"]),
            ],
            [
                "name": "ssh_run",
                "description": "Run a shell command in an open SSH session. On a confirm-each host the first call returns status 'awaiting_user_approval' with an 'approval_id'; call again with the same command and that approval_id after the user answers in the app.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "session_id": AIJSON.str("Session id from ssh_connect"),
                        "command": AIJSON.str("Shell command"),
                        "approval_id": AIJSON.str("Approval id from a prior 'awaiting_user_approval' result"),
                    ], required: ["session_id", "command"]),
            ],
            [
                "name": "ssh_upload",
                "description": "Upload a file to the host over SFTP. Provide bytes inline via 'content' (UTF-8 text) or 'content_base64', or set 'local_path' to a file path on this Mac. Same approval flow as ssh_run; a local file transfer always needs approval.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "session_id": AIJSON.str("Session id from ssh_connect"),
                        "remote_path": AIJSON.str("Absolute destination path on the server"),
                        "content": AIJSON.str("File contents as UTF-8 text (use this OR content_base64 OR local_path)"),
                        "content_base64": AIJSON.str("File contents as base64, for binary files"),
                        "local_path": AIJSON.str("Local file path to read from"),
                        "approval_id": AIJSON.str("Approval id from a prior 'awaiting_user_approval' result"),
                    ], required: ["session_id", "remote_path"]),
            ],
            [
                "name": "ssh_download",
                "description": "Download a file from the host over SFTP. Omit 'local_path' to get contents back inline (text when valid UTF-8, else base64). Set 'local_path' to save to that path on this Mac; a local file transfer always needs approval. Same approval flow as ssh_run.",
                "inputSchema": AIJSON.schemaObject(
                    [
                        "session_id": AIJSON.str("Session id from ssh_connect"),
                        "remote_path": AIJSON.str("Absolute path of the file on the server"),
                        "local_path": AIJSON.str("Optional local path to save to; omit to return contents inline"),
                        "approval_id": AIJSON.str("Approval id from a prior 'awaiting_user_approval' result"),
                    ], required: ["session_id", "remote_path"]),
            ],
            [
                "name": "ssh_disconnect",
                "description": "Close an SSH session.",
                "inputSchema": AIJSON.schemaObject(
                    ["session_id": AIJSON.str("Session id")], required: ["session_id"]),
            ],
            [
                "name": "list_ssh_sessions",
                "description": "List open AI SSH sessions.",
                "inputSchema": AIJSON.schemaObject([:]),
            ],
        ]
    }

    public func callTool(name: String, arguments: Data?) async -> AIToolResult {
        let dict: [String: Any]
        if let arguments, !arguments.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: arguments),
                  let object = parsed as? [String: Any] else {
                return .failure("arguments must be an object")
            }
            dict = object
        } else {
            dict = [:]
        }
        return await dispatch(name: name, arguments: dict)
    }

    private func dispatch(name: String, arguments: [String: Any]) async -> AIToolResult {
        switch name {
        case "list_hosts": return await listHosts()
        case "get_host": return await getHost(arguments)
        case "create_host": return await createHost(arguments)
        case "update_host": return await updateHost(arguments)
        case "delete_host": return await deleteHost(arguments)
        case "move_host": return await moveHost(arguments)
        case "list_groups": return await listGroups()
        case "create_group": return await createGroup(arguments)
        case "delete_group": return await deleteGroup(arguments)
        case "list_port_forwards": return await listPortForwards()
        case "create_port_forward": return await createPortForward(arguments)
        case "delete_port_forward": return await deletePortForward(arguments)
        case "set_port_forward_enabled": return await setPortForwardEnabled(arguments)
        case "ssh_connect": return await sshConnect(arguments)
        case "ssh_run": return await sshRun(arguments)
        case "ssh_upload": return await sshUpload(arguments)
        case "ssh_download": return await sshDownload(arguments)
        case "ssh_disconnect": return await sshDisconnect(arguments)
        case "list_ssh_sessions": return await listSSHSessions()
        default: return .failure("Unknown tool: \(name)")
        }
    }

    // MARK: - Hosts and groups

    private func visibleHosts() async throws -> [AIHost] {
        try await dependencies.hosts.listHosts().filter { $0.exposedToAI }.sorted { $0.label < $1.label }
    }

    private func visibleHost(id: UUID) async throws -> AIHost? {
        guard let host = try await dependencies.hosts.getHost(id: id), host.exposedToAI else { return nil }
        return host
    }

    private func encode(_ host: AIHost) -> [String: Any] {
        [
            "id": host.id.uuidString,
            "label": host.label,
            "hostname": host.hostname,
            "port": host.port,
            "username": host.username,
            "group_id": host.groupID?.uuidString as Any? ?? NSNull(),
            "group": host.groupName as Any? ?? NSNull(),
            "os": host.operatingSystem.isEmpty ? "unknown" : host.operatingSystem,
            "command_policy": host.commandPolicy == .confirmEach ? "confirm_each" : "auto_run",
        ]
    }

    private func listHosts() async -> AIToolResult {
        do {
            return AIToolResult(AIJSON.encode(try await visibleHosts().map(encode)))
        } catch {
            return .failure("Could not list hosts.")
        }
    }

    private func getHost(_ a: [String: Any]) async -> AIToolResult {
        guard let id = AIJSON.uuid(a, "host_id") else { return .failure("host_id is required") }
        do {
            guard let host = try await visibleHost(id: id) else { return .failure("host not found") }
            return AIToolResult(AIJSON.encode(encode(host)))
        } catch {
            return .failure("Could not read host.")
        }
    }

    private func resolveGroupID(_ a: [String: Any]) async throws(AIToolFailure) -> UUID? {
        guard let raw = a["group_id"] as? String else { return nil }
        guard !raw.isEmpty else { return nil }
        guard let id = UUID(uuidString: raw) else {
            throw AIToolFailure(result: .failure("group not found"))
        }
        do {
            let groups = try await dependencies.groups.listGroups()
            guard groups.contains(where: { $0.id == id }) else {
                throw AIToolFailure(result: .failure("group not found"))
            }
            return id
        } catch let failure as AIToolFailure {
            throw failure
        } catch {
            throw AIToolFailure(result: .failure("Could not read groups."))
        }
    }

    private func createHost(_ a: [String: Any]) async -> AIToolResult {
        guard let hostname = AIValidation.hostname(AIJSON.string(a, "hostname") ?? "") else {
            return .failure("hostname is required and must not contain control characters")
        }
        let portValue = a["port"] == nil ? AIValidation.defaultSSHPort : AIJSON.int(a, "port")
        guard let portValue, let port = AIValidation.port(portValue) else {
            return .failure("port must be between 1 and 65535")
        }
        guard let username = AIValidation.username(AIJSON.string(a, "username") ?? "") else {
            return .failure("username must not contain control characters")
        }
        let groupID: UUID?
        do {
            groupID = try await resolveGroupID(a)
        } catch let failure as AIToolFailure {
            return failure.result
        } catch {
            return .failure("Could not read groups.")
        }
        do {
            let created = try await dependencies.hosts.createHost(AINewHost(
                label: AIJSON.string(a, "label") ?? "",
                hostname: hostname,
                port: port,
                username: username,
                groupID: groupID
            ))
            return AIToolResult(AIJSON.encode(encode(created)))
        } catch {
            return .failure("Could not create host.")
        }
    }

    private func updateHost(_ a: [String: Any]) async -> AIToolResult {
        guard let id = AIJSON.uuid(a, "host_id") else { return .failure("host_id is required") }
        do {
            guard try await visibleHost(id: id) != nil else { return .failure("host not found") }
            var edit = AIHostEdit()
            if let value = AIJSON.string(a, "label") { edit.label = value }
            if let value = AIJSON.string(a, "hostname") {
                guard let valid = AIValidation.hostname(value) else {
                    return .failure("hostname must not be empty or contain control characters")
                }
                edit.hostname = valid
            }
            if a["port"] != nil {
                guard let raw = AIJSON.int(a, "port"), let valid = AIValidation.port(raw) else {
                    return .failure("port must be between 1 and 65535")
                }
                edit.port = valid
            }
            if let value = AIJSON.string(a, "username") {
                guard let valid = AIValidation.username(value) else {
                    return .failure("username must not contain control characters")
                }
                edit.username = valid
            }
            if let value = AIJSON.string(a, "os") { edit.operatingSystem = value }
            if a["group_id"] != nil {
                if let raw = a["group_id"] as? String, !raw.isEmpty {
                    guard let groupID = UUID(uuidString: raw) else { return .failure("group not found") }
                    let groups = try await dependencies.groups.listGroups()
                    guard groups.contains(where: { $0.id == groupID }) else {
                        return .failure("group not found")
                    }
                    edit.groupID = .some(groupID)
                } else if (a["group_id"] as? String) != nil {
                    edit.groupID = .some(nil)
                } else {
                    return .failure("group not found")
                }
            }
            guard let updated = try await dependencies.hosts.updateHost(id: id, edit: edit) else {
                return .failure("host not found")
            }
            return AIToolResult(AIJSON.encode(encode(updated)))
        } catch {
            return .failure("Could not update host.")
        }
    }

    private func deleteHost(_ a: [String: Any]) async -> AIToolResult {
        guard let id = AIJSON.uuid(a, "host_id") else { return .failure("host_id is required") }
        do {
            guard try await visibleHost(id: id) != nil else { return .failure("host not found") }
            guard try await dependencies.hosts.deleteHost(id: id) else {
                return .failure("host not found")
            }
            return AIToolResult(AIJSON.encode(["ok": true, "message": "Host deleted."]))
        } catch {
            return .failure("Could not delete host.")
        }
    }

    private func moveHost(_ a: [String: Any]) async -> AIToolResult {
        guard let id = AIJSON.uuid(a, "host_id") else { return .failure("host_id is required") }
        let groupID: UUID?
        if let raw = a["group_id"] as? String, !raw.isEmpty {
            guard let parsed = UUID(uuidString: raw) else { return .failure("group not found") }
            do {
                let groups = try await dependencies.groups.listGroups()
                guard groups.contains(where: { $0.id == parsed }) else {
                    return .failure("group not found")
                }
            } catch {
                return .failure("Could not read groups.")
            }
            groupID = parsed
        } else if a["group_id"] == nil || (a["group_id"] as? String) != nil {
            groupID = nil
        } else {
            return .failure("group not found")
        }
        do {
            guard let moved = try await dependencies.hosts.moveHost(id: id, groupID: groupID) else {
                return .failure("host not found")
            }
            guard moved.exposedToAI else { return .failure("host not found") }
            return AIToolResult(AIJSON.encode(encode(moved)))
        } catch {
            return .failure("Could not move host.")
        }
    }

    private func listGroups() async -> AIToolResult {
        do {
            let hosts = try await visibleHosts()
            var counts: [UUID: Int] = [:]
            for host in hosts {
                guard let groupID = host.groupID else { continue }
                counts[groupID, default: 0] += 1
            }
            let groups = try await dependencies.groups.listGroups()
                .filter { counts[$0.id, default: 0] > 0 }
                .sorted { $0.name < $1.name }
            return AIToolResult(AIJSON.encode(groups.map { group in
                ["id": group.id.uuidString, "name": group.name,
                 "symbol": group.symbol, "host_count": counts[group.id, default: 0]] as [String: Any]
            }))
        } catch {
            return .failure("Could not list groups.")
        }
    }

    private func createGroup(_ a: [String: Any]) async -> AIToolResult {
        guard let name = AIJSON.string(a, "name")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return .failure("name is required")
        }
        do {
            let created = try await dependencies.groups.createGroup(AINewGroup(
                name: name, symbol: AIJSON.string(a, "symbol") ?? "folder.fill"))
            return AIToolResult(AIJSON.encode(
                ["id": created.id.uuidString, "name": created.name, "symbol": created.symbol]))
        } catch {
            return .failure("Could not create group.")
        }
    }

    private func deleteGroup(_ a: [String: Any]) async -> AIToolResult {
        guard let id = AIJSON.uuid(a, "group_id") else { return .failure("group_id is required") }
        do {
            guard try await dependencies.groups.deleteGroup(id: id) else {
                return .failure("group not found")
            }
            return AIToolResult(AIJSON.encode(["ok": true, "message": "Group deleted."]))
        } catch {
            return .failure("Could not delete group.")
        }
    }

    // MARK: - Port forwards

    private func encode(_ forward: AIForward) -> [String: Any] {
        [
            "id": forward.id.uuidString,
            "name": forward.name,
            "direction": forward.direction.wireValue,
            "host_id": forward.hostID.uuidString,
            "enabled": forward.enabled,
            "status": forward.status,
            "rules": forward.rules.map { rule in
                ["listen_port": rule.listenPort, "dest_host": rule.destHost,
                 "dest_port": rule.destPort] as [String: Any]
            },
        ]
    }

    private func visibleForwardMap() async throws -> (forwards: [AIForward], hosts: [UUID: AIHost]) {
        let hosts = try await dependencies.hosts.listHosts()
        let visible = Dictionary(uniqueKeysWithValues: hosts.filter { $0.exposedToAI }.map { ($0.id, $0) })
        let forwards = try await dependencies.forwards.listForwards()
            .filter { visible[$0.hostID] != nil }
            .sorted { $0.name < $1.name }
        return (forwards, visible)
    }

    private func listPortForwards() async -> AIToolResult {
        do {
            return AIToolResult(AIJSON.encode(try await visibleForwardMap().forwards.map(encode)))
        } catch {
            return .failure("Could not list port forwards.")
        }
    }

    private func createPortForward(_ a: [String: Any]) async -> AIToolResult {
        guard let directionText = AIJSON.string(a, "direction"),
              let direction = AIForwardDirection.parse(directionText) else {
            return .failure("direction must be local_to_remote or remote_to_local")
        }
        guard let hostID = AIJSON.uuid(a, "host_id") else { return .failure("host_id is required") }
        do {
            guard try await visibleHost(id: hostID) != nil else { return .failure("host not found") }
            guard let ruleDicts = a["rules"] as? [[String: Any]], !ruleDicts.isEmpty else {
                return .failure("rules must be a non-empty array")
            }
            var rules: [AIForwardRule] = []
            for dict in ruleDicts {
                guard let listen = AIJSON.int(dict, "listen_port"), let dest = AIJSON.int(dict, "dest_port"),
                      AIValidation.port(listen) != nil, AIValidation.port(dest) != nil else {
                    return .failure("each rule needs a valid listen_port and dest_port (1-65535)")
                }
                let destHost = AIJSON.string(dict, "dest_host") ?? ""
                rules.append(AIForwardRule(
                    listenPort: listen,
                    destHost: destHost.isEmpty ? direction.defaultDestHost : destHost,
                    destPort: dest))
            }
            let created = try await dependencies.forwards.createForward(AINewForward(
                name: AIJSON.string(a, "name") ?? "",
                direction: direction,
                hostID: hostID,
                rules: rules))
            return AIToolResult(AIJSON.encode(encode(created)))
        } catch {
            return .failure("Could not create port forward.")
        }
    }

    private func deletePortForward(_ a: [String: Any]) async -> AIToolResult {
        guard let id = AIJSON.uuid(a, "forward_id") else { return .failure("forward_id is required") }
        do {
            let (forwards, _) = try await visibleForwardMap()
            guard forwards.contains(where: { $0.id == id }) else {
                return .failure("port forward not found")
            }
            guard try await dependencies.forwards.deleteForward(id: id) else {
                return .failure("port forward not found")
            }
            return AIToolResult(AIJSON.encode(["ok": true, "message": "Port forward deleted."]))
        } catch {
            return .failure("Could not delete port forward.")
        }
    }

    private func setPortForwardEnabled(_ a: [String: Any]) async -> AIToolResult {
        guard let id = AIJSON.uuid(a, "forward_id") else { return .failure("forward_id is required") }
        guard let enabled = AIJSON.bool(a, "enabled") else {
            return .failure("enabled must be a boolean")
        }
        do {
            let (forwards, _) = try await visibleForwardMap()
            guard forwards.contains(where: { $0.id == id }) else {
                return .failure("port forward not found")
            }
            guard let updated = try await dependencies.forwards.setForwardEnabled(id: id, enabled: enabled) else {
                return .failure("port forward not found")
            }
            return AIToolResult(AIJSON.encode(encode(updated)))
        } catch {
            return .failure("Could not update port forward.")
        }
    }

    // MARK: - Sessions

    private func sessionGate(for sessionID: UUID) async -> SessionGate? {
        if let gate = sessionGates[sessionID] { return gate }
        let sessions = await dependencies.sessions.listSessions()
        guard let info = sessions.first(where: { $0.id == sessionID }) else { return nil }
        guard let host = try? await visibleHost(id: info.hostID) else { return nil }
        let gate = SessionGate(hostID: info.hostID, policy: host.commandPolicy, sessionApproved: false)
        sessionGates[sessionID] = gate
        return gate
    }

    private func followUpID(approvalID: UUID?, sessionID: UUID, descriptor: String) -> UUID? {
        if let approvalID, let entry = pending[approvalID], entry.request.sessionID == sessionID {
            return approvalID
        }
        return pending.values.first {
            $0.request.sessionID == sessionID && $0.request.descriptor == descriptor
        }?.request.id
    }

    private func waitForDecision(_ id: UUID) async -> AIApprovalDecision? {
        guard let entry = pending[id] else { return nil }
        defer { pending[id] = nil }
        let nanoseconds = max(UInt64(max(configuration.approvalTimeout, 0) * 1_000_000_000), 1)
        let arbiter = ApprovalArbiter()
        let waiter = Task {
            await arbiter.complete(with: entry.task.value)
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            waiter.cancel()
            await arbiter.complete(with: nil)
        }
        defer { timer.cancel() }
        let decision = await arbiter.decision
        waiter.cancel()
        return decision
    }

    private actor ApprovalArbiter {
        private var continuation: CheckedContinuation<AIApprovalDecision?, Never>?
        private var settled = false

        var decision: AIApprovalDecision? {
            get async {
                await withCheckedContinuation { self.continuation = $0 }
            }
        }

        func complete(with value: AIApprovalDecision?) {
            guard !settled else { return }
            settled = true
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    private func gate(
        sessionID: UUID, host: AIHost, descriptor: String, kind: AIApprovalKind,
        approvalID: UUID?, forceApproval: Bool
    ) async -> GateOutcome {
        var gate = sessionGates[sessionID] ?? SessionGate(
            hostID: host.id, policy: host.commandPolicy, sessionApproved: false)
        sessionGates[sessionID] = gate
        if gate.sessionApproved, !forceApproval { return .approved }
        if gate.policy == .autoRun, !forceApproval { return .approved }
        if let existing = followUpID(approvalID: approvalID, sessionID: sessionID, descriptor: descriptor) {
            switch await waitForDecision(existing) {
            case .allowOnce:
                return .approved
            case .allowSession:
                gate.sessionApproved = true
                sessionGates[sessionID] = gate
                return .approved
            case .reject:
                return .denied("The user rejected the request.")
            case nil:
                return .denied("Approval timed out with no answer from the user.")
            }
        }
        let request = AIApprovalRequest(hostLabel: host.label, kind: kind)
        let approvals = dependencies.approvals
        pending[request.id] = PendingApproval(
            request: request,
            task: Task { await approvals.requestApproval(request) })
        return .awaiting(request)
    }

    private func awaitingResult(_ request: AIApprovalRequest, message: String, extra: [String: Any] = [:]) -> AIToolResult {
        var payload: [String: Any] = [
            "status": "awaiting_user_approval",
            "message": message,
            "approval_id": request.id.uuidString,
        ]
        for (key, value) in extra { payload[key] = value }
        return AIToolResult(AIJSON.encode(payload))
    }

    private func capOutput(_ text: String) -> String {
        let bytes = text.utf8.count
        guard bytes > configuration.maxOutputBytes else { return text }
        var prefix = text
        while prefix.utf8.count > configuration.maxOutputBytes { prefix.removeLast() }
        let shown = prefix.utf8.count
        return prefix + "\n[output truncated: showing \(shown) of \(bytes) bytes]"
    }

    private func sshConnect(_ a: [String: Any]) async -> AIToolResult {
        guard let hostID = AIJSON.uuid(a, "host_id") else { return .failure("host_id is required") }
        do {
            guard let host = try await visibleHost(id: hostID) else { return .failure("host not found") }
            let info: AISessionInfo
            do {
                info = try await dependencies.sessions.connect(hostID: hostID)
            } catch {
                return AIToolResult(AIJSON.encode([
                    "connected": false,
                    "error": dependencies.redactor.redact("\(error)"),
                ]), isError: true)
            }
            sessionGates[info.id] = SessionGate(
                hostID: hostID, policy: host.commandPolicy, sessionApproved: false)
            return AIToolResult(AIJSON.encode([
                "session_id": info.id.uuidString,
                "connected": true,
                "state": info.state,
            ]))
        } catch {
            return .failure("Could not open session.")
        }
    }

    private func sshRun(_ a: [String: Any]) async -> AIToolResult {
        guard let sessionID = AIJSON.uuid(a, "session_id") else { return .failure("session_id is required") }
        guard let command = AIJSON.string(a, "command"), !command.isEmpty else {
            return .failure("command is required")
        }
        guard let gate = await sessionGate(for: sessionID) else { return .failure("session not found") }
        do {
            guard let host = try await visibleHost(id: gate.hostID) else {
                return .failure("session not found")
            }
            switch await self.gate(
                sessionID: sessionID, host: host, descriptor: command,
                kind: .command(sessionID: sessionID, command: command),
                approvalID: (a["approval_id"] as? String).flatMap(UUID.init), forceApproval: false) {
            case .awaiting(let request):
                return awaitingResult(request, message: "Waiting for the user to approve the command in the app.",
                                      extra: ["command": command])
            case .denied(let message):
                return .failure(message)
            case .approved:
                break
            }
            let result: AICommandOutput
            do {
                result = try await dependencies.sessions.run(sessionID: sessionID, command: command)
            } catch {
                return .failure(dependencies.redactor.redact("Command failed: \(error)"))
            }
            let output = capOutput(dependencies.redactor.redact(result.output))
            var payload: [String: Any] = ["output": output, "is_error": result.isError]
            payload["exit_code"] = result.exitCode as Any? ?? NSNull()
            return AIToolResult(AIJSON.encode(payload), isError: result.isError)
        } catch {
            return .failure("Could not run command.")
        }
    }

    private enum TransferSource: Sendable {
        case inline([UInt8])
        case localFile(path: String, bytes: [UInt8])
    }

    private func readTransferSource(_ a: [String: Any]) throws(AIToolFailure) -> TransferSource {
        let hasContent = (a["content"] as? String) != nil
        let hasBase64 = (a["content_base64"] as? String) != nil
        let hasLocal = (a["local_path"] as? String) != nil
        let provided = [hasContent, hasBase64, hasLocal].filter { $0 }.count
        guard provided == 1 else {
            throw AIToolFailure(result: .failure(
                "Provide exactly one of 'content', 'content_base64', or 'local_path'."))
        }
        if let text = a["content"] as? String {
            let bytes = Array(text.utf8)
            guard bytes.count <= configuration.maxInlineBytes else {
                throw AIToolFailure(result: .failure(
                    "File exceeds the \(configuration.maxInlineBytes)-byte transfer limit."))
            }
            return .inline(bytes)
        }
        if let encoded = a["content_base64"] as? String {
            guard let data = Data(base64Encoded: encoded) else {
                throw AIToolFailure(result: .failure("content_base64 is not valid base64"))
            }
            guard data.count <= configuration.maxInlineBytes else {
                throw AIToolFailure(result: .failure(
                    "File exceeds the \(configuration.maxInlineBytes)-byte transfer limit."))
            }
            return .inline([UInt8](data))
        }
        let path = (a["local_path"] as? String) ?? ""
        guard !path.isEmpty else {
            throw AIToolFailure(result: .failure("local_path must not be empty"))
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return .localFile(path: path, bytes: [UInt8](data))
        } catch {
            throw AIToolFailure(result: .failure(
                "Could not read the local file: \(error.localizedDescription)"))
        }
    }

    private func sshUpload(_ a: [String: Any]) async -> AIToolResult {
        guard let sessionID = AIJSON.uuid(a, "session_id") else { return .failure("session_id is required") }
        guard let remotePath = AIValidation.remotePath(AIJSON.string(a, "remote_path") ?? "") else {
            return .failure("remote_path is required")
        }
        let source: TransferSource
        do {
            source = try readTransferSource(a)
        } catch let failure as AIToolFailure {
            return failure.result
        } catch {
            return .failure("Could not read transfer source.")
        }
        let (bytes, sourceLabel, localPath, forceApproval): ([UInt8], String, String?, Bool)
        switch source {
        case .inline(let data): (bytes, sourceLabel, localPath, forceApproval) = (data, "inline", nil, false)
        case .localFile(let path, let data): (bytes, sourceLabel, localPath, forceApproval) = (data, path, path, true)
        }
        guard let gate = await sessionGate(for: sessionID) else { return .failure("session not found") }
        do {
            guard let host = try await visibleHost(id: gate.hostID) else {
                return .failure("session not found")
            }
            let descriptor = "sftp put \(sourceLabel) -> \(remotePath)"
            switch await self.gate(
                sessionID: sessionID, host: host, descriptor: descriptor,
                kind: .transfer(sessionID: sessionID, detail: descriptor, localPath: localPath),
                approvalID: (a["approval_id"] as? String).flatMap(UUID.init), forceApproval: forceApproval) {
            case .awaiting(let request):
                return awaitingResult(request, message: "Waiting for the user to approve the upload in the app.")
            case .denied(let message):
                return .failure(message)
            case .approved:
                break
            }
            let count: Int
            do {
                count = try await dependencies.transfers.upload(
                    sessionID: sessionID, remotePath: remotePath, contents: bytes)
            } catch {
                return .failure(dependencies.redactor.redact("Upload failed: \(error)"))
            }
            return AIToolResult(AIJSON.encode(
                ["ok": true, "remote_path": remotePath, "bytes": count]))
        } catch {
            return .failure("Could not upload file.")
        }
    }

    private func sshDownload(_ a: [String: Any]) async -> AIToolResult {
        guard let sessionID = AIJSON.uuid(a, "session_id") else { return .failure("session_id is required") }
        guard let remotePath = AIValidation.remotePath(AIJSON.string(a, "remote_path") ?? "") else {
            return .failure("remote_path is required")
        }
        let localPath: String?
        if let raw = a["local_path"] as? String, !raw.isEmpty {
            localPath = raw
        } else if a["local_path"] == nil {
            localPath = nil
        } else {
            return .failure("local_path must not be empty")
        }
        guard let gate = await sessionGate(for: sessionID) else { return .failure("session not found") }
        do {
            guard let host = try await visibleHost(id: gate.hostID) else {
                return .failure("session not found")
            }
            let descriptor = localPath.map { "sftp get \(remotePath) -> \($0)" }
                ?? "sftp get \(remotePath)"
            switch await self.gate(
                sessionID: sessionID, host: host, descriptor: descriptor,
                kind: .transfer(sessionID: sessionID, detail: descriptor, localPath: localPath),
                approvalID: (a["approval_id"] as? String).flatMap(UUID.init),
                forceApproval: localPath != nil) {
            case .awaiting(let request):
                return awaitingResult(request, message: "Waiting for the user to approve the download in the app.")
            case .denied(let message):
                return .failure(message)
            case .approved:
                break
            }
            let bytes: [UInt8]
            do {
                bytes = try await dependencies.transfers.download(
                    sessionID: sessionID, remotePath: remotePath,
                    maxBytes: localPath == nil ? configuration.maxInlineBytes : nil)
            } catch {
                return .failure(dependencies.redactor.redact("Download failed: \(error)"))
            }
            if let localPath {
                do {
                    let url = URL(fileURLWithPath: localPath)
                    if let parent = url.deletingLastPathComponent().path as String?, !parent.isEmpty {
                        try FileManager.default.createDirectory(
                            atPath: parent, withIntermediateDirectories: true)
                    }
                    try Data(bytes).write(to: url, options: .atomic)
                } catch {
                    return .failure("Could not save the file: \(error.localizedDescription)")
                }
                return AIToolResult(AIJSON.encode(
                    ["ok": true, "saved_to": localPath, "bytes": bytes.count]))
            }
            if let text = AIToolExecutor.text(bytes) {
                return AIToolResult(AIJSON.encode(
                    ["content": text, "encoding": "utf8", "bytes": bytes.count]))
            }
            return AIToolResult(AIJSON.encode(
                ["content_base64": Data(bytes).base64EncodedString(),
                 "encoding": "base64", "bytes": bytes.count]))
        } catch {
            return .failure("Could not download file.")
        }
    }

    nonisolated static func text(_ bytes: [UInt8]) -> String? {
        guard !bytes.contains(0) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    private func sshDisconnect(_ a: [String: Any]) async -> AIToolResult {
        guard let sessionID = AIJSON.uuid(a, "session_id") else { return .failure("session_id is required") }
        if sessionGates[sessionID] == nil {
            let sessions = await dependencies.sessions.listSessions()
            guard sessions.contains(where: { $0.id == sessionID }) else {
                return .failure("session not found")
            }
        }
        do {
            try await dependencies.sessions.disconnect(sessionID: sessionID)
        } catch {
            return .failure("Could not close session.")
        }
        sessionGates[sessionID] = nil
        return AIToolResult(AIJSON.encode(["ok": true, "message": "Session closed."]))
    }

    private func listSSHSessions() async -> AIToolResult {
        let sessions = await dependencies.sessions.listSessions()
        var visible: [UUID: Bool] = [:]
        var rows: [[String: Any]] = []
        for session in sessions {
            let isVisible: Bool
            if let cached = visible[session.hostID] {
                isVisible = cached
            } else {
                let host = try? await visibleHost(id: session.hostID)
                isVisible = host != nil
                visible[session.hostID] = isVisible
            }
            guard isVisible else { continue }
            rows.append(["session_id": session.id.uuidString, "host": session.hostLabel,
                         "state": session.state])
        }
        return AIToolResult(AIJSON.encode(rows))
    }
}
