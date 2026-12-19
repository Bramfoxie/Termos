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

enum AIToolCallOutcome: Sendable, Equatable {
    case result(AIToolResult)
    /// The tool is unknown or its arguments do not satisfy the schema. Nothing was called.
    case invalidParams(String)
}

/// Runs the 21 tools. Every tool validates its arguments against its schema first, then makes
/// one call into the app. Whatever needs approval goes through the approval broker before the
/// call that acts.
public final class AIToolExecutor: Sendable {
    public struct Configuration: Sendable {
        public static let hardInlineBytes = 8 * 1024 * 1024

        /// Largest inline transfer in bytes, at most 8 MiB.
        public let maxInlineBytes: Int
        /// Largest command output in UTF-8 bytes, subject to the HTTP result budget.
        public let maxOutputBytes: Int
        /// Seconds an approval stays valid, counted from the moment its card is created.
        public let approvalTimeout: TimeInterval
        /// Seconds a call waits for a local file transfer before it returns and leaves the
        /// transfer running. Kept below the request limits of MCP clients, which start at 60 s.
        public let transferWait: TimeInterval

        public static let maxTransferWait: TimeInterval = 45

        /// Out-of-range and non-finite values are replaced by the nearest valid value.
        public init(
            maxInlineBytes: Int = Configuration.hardInlineBytes,
            maxOutputBytes: Int = 1024 * 1024,
            approvalTimeout: TimeInterval = 180,
            transferWait: TimeInterval = 30
        ) {
            self.maxInlineBytes = min(max(maxInlineBytes, 1), Self.hardInlineBytes)
            self.maxOutputBytes = min(max(maxOutputBytes, AIOutputCollector.minimumLimit), 16 * 1024 * 1024)
            self.approvalTimeout = approvalTimeout.isFinite ? min(max(approvalTimeout, 1), 3600) : 180
            self.transferWait = transferWait.isFinite ? min(max(transferWait, 0), Self.maxTransferWait) : 30
        }
    }

    static let maxResultWireBytes = 32 * 1024 * 1024
    // A control byte can take seven bytes in the nested JSON result.
    static let maxCommandOutputForWire = (maxResultWireBytes - AIHTTPParser.maxBodyBytes - 4096) / 7

    let dependencies: AIToolDependencies
    let configuration: Configuration
    let broker: AIApprovalBroker
    let clock: any AIClock
    let jobs = AITransferJobs()
    let sessionOwner = UUID()

    public init(
        dependencies: AIToolDependencies,
        configuration: Configuration = Configuration(),
        clock: any AIClock = AISystemClock()
    ) {
        self.dependencies = dependencies
        self.configuration = configuration
        self.clock = clock
        broker = AIApprovalBroker(
            gate: dependencies.approvals, clock: clock, timeout: .seconds(configuration.approvalTimeout))
    }

    /// Settles every pending approval of the host and ends its session grants. Call it when the
    /// host is hidden from AI or its command policy changes.
    public func revoke(hostID: UUID) async { await broker.revoke(hostID: hostID) }

    public func revoke(sessionID: UUID) async { await broker.revoke(sessionID: sessionID) }

    /// Settles every waiter, drops every grant, refuses further approvals and stops the
    /// transfers that outlived their calls.
    public func shutdown() async {
        await broker.shutdown()
        await jobs.shutdown()
    }

    func call(name: String, arguments: AIJSONValue?) async -> AIToolCallOutcome {
        guard let schema = AIToolCatalogue.schema(named: name) else {
            return .invalidParams("Unknown tool: \(name.prefix(64))")
        }
        let validated: AIArguments
        do throws(AIArgumentError) {
            validated = try schema.validate(arguments)
        } catch {
            return .invalidParams(error.message)
        }
        return .result(await run(name, validated))
    }

