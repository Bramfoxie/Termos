import Foundation
import SwiftUI
import TermosAI
import TermosDesign
import TermosSession
import TermosStore

/// How agent sessions, approvals and log entries look.
@MainActor
enum AIPresentation {
    static func summary(hostID: UUID, label: String, library: Library) -> HostSummary {
        if let host = library.host(hostID) { return Presentation.summary(for: host, library: library) }
        return HostSummary(
            id: hostID.uuidString, name: label, address: label, symbol: .terminal,
            color: Presentation.defaultColor(for: hostID))
    }

    static func summary(_ watch: AIWatchSession, library: Library) -> HostSummary {
        summary(hostID: watch.hostID, label: watch.hostLabel, library: library)
    }

    static func tab(_ watch: AIWatchSession, approvals: AIApprovalCenter, library: Library, localizer l: Localizer) -> TabItem<UUID> {
        let summary = summary(watch, library: library)
        let waiting = !approvals.cards(forSession: watch.id).isEmpty
        let state = stateText(watch, waitingForApproval: waiting, localizer: l)
        return TabItem(
            id: watch.id,
            title: summary.name,
            symbol: summary.symbol,
            color: summary.color,
            status: status(watch.state),
            statusText: waiting || watch.isTakenOver ? state : nil,
            statusAccessibilityText: l(.agentTabAccessibility, state),
            isAgentActive: true)
    }

    static func status(_ state: CommandSessionState) -> ConnectionStatus {
        switch state {
        case .idle, .closed: .idle
        case .connecting, .waitingForUser: .connecting
        case .connected: .connected
        case .failed: .failed
        }
    }

    static func stateText(_ watch: AIWatchSession, waitingForApproval: Bool, localizer l: Localizer) -> String {
        if waitingForApproval { return l(.agentStateApproval) }
        if watch.isTakenOver { return l(.agentStateTakenOver) }
        switch watch.state {
        case .idle, .connecting: return l(.agentStateConnecting)
        case .waitingForUser: return l(.agentStateWaitingForYou)
        case .connected: return watch.isRunning ? l(.agentStateRunning) : l(.agentStateIdle)
        case .closed: return l(.agentStateClosed)
        case .failed: return l(.agentStateFailed)
        }
    }

    struct OperationText {
        var title: String
        var reason: String
        var body: String
        var prompt: String
        var effects: [AIApprovalEffect]
    }

