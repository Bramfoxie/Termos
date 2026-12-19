import Foundation

// Contract for every protocol below: the AI view of the app. A host, group, forward or session
// that is not visible to AI is indistinguishable from one that does not exist, in the return
// value and in side effects. The implementation checks visibility and acts in the same
// isolation step, so no change can fall between the check and the action. The package calls each
// protocol method once per tool call and never combines a lookup with a later mutation.
// Implementations must honor task cancellation. Errors are the categories in
// `AIServiceFailure`; no error text crosses this boundary.

public protocol AIHostDirectory: Sendable {
    /// AI-visible hosts only.
    func listHosts() async throws(AIServiceFailure) -> [AIHost]

    /// Nil for a missing host and for a host hidden from AI.
    func host(id: UUID) async throws(AIServiceFailure) -> AIHost?

    /// The host has no stored credential and uses no credential of any other host or of the
    /// user's agent. It starts hidden from AI unless the app decides otherwise, and the result
    /// says which. A group that is missing or not AI-assignable gives `.groupNotFound`.
    func createHost(_ draft: AINewHost) async throws(AIServiceFailure) -> AICreateHostOutcome

    /// When `edit.changesEndpoint(of:)` is true the implementation must drop every stored credential
    /// of the host, or refuse the edit, so a credential never follows the host to a new target.
    /// A host that is missing or hidden gives `.hostNotFound`; a group that is missing or not
    /// AI-assignable gives `.groupNotFound`; a section that is not one of the resulting group's
    /// gives `.sectionNotFound`. Nothing changes in these cases.
    func updateHost(id: UUID, edit: AIHostEdit) async throws(AIServiceFailure) -> AIHostEditOutcome

    /// False for a missing or hidden host. Nothing changes in that case.
    func deleteHost(id: UUID) async throws(AIServiceFailure) -> Bool

    /// Same outcomes as `updateHost` with an edit of the group and section only.
    func moveHost(id: UUID, group: AIGroupChange, section: AISectionChange) async throws(AIServiceFailure) -> AIHostEditOutcome
}

public protocol AIGroupDirectory: Sendable {
    /// Groups that contain at least one AI-visible host, plus groups created through this API
    /// and not yet released. An AI-created group becomes assignable at creation.
    func listGroups() async throws(AIServiceFailure) -> [AIGroup]

    func createGroup(_ draft: AINewGroup) async throws(AIServiceFailure) -> AIGroup

    /// Ungroups the AI-visible members only. The group record is deleted only when no member is
    /// left; a group that still holds hidden hosts stays for the user and merely stops being
    /// visible to AI. False for a group that is not visible to AI.
    func deleteGroup(id: UUID) async throws(AIServiceFailure) -> Bool
}

public protocol AIForwardDirectory: Sendable {
    /// Forwards of AI-visible hosts only.
    func listForwards() async throws(AIServiceFailure) -> [AIForward]

    /// A forward that connects must use the server identity and credential rules of connect.
    func createForward(_ draft: AINewForward) async throws(AIServiceFailure) -> AICreateForwardOutcome

    /// False for a missing forward and for one whose host is hidden from AI.
    func deleteForward(id: UUID) async throws(AIServiceFailure) -> Bool

    /// A forward that connects must use the server identity and credential rules of connect.
    func setForwardEnabled(id: UUID, enabled: Bool) async throws(AIServiceFailure) -> AIForward?
}

/// AI sessions only. A session id is created by `connect`, is never reused, and never names a
/// session the user opened. The service closes a host's sessions when the host is hidden.
public protocol AISessionService: Sendable {
    /// Opens a session after checking the host is visible to AI. Release stored credentials
    /// only after verifying the server key against the identity trusted for this endpoint
    /// and account. A changed key fails the operation. The user can update trust in the app
    /// separately, outside AI requests. First-use trust requires a decision in the app.
    func connect(hostID: UUID, owner: UUID) async -> AIConnectOutcome

    /// Nil when the session is closed, missing, or belongs to a host hidden from AI.
    func authority(for sessionID: UUID) async -> AISessionAuthority?

