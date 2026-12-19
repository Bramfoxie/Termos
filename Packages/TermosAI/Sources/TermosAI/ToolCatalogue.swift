import Foundation

/// Forward directions use canonical names and require a host. Local transfers require an
/// absolute path and downloads require an existing parent directory. Unknown tools return
/// invalid params. Host edits accept an OS label and failed connects report a failure category.
enum AIToolCatalogue {
    static let hardInlineBytes = AIToolExecutor.Configuration.hardInlineBytes
    static let maxForwardRules = 64

    private static func uuid(_ name: String, _ description: String, required: Bool = true) -> AIProperty {
        AIProperty(name: name, description: description, kind: .uuid, required: required)
    }

    private static func text(
        _ name: String, _ description: String, max: Int = 1024, required: Bool = false
    ) -> AIProperty {
        AIProperty(name: name, description: description, kind: .string(.text(maxBytes: max)), required: required)
    }

    private static let port = ClosedRange<Int64>(uncheckedBounds: (1, 65535))

    private static let approvalID = uuid(
        "approval_id", "Approval id from a prior 'awaiting_user_approval' result", required: false)

    private static let page = [
        AIProperty(name: "offset", description: "Start at this zero-based item index", kind: .integer(0...Int64.max)),
        AIProperty(name: "limit", description: "Maximum items (default 100)", kind: .integer(1...100)),
    ]

    private static let sectionID = AIProperty(
        name: "section_id",
        description: "Section UUID of the target group, or empty string for no section. Without it the section is kept, or cleared when the group changes.",
        kind: .optionalUUID)

    private static let authMethod = AIProperty(
        name: "auth_method", description: "How the host logs in: ask or agent",
        kind: .choice(AIAuthMethod.settable.map(\.rawValue)))