    private func run(_ name: String, _ a: AIArguments) async -> AIToolResult {
        guard !Task.isCancelled else { return .failure("The request was cancelled.") }
        switch name {
        case "list_hosts": return await listHosts(a)
        case "get_host": return await getHost(a)
        case "create_host": return await createHost(a)
        case "update_host": return await updateHost(a)
        case "delete_host": return await deleteHost(a)
        case "move_host": return await moveHost(a)
        case "list_groups": return await listGroups(a)
        case "create_group": return await createGroup(a)
        case "delete_group": return await deleteGroup(a)
        case "list_port_forwards": return await listPortForwards(a)
        case "create_port_forward": return await createPortForward(a)
        case "delete_port_forward": return await deletePortForward(a)
        case "set_port_forward_enabled": return await setPortForwardEnabled(a)
        case "ssh_connect": return await sshConnect(a)
        case "ssh_run": return await sshRun(a)
        case "ssh_upload": return await sshUpload(a)
        case "ssh_download": return await sshDownload(a)
        case "ssh_transfer_status": return await sshTransferStatus(a)
        case "ssh_transfer_cancel": return await sshTransferCancel(a)
        case "ssh_disconnect": return await sshDisconnect(a)
        case "list_ssh_sessions": return await listSSHSessions(a)
        default: return .failure("Unknown tool: \(name.prefix(64))")
        }
    }

    static func ok(_ value: AIJSONValue) -> AIToolResult {
        guard let encoded = value.encoded(maxBytes: maxResultWireBytes / 2) else {
            return .failure("Result exceeds the response byte limit.")
        }
        return AIToolResult(String(decoding: encoded, as: UTF8.self))
    }

    static func listing<Item>(_ items: [Item], arguments: AIArguments, encode: (Item) -> AIJSONValue) -> AIToolResult {
        let first = min(arguments.integer("offset") ?? 0, items.count)
        let limit = arguments.integer("limit") ?? 100
        var remaining = 256 * 1024
        var result: [AIJSONValue] = []
        var next = first
        while next < items.count, result.count < limit {
            var value = encode(items[next])
            guard let data = value.encoded(maxBytes: 256 * 1024 - 8) else {
                value = ["truncated": true, "message": "Item exceeds the listing byte limit."]
                let bytes = value.encoded().count + 1
                guard bytes < remaining else { break }
                remaining -= bytes
                result.append(value)
                next += 1
                continue
            }
            guard data.count < remaining else { break }
            remaining -= data.count + 1
            result.append(value)
            next += 1
        }
        let more = next < items.count
        guard more || arguments.has("offset") || arguments.has("limit") else { return ok(.array(result)) }
        return ok([
            "items": .array(result), "truncated": .bool(more),
            "next_offset": more ? .integer(Int64(next)) : .null,
        ])
    }

    static func failure(_ failure: AIServiceFailure) -> AIToolResult { .failure(failure.message) }

    static func notFound(_ what: String) -> AIToolResult { .failure("\(what) not found") }

    // MARK: Hosts and groups

    /// `platform` is posix, windows or unknown. `shell` names what runs commands: posix for
    /// the login shell of a Unix-like host, cmd, powershell or pwsh on Windows, else unknown.
    static func platformFields(_ platform: AIRemotePlatform?) -> [String: AIJSONValue] {
        [
            "platform": .string(platform?.family.rawValue ?? "unknown"),
            "shell": .string(platform?.shell?.rawValue ?? "unknown"),
        ]
    }

    static func encode(_ host: AIHost) -> AIJSONValue {
        let fields: [String: AIJSONValue] = [
            "id": .string(host.id.uuidString),
            "label": .string(host.label),
            "hostname": .string(host.hostname),
            "port": .integer(Int64(host.port)),
            "username": .string(host.username),
            "auth_method": .string(host.authMethod.rawValue),
            "group_id": host.groupID.map { .string($0.uuidString) } ?? .null,
            "group": host.groupName.map { .string($0) } ?? .null,
            "section_id": host.sectionID.map { .string($0.uuidString) } ?? .null,
            "section": host.sectionName.map { .string($0) } ?? .null,
            "os": .string(host.operatingSystem.isEmpty ? "unknown" : host.operatingSystem),
            "command_policy": .string(host.commandPolicy == .confirmEach ? "confirm_each" : "auto_run"),
        ]
        return .object(fields.merging(platformFields(host.platform)) { first, _ in first })
    }

    private func listHosts(_ a: AIArguments) async -> AIToolResult {
        do throws(AIServiceFailure) {
            let hosts = try await dependencies.hosts.listHosts()
                .sorted { ($0.label, $0.id.uuidString) < ($1.label, $1.id.uuidString) }
            return Self.listing(hosts, arguments: a, encode: Self.encode)
        } catch {
            return Self.failure(error)
        }
    }