    /// Runs `request.command` unchanged, only if the session is still visible and its revision
    /// equals `request.revision`, and writes output to `output` as it arrives. A sudo password
    /// is delivered on standard input by the service and never appears in the command or in the
    /// output sink. Call makeOutput once using the same credential snapshot selected for
    /// this run, before emitting any output. The package may call this concurrently for one
    /// session. The service must serialize or refuse overlapping commands.
    func run(
        _ request: AIRunRequest, makeOutput: @Sendable (AICredentialSnapshot) -> any AIOutputSink
    ) async -> AIRunOutcome

    /// False when the session is not visible to AI. Pending work on the session is cancelled.
    func disconnect(sessionID: UUID) async -> Bool

    /// AI sessions of AI-visible hosts.
    func listSessions() async -> [AISessionInfo]

    /// Closes sessions opened by this owner. Pending operations must settle after cancellation
    /// even when no session was established.
    func disconnectOwned(by owner: UUID) async
}

/// An upload or download that ended before `upload` or `download` was called.
public struct AIAbandonedTransfer: Sendable, Equatable {
    public enum Direction: Sendable, Equatable {
        case upload
        case download
    }

    public let sessionID: UUID
    public let direction: Direction
    public let remotePath: String
    public let localPath: String?
    /// Nil when the session cannot be used; the service knows the reason.
    public let failure: AIServiceFailure?

    public init(
        sessionID: UUID, direction: Direction, remotePath: String, localPath: String?, failure: AIServiceFailure?
    ) {
        self.sessionID = sessionID
        self.direction = direction
        self.remotePath = remotePath
        self.localPath = localPath
        self.failure = failure
    }
}

public protocol AITransferService: Sendable {
    /// Streams `source` to `request.remotePath` after the same visibility and revision check as
    /// `run`. Read in bounded chunks through EOF. Stage the remote write until the source
    /// reaches EOF and discard staging if the source throws or the byte count differs.
    func upload(_ request: AIUploadRequest, source: any AIByteSource) async -> AITransferOutcome

    /// Streams the remote file into `sink` after the same check. Stops and reports
    /// `.failed(.limitExceeded)` when `sink.write` throws or when the remote size exceeds
    /// `sink.maximumByteCount`.
    func download(_ request: AIDownloadRequest, sink: any AIByteSink) async -> AITransferOutcome

    /// Ends a download to a local file that `download` completed: the package saved the file,
    /// or `failure` says why it did not.
    func saved(_ id: UUID, failure: AIServiceFailure?) async

    /// How far the transfer of the request with this id has come, nil when the app has none.
    func progress(of id: UUID) async -> AITransferProgress?

    /// Records a transfer the user would otherwise not learn about.
    func abandon(_ transfer: AIAbandonedTransfer) async
}

/// Shows approval cards to the user.
public protocol AIApprovalGate: Sendable {
    /// Shows `request` at once and returns the user's decision. The package cancels the calling
    /// task when the request expires, is revoked, or the server stops; the implementation must
    /// then dismiss the card and return. A request is presented once and never re-presented.
    func present(_ request: AIApprovalRequest) async -> AIApprovalDecision
}

/// Redaction values from the credentials selected for one operation.
public struct AICredentialSnapshot: Sendable {
    public let redactionValues: [String]

    public init(redactionValues: [String]) { self.redactionValues = redactionValues }
}

/// Returns a fast, thread-safe snapshot of the current bearer token. An empty string never
/// authenticates. All clients holding the token act as one principal and share approvals and
/// session grants. Rotation rejects requests still awaiting dispatch under the old token.
public typealias AITokenProvider = @Sendable () -> String

public struct AIToolDependencies: Sendable {
    public let hosts: any AIHostDirectory
    public let groups: any AIGroupDirectory
    public let forwards: any AIForwardDirectory
    public let sessions: any AISessionService
    public let transfers: any AITransferService
    public let approvals: any AIApprovalGate

    public init(
        hosts: any AIHostDirectory,
        groups: any AIGroupDirectory,
        forwards: any AIForwardDirectory,
        sessions: any AISessionService,
        transfers: any AITransferService,
        approvals: any AIApprovalGate
    ) {
        self.hosts = hosts
        self.groups = groups
        self.forwards = forwards
        self.sessions = sessions
        self.transfers = transfers
        self.approvals = approvals
    }
}