    static let schemas: [AIToolSchema] = [
        AIToolSchema(
            name: "list_hosts",
            description: "List saved hosts exposed to AI. Hidden hosts never appear. Each host has 'platform' (posix, windows or unknown) and 'shell' (posix, cmd, powershell, pwsh or unknown) once a connection or the detected OS showed them. Paginated results use items, truncated and next_offset.",
            properties: page),
        AIToolSchema(
            name: "get_host",
            description: "Get one host by id, with its 'os', 'platform' and 'shell' when known. Hidden hosts report as not found.",
            properties: [uuid("host_id", "Host UUID")]),
        AIToolSchema(
            name: "create_host",
            description: "Create a host without stored credentials. 'auth_method' is ask (default: the SSH agent is tried, then the user is asked) or agent. The user adds stored credentials in the app and decides whether the host is exposed to AI.",
            properties: [
                text("label", "Display name"),
                AIProperty(name: "hostname", description: "Hostname or IP", kind: .string(.hostname), required: true),
                AIProperty(name: "port", description: "SSH port (default 22)", kind: .integer(port)),
                AIProperty(name: "username", description: "SSH username", kind: .string(.username)),
                authMethod,
                AIProperty(name: "group_id", description: "Optional group UUID, or empty for none", kind: .optionalUUID),
            ]),
        AIToolSchema(
            name: "update_host",
            description: "Update a host's label, hostname, port, username, auth_method, os, group or section. Changing hostname, port or username detaches stored credentials and sets auth_method to ask unless the call sets it. auth_method can be set to ask or agent, and only on a host without stored credentials (auth_method ask or agent).",
            properties: [
                uuid("host_id", "Host UUID"),
                text("label", "Display name"),
                AIProperty(name: "hostname", description: "Hostname or IP", kind: .string(.hostname)),
                AIProperty(name: "port", description: "SSH port", kind: .integer(port)),
                AIProperty(name: "username", description: "SSH username", kind: .string(.username)),
                authMethod,
                text("os", "Operating system label"),
                AIProperty(name: "group_id", description: "Group UUID, or empty string to ungroup", kind: .optionalUUID),
                sectionID,
            ]),
        AIToolSchema(
            name: "delete_host",
            description: "Delete a host. The call waits until the user allows or rejects the deletion.",
            properties: [uuid("host_id", "Host UUID")]),
        AIToolSchema(
            name: "move_host",
            description: "Move a host into a group, or ungroup it by omitting group_id or passing an empty string. section_id puts it in a section of that group; list_groups lists the sections.",
            properties: [
                uuid("host_id", "Host UUID"),
                AIProperty(name: "group_id", description: "Group UUID, absent or empty to ungroup", kind: .optionalUUID),
                sectionID,
            ]),
        AIToolSchema(
            name: "list_groups",
            description: "List host groups that contain at least one AI-visible host or were created through this API, each with its sections in order. Paginated results use items, truncated and next_offset.",
            properties: page),
        AIToolSchema(
            name: "create_group",
            description: "Create a host group.",
            properties: [
                AIProperty(name: "name", description: "Group name", kind: .string(.name(maxBytes: 256)), required: true),
                text("symbol", "Optional SF Symbol name", max: 128),
            ]),
        AIToolSchema(
            name: "delete_group",
            description: "Delete a group. Its AI-visible hosts become ungrouped; hosts hidden from AI keep their group.",
            properties: [uuid("group_id", "Group UUID")]),
        AIToolSchema(
            name: "list_port_forwards",
            description: "List port forwards tied to AI-visible hosts, with live status. Paginated results use items, truncated and next_offset.",
            properties: page),
        AIToolSchema(
            name: "create_port_forward",
            description: "Create a port forward through a host.",
            properties: [
                text("name", "Display name", max: 256),
                AIProperty(
                    name: "direction",
                    description: "local_to_remote (this Mac listens) or remote_to_local (the server listens)",
                    kind: .choice(["local_to_remote", "remote_to_local"]), required: true),
                uuid("host_id", "Host UUID to tunnel through"),
                AIProperty(
                    name: "rules", description: "Port mappings",
                    kind: .objects(
                        [
                            AIProperty(name: "listen_port", description: "Port bound on the source side",
                                       kind: .integer(port), required: true),
                            AIProperty(name: "dest_host", description: "Destination host (default per direction)",
                                       kind: .string(.optionalHostname)),
                            AIProperty(name: "dest_port", description: "Destination port",
                                       kind: .integer(port), required: true),
                        ], count: 1...maxForwardRules),
                    required: true),
            ]),
        AIToolSchema(
            name: "delete_port_forward",
            description: "Delete a port forward.",
            properties: [uuid("forward_id", "Port-forward UUID")]),
        AIToolSchema(
            name: "set_port_forward_enabled",
            description: "Turn a port forward on or off.",
            properties: [
                uuid("forward_id", "Port-forward UUID"),
                AIProperty(name: "enabled", description: "On/off", kind: .boolean, required: true),
            ]),
        AIToolSchema(
            name: "ssh_connect",
            description: "Open an SSH session to a host. Returns a session_id, the host's 'os', its 'platform' (posix or windows) and the 'shell' that ssh_run uses: posix (the login shell of a Unix-like host), cmd (cmd.exe), powershell (Windows PowerShell 5.1) or pwsh (PowerShell 7). Write commands in that shell's syntax.",
            properties: [uuid("host_id", "Host UUID")]),
        AIToolSchema(
            name: "ssh_run",
            description: "Run a command in an open SSH session, in the host's default shell as the SSH server would run it: the login shell on a Unix-like host, cmd.exe or PowerShell on Windows (see 'shell' from ssh_connect). The command gets no input. On Windows output is returned as UTF-8 and the result names 'platform' and 'shell'; cmd.exe runs one line, so join commands with '&'. Commands with sudo are not primed on Windows and fail with sudo_unsupported when the host would prime them. On a confirm-each host the first call returns status 'awaiting_user_approval' with an 'approval_id'; call again with the same command and that approval_id after the user answers in the app. An approval covers exactly one call.",
            properties: [
                uuid("session_id", "Session id from ssh_connect"),
                AIProperty(name: "command", description: "Shell command", kind: .string(.command), required: true),
                approvalID,
            ]),
        AIToolSchema(
            name: "ssh_upload",
            description: "Upload a file to the host over SFTP. Provide bytes inline via 'content' (UTF-8 text) or 'content_base64', or set 'local_path' to an absolute file path on this Mac. Same approval flow as ssh_run; a local file transfer needs approval unless the host runs commands without asking. Inline content is limited by the 1 MiB request size; use local_path for larger files. A local_path upload of any size is one call: do not split files. One that takes longer than about 30 seconds returns status running with a transfer_id and goes on in the app; follow it with ssh_transfer_status.",
            properties: [
                uuid("session_id", "Session id from ssh_connect"),
                AIProperty(name: "remote_path", description: "Absolute destination path on the server; on Windows C:\\Users\\name\\file or /C:/Users/name/file",
                           kind: .string(.remotePath), required: true),
                AIProperty(name: "content", description: "File contents as UTF-8 text (use this OR content_base64 OR local_path)",
                           kind: .string(.content(maxBytes: hardInlineBytes))),
                AIProperty(name: "content_base64", description: "File contents as base64, for binary files",
                           kind: .string(.content(maxBytes: hardInlineBytes * 4 / 3 + 4))),
                AIProperty(name: "local_path", description: "Absolute local file path to read from",
                           kind: .string(.localPath)),
                approvalID,
            ],
            exactlyOneOf: ["content", "content_base64", "local_path"]),
        AIToolSchema(
            name: "ssh_download",
            description: "Download a file from the host over SFTP. Omit 'local_path' to get contents back inline (text when valid UTF-8 without control characters, else base64; at most 8 MiB). Set 'local_path' to an absolute path to save there; an existing file is replaced, and a local file transfer needs approval unless the host runs commands without asking. Same approval flow as ssh_run. A download to local_path of any size is one call: do not split files. One that takes longer than about 30 seconds returns status running with a transfer_id and goes on in the app; follow it with ssh_transfer_status.",
            properties: [
                uuid("session_id", "Session id from ssh_connect"),
                AIProperty(name: "remote_path", description: "Absolute path of the file on the server; on Windows C:\\Users\\name\\file or /C:/Users/name/file",
                           kind: .string(.remotePath), required: true),
                AIProperty(name: "local_path", description: "Optional absolute local path to save to; omit to return contents inline",
                           kind: .string(.localPath)),
                approvalID,
            ]),
        AIToolSchema(
            name: "ssh_transfer_status",
            description: "Progress of a transfer that ssh_upload or ssh_download left running. Waits up to wait_seconds for it to end. Returns status running with byte counts and speed, or, once it ended, the same result the upload or download call would have returned, including errors such as a cancel by the user.",
            properties: [
                uuid("transfer_id", "Transfer id from ssh_upload or ssh_download"),
                AIProperty(name: "wait_seconds", description: "Seconds to wait for the end (default 30, 0 returns at once)",
                           kind: .integer(0...45)),
            ]),
        AIToolSchema(
            name: "ssh_transfer_cancel",
            description: "Stop a running transfer. A transfer that already ended returns its result.",
            properties: [uuid("transfer_id", "Transfer id from ssh_upload or ssh_download")]),
        AIToolSchema(
            name: "ssh_disconnect",
            description: "Close an SSH session.",
            properties: [uuid("session_id", "Session id")]),
        AIToolSchema(
            name: "list_ssh_sessions",
            description: "List open AI SSH sessions. Paginated results use items, truncated and next_offset.",
            properties: page),
    ]

    static func schema(named name: String) -> AIToolSchema? {
        schemas.first { $0.name == name }
    }

    static func descriptors() -> [AIJSONValue] { schemas.map { $0.descriptor() } }
}