    static func describe(_ card: AIPendingApproval, localizer l: Localizer) -> OperationText {
        let host = card.hostLabel
        switch card.subject {
        case .operation(let operation):
            switch operation.kind {
            case .command(let command):
                var effects: [AIApprovalEffect] = []
                if hasHiddenCharacters(command) {
                    effects.append(AIApprovalEffect(systemImage: "exclamationmark.triangle", text: l(.agentEffectHidden), isWarning: true))
                }
                if operation.primesSudo {
                    effects.append(AIApprovalEffect(systemImage: "lock.open", text: l(.agentEffectSudo), isWarning: true))
                }
                if command.contains("\n") {
                    effects.append(AIApprovalEffect(systemImage: "text.alignleft", text: l(.agentEffectLines, command.split(separator: "\n", omittingEmptySubsequences: false).count), isWarning: false))
                }
                return OperationText(
                    title: l(.agentApproveCommandTitle, host), reason: l(.agentApproveCommandReason),
                    body: visible(command), prompt: "$", effects: effects)
            case .upload(let remotePath, let source):
                let from: String
                var effects: [AIApprovalEffect] = []
                switch source {
                case .inline(let byteCount, _):
                    from = l(.agentApproveFromAgent, bytes(Int64(byteCount), l))
                case .localFile(let file):
                    from = visible(file.path)
                    effects.append(AIApprovalEffect(systemImage: "internaldrive", text: l(.agentEffectReadsLocal), isWarning: true))
                    if let size = file.byteCount { effects.append(AIApprovalEffect(systemImage: "doc", text: bytes(size, l), isWarning: false)) }
                }
                effects.append(AIApprovalEffect(systemImage: "square.and.pencil", text: l(.agentEffectReplaces), isWarning: false))
                return OperationText(
                    title: l(.agentApproveUploadTitle, host), reason: l(.agentApproveUploadReason),
                    body: from + "\n\u{2192} " + visible(remotePath), prompt: "\u{2191}", effects: effects)
            case .download(let remotePath, let destination):
                let to: String
                var effects: [AIApprovalEffect] = []
                switch destination {
                case .inline:
                    to = l(.agentApproveToAgent)
                case .localFile(let file):
                    to = visible(file.path)
                    effects.append(AIApprovalEffect(systemImage: "internaldrive", text: l(.agentEffectWritesLocal), isWarning: true))
                }
                return OperationText(
                    title: l(.agentApproveDownloadTitle, host), reason: l(.agentApproveDownloadReason),
                    body: visible(remotePath) + "\n\u{2192} " + to, prompt: "\u{2193}", effects: effects)
            }
        case .forward(let forward):
            let lines = forward.rules.map { rule in
                forward.direction == .localToRemote
                    ? l(.agentForwardLocal, rule.listenPort, visible(rule.destHost), rule.destPort)
                    : l(.agentForwardRemote, rule.listenPort, visible(rule.destHost), rule.destPort)
            }
            var effects = [AIApprovalEffect(systemImage: "network", text: l(.agentEffectOpensPort), isWarning: false)]
            if !forward.exposedAddresses.isEmpty {
                effects.append(AIApprovalEffect(
                    systemImage: "exclamationmark.triangle",
                    text: l(.agentEffectListensBeyondLoopback, forward.exposedAddresses.map(visible).joined(separator: ", ")),
                    isWarning: true))
            }
            return OperationText(
                title: l(.agentApproveForwardTitle, host), reason: l(.agentApproveForwardReason),
                body: (forward.name.isEmpty ? "" : visible(forward.name) + "\n") + lines.joined(separator: "\n"),
                prompt: "\u{21C4}",
                effects: effects)
        case .deleteHost(let deletion):
            func names(_ items: [AIHostDeletionApproval.Item]) -> String {
                items.map { visible($0.name) }.joined(separator: ", ")
            }
            var lines = [visible(deletion.address)]
            if !deletion.dependentHosts.isEmpty { lines.append(l(.agentDeleteHostDependents, names(deletion.dependentHosts))) }
            if !deletion.forwards.isEmpty { lines.append(l(.agentDeleteHostForwards, names(deletion.forwards))) }
            if !deletion.dependentForwards.isEmpty {
                lines.append(l(.agentDeleteHostDependentForwards, names(deletion.dependentForwards)))
            }
            var effects = [AIApprovalEffect(systemImage: "trash", text: l(.agentEffectDeletesHost), isWarning: true)]
            if !deletion.dependentHosts.isEmpty {
                effects.append(AIApprovalEffect(systemImage: "arrow.triangle.branch", text: l(.agentEffectChangesRoutes), isWarning: true))
            }
            return OperationText(
                title: l(.agentApproveDeleteHostTitle, visible(host)), reason: l(.agentApproveDeleteHostReason),
                body: lines.joined(separator: "\n"), prompt: "\u{2715}", effects: effects)
        }
    }