    private func getHost(_ a: AIArguments) async -> AIToolResult {
        guard let id = a.uuid("host_id") else { return .failure("host_id is required") }
        do throws(AIServiceFailure) {
            guard let host = try await dependencies.hosts.host(id: id) else { return Self.notFound("host") }
            return Self.ok(Self.encode(host))
        } catch {
            return Self.failure(error)
        }
    }

    private static func groupChange(_ a: AIArguments) -> AIGroupChange {
        guard let raw = a.string("group_id") else { return .unchanged }
        return UUID(uuidString: raw).map(AIGroupChange.group) ?? .ungroup
    }

    private static func sectionChange(_ a: AIArguments) -> AISectionChange {
        guard let raw = a.string("section_id") else { return .unchanged }
        return UUID(uuidString: raw).map(AISectionChange.section) ?? .clear
    }

    private func createHost(_ a: AIArguments) async -> AIToolResult {
        guard let hostname = a.string("hostname") else { return .failure("hostname is required") }
        var groupID: UUID?
        if case .group(let id) = Self.groupChange(a) { groupID = id }
        let draft = AINewHost(
            label: a.string("label") ?? "", hostname: hostname, port: a.integer("port") ?? 22,
            username: a.string("username") ?? "",
            authMethod: a.string("auth_method").flatMap(AIAuthMethod.init(rawValue:)) ?? .ask, groupID: groupID)
        do throws(AIServiceFailure) {
            switch try await dependencies.hosts.createHost(draft) {
            case .groupNotFound: return Self.notFound("group")
            case .created(let created):
                guard case .object(var members) = Self.encode(created.host) else { return .failure("Could not create host.") }
                members["exposed_to_ai"] = .bool(created.exposedToAI)
                return Self.ok(.object(members))
            }
        } catch {
            return Self.failure(error)
        }
    }

    private func edit(_ outcome: AIHostEditOutcome) -> AIToolResult {
        switch outcome {
        case .updated(let host): return Self.ok(Self.encode(host))
        case .hostNotFound: return Self.notFound("host")
        case .groupNotFound: return Self.notFound("group")
        case .sectionNotFound: return Self.notFound("section")
        case .loginLocked:
            return .failure("This host logs in with stored credentials. The user changes its login in the app.")
        }
    }

    private func updateHost(_ a: AIArguments) async -> AIToolResult {
        guard let id = a.uuid("host_id") else { return .failure("host_id is required") }
        let edit = AIHostEdit(
            label: a.string("label"), hostname: a.string("hostname"), port: a.integer("port"),
            username: a.string("username"),
            authMethod: a.string("auth_method").flatMap(AIAuthMethod.init(rawValue:)), group: Self.groupChange(a),
            section: Self.sectionChange(a), operatingSystem: a.string("os"))
        do throws(AIServiceFailure) {
            return self.edit(try await dependencies.hosts.updateHost(id: id, edit: edit))
        } catch {
            return Self.failure(error)
        }
    }

    private func deleteHost(_ a: AIArguments) async -> AIToolResult {
        guard let id = a.uuid("host_id") else { return .failure("host_id is required") }
        do throws(AIServiceFailure) {
            guard try await dependencies.hosts.deleteHost(id: id) else { return Self.notFound("host") }
            await broker.revoke(hostID: id)
            return Self.ok(["ok": true, "message": "Host deleted."])
        } catch {
            return Self.failure(error)
        }
    }

    private func moveHost(_ a: AIArguments) async -> AIToolResult {
        guard let id = a.uuid("host_id") else { return .failure("host_id is required") }
        do throws(AIServiceFailure) {
            let group = a.has("group_id") ? Self.groupChange(a) : .ungroup
            return edit(try await dependencies.hosts.moveHost(id: id, group: group, section: Self.sectionChange(a)))
        } catch {
            return Self.failure(error)
        }
    }