    /// Characters that change how text looks without being seen: controls, direction marks
    /// and zero-width characters.
    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x09: false
        case 0x00...0x1F, 0x7F...0x9F: true
        case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF, 0x061C, 0x00AD: true
        default: false
        }
    }

    static func hasHiddenCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isHidden)
    }

    /// The text with every hidden character written out as its code point, so what the user
    /// approves is what they see.
    static func visible(_ text: String) -> String {
        guard hasHiddenCharacters(text) else { return text }
        var out = ""
        for scalar in text.unicodeScalars {
            if isHidden(scalar) {
                out += "\u{27E8}U+" + String(scalar.value, radix: 16, uppercase: true).leftPadded(to: 4) + "\u{27E9}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func bytes(_ count: Int64, _ l: Localizer) -> String {
        count.formatted(.byteCount(style: .file).locale(l.locale))
    }

    static func action(_ action: AIActivityEntry.Action, localizer l: Localizer) -> String {
        switch action {
        case .readHost: l(.agentActionReadHost)
        case .createHost: l(.agentActionCreateHost)
        case .updateHost: l(.agentActionUpdateHost)
        case .deleteHost: l(.agentActionDeleteHost)
        case .moveHost: l(.agentActionMoveHost)
        case .createGroup: l(.agentActionCreateGroup)
        case .deleteGroup: l(.agentActionDeleteGroup)
        case .createForward: l(.agentActionCreateForward)
        case .deleteForward: l(.agentActionDeleteForward)
        case .enableForward: l(.agentActionEnableForward)
        case .disableForward: l(.agentActionDisableForward)
        case .connect: l(.agentActionConnect)
        case .disconnect: l(.agentActionDisconnect)
        case .command: l(.agentActionCommand)
        case .upload: l(.agentActionUpload)
        case .download: l(.agentActionDownload)
        }
    }

    static func result(_ result: AIActivityEntry.Result, localizer l: Localizer) -> (text: String, isFailure: Bool) {
        switch result {
        case .succeeded: (l(.agentResultOK), false)
        case .exited(let code): (l(.agentResultExit, code), true)
        case .notFound: (l(.agentResultNotFound), true)
        case .rejected: (l(.agentResultRejected), true)
        case .stale: (l(.agentResultStale), true)
        case .stopUnconfirmed: (l(.agentResultStopUnconfirmed), true)
        case .failed(let failure): (self.failure(failure, localizer: l), true)
        }
    }

    static func failure(_ failure: AIServiceFailure, localizer l: Localizer) -> String {
        switch failure {
        case .unavailable: l(.agentFailureUnavailable)
        case .authenticationFailed: l(.agentFailureAuthentication)
        case .hostKeyRejected: l(.agentFailureHostKey)
        case .unreachable: l(.agentFailureUnreachable)
        case .timedOut: l(.agentFailureTimedOut)
        case .cancelled: l(.agentFailureCancelled)
        case .remoteRejected: l(.agentFailureRemote)
        case .limitExceeded: l(.agentFailureLimit)
        case .localIO: l(.agentFailureLocal)
        case .sudoUnsupported: l(.agentFailureSudoUnsupported)
        }
    }

    static func duration(_ duration: Duration, localizer l: Localizer) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        if seconds < 1 { return l(.agentDurationMilliseconds, Int((seconds * 1000).rounded())) }
        if seconds < 60 { return l(.agentDurationSeconds, (seconds * 10).rounded() / 10) }
        return l(.agentDurationMinutes, Int(seconds / 60), Int(seconds.truncatingRemainder(dividingBy: 60)))
    }

    static func serverText(_ state: AIServerState, enabled: Bool, port: Int, localizer l: Localizer) -> String {
        switch state {
        case .stopped: enabled ? l(.aiServerPending, String(port)) : l(.aiServerOff)
        case .starting: l(.agentServerStarting)
        case .running(let port): l(.aiServerRunning, String(port))
        case .failed(.portInUse(let port)): l(.agentServerPortInUse, String(port))
        case .failed(.cannotListen(let port)): l(.agentServerCannotListen, String(port))
        case .failed(.tokenUnavailable): l(.aiTokenUnavailable)
        case .failed(.tokenAccessDenied): l(.aiTokenAccessDenied)
        }
    }

    static func defaultConfirmationNote(localizer l: Localizer) -> String {
        l(.aiConfirmationDefaultNote, l(.aiPolicyShortDefault), l(.aiPolicyShortConfirm), l(.aiPolicyShortAutoRun))
    }

    /// The note under a host's policy. A host that follows the default names the setting it follows.
    static func hostConfirmationNote(
        _ policy: HostCommandConfirmation, default confirmation: AICommandConfirmation, localizer l: Localizer
    ) -> String {
        let effective: AICommandConfirmation = switch policy {
        case .followDefault: confirmation
        case .alwaysConfirm: .confirmEach
        case .neverConfirm: .autoRun
        }
        let note = effective == .confirmEach ? l(.aiPolicyConfirmNote) : l(.aiPolicyAutoRunNote)
        return policy == .followDefault ? l(.aiPolicyFromSettings, note) : note
    }

    /// The note under a host's tab setting. A host that follows the default names the setting it follows.
    static func hostTabNote(_ visibility: HostAITabVisibility, default showsTabs: Bool, localizer l: Localizer) -> String {
        let shows = switch visibility {
        case .followDefault: showsTabs
        case .on: true
        case .off: false
        }
        let note = tabNote(shows: shows, localizer: l)
        return visibility == .followDefault ? l(.aiPolicyFromSettings, note) : note
    }

    /// The note under the default tab setting: the same text as on a host, and which hosts follow it.
    static func defaultTabNote(showsTabs: Bool, localizer l: Localizer) -> String {
        tabNote(shows: showsTabs, localizer: l) + " "
            + l(.aiConfirmationDefaultNote, l(.aiPolicyShortDefault), l(.agentTabShow), l(.agentTabHide))
    }

    private static func tabNote(shows: Bool, localizer l: Localizer) -> String {
        shows ? l(.agentTabShowNote) : l(.agentTabHideNote)
    }

    static func confirmationName(_ policy: HostCommandConfirmation, localizer l: Localizer) -> String {
        switch policy {
        case .followDefault: l(.aiPolicyDefault)
        case .alwaysConfirm: l(.aiPolicyConfirm)
        case .neverConfirm: l(.aiPolicyAutoRun)
        }
    }

    static func tabName(_ tab: HostAITabVisibility, localizer l: Localizer) -> String {
        switch tab {
        case .followDefault: l(.aiPolicyDefault)
        case .on: l(.agentTabShow)
        case .off: l(.agentTabHide)
        }
    }
}

struct AIApprovalEffect: Hashable {
    var systemImage: String
    var text: String
    var isWarning: Bool
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}