    private func listGroups(_ a: AIArguments) async -> AIToolResult {
        do throws(AIServiceFailure) {
            let groups = try await dependencies.groups.listGroups()
                .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
            return Self.listing(groups, arguments: a) { group in
                [
                    "id": .string(group.id.uuidString), "name": .string(group.name),
                    "symbol": .string(group.symbol), "host_count": .integer(Int64(group.visibleHostCount)),
                    "sections": .array(group.sections.map { section in
                        ["id": .string(section.id.uuidString), "name": .string(section.name)]
                    }),
                ]
            }
        } catch {
            return Self.failure(error)
        }
    }

    private func createGroup(_ a: AIArguments) async -> AIToolResult {
        guard let name = a.string("name") else { return .failure("name is required") }
        do throws(AIServiceFailure) {
            let created = try await dependencies.groups.createGroup(
                AINewGroup(name: name, symbol: a.string("symbol") ?? "folder.fill"))
            return Self.ok([
                "id": .string(created.id.uuidString), "name": .string(created.name),
                "symbol": .string(created.symbol),
            ])
        } catch {
            return Self.failure(error)
        }
    }

    private func deleteGroup(_ a: AIArguments) async -> AIToolResult {
        guard let id = a.uuid("group_id") else { return .failure("group_id is required") }
        do throws(AIServiceFailure) {
            guard try await dependencies.groups.deleteGroup(id: id) else { return Self.notFound("group") }
            return Self.ok(["ok": true, "message": "Group deleted."])
        } catch {
            return Self.failure(error)
        }
    }

    // MARK: Port forwards

    static func encode(_ forward: AIForward) -> AIJSONValue {
        [
            "id": .string(forward.id.uuidString),
            "name": .string(forward.name),
            "direction": .string(forward.direction.wireValue),
            "host_id": .string(forward.hostID.uuidString),
            "enabled": .bool(forward.enabled),
            "status": .string(forward.status),
            "rules": .array(forward.rules.map { rule in
                [
                    "listen_port": .integer(Int64(rule.listenPort)), "dest_host": .string(rule.destHost),
                    "dest_port": .integer(Int64(rule.destPort)),
                ]
            }),
        ]
    }

    private func listPortForwards(_ a: AIArguments) async -> AIToolResult {
        do throws(AIServiceFailure) {
            let forwards = try await dependencies.forwards.listForwards()
                .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
            return Self.listing(forwards, arguments: a, encode: Self.encode)
        } catch {
            return Self.failure(error)
        }
    }

    private func createPortForward(_ a: AIArguments) async -> AIToolResult {
        guard let direction = a.string("direction").flatMap(AIForwardDirection.init(wireValue:)),
              let hostID = a.uuid("host_id") else { return .failure("direction and host_id are required") }
        let rules = a.objects("rules").compactMap { rule -> AIForwardRule? in
            guard let listen = rule.integer("listen_port"), let dest = rule.integer("dest_port") else { return nil }
            let host = rule.string("dest_host") ?? ""
            return AIForwardRule(
                listenPort: listen, destHost: host.isEmpty ? direction.defaultDestHost : host, destPort: dest)
        }
        do throws(AIServiceFailure) {
            let draft = AINewForward(name: a.string("name") ?? "", direction: direction, hostID: hostID, rules: rules)
            switch try await dependencies.forwards.createForward(draft) {
            case .hostNotFound: return Self.notFound("host")
            case .created(let forward): return Self.ok(Self.encode(forward))
            }
        } catch {
            return Self.failure(error)
        }
    }

    private func deletePortForward(_ a: AIArguments) async -> AIToolResult {
        guard let id = a.uuid("forward_id") else { return .failure("forward_id is required") }
        do throws(AIServiceFailure) {
            guard try await dependencies.forwards.deleteForward(id: id) else { return Self.notFound("port forward") }
            return Self.ok(["ok": true, "message": "Port forward deleted."])
        } catch {
            return Self.failure(error)
        }
    }

    private func setPortForwardEnabled(_ a: AIArguments) async -> AIToolResult {
        guard let id = a.uuid("forward_id"), let enabled = a.bool("enabled") else {
            return .failure("forward_id and enabled are required")
        }
        do throws(AIServiceFailure) {
            guard let forward = try await dependencies.forwards.setForwardEnabled(id: id, enabled: enabled) else {
                return Self.notFound("port forward")
            }
            return Self.ok(Self.encode(forward))
        } catch {
            return Self.failure(error)
        }
    }
}
