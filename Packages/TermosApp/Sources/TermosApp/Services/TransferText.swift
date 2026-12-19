import Darwin
import Foundation
import TermosCore
import TermosDesign
import TermosSession
import TermosSFTP

extension Localizer {
    func message(for failure: TransferFailure) -> String {
        switch failure {
        case .connection(let failure): message(for: failure as any DomainError)
        case .sftpUnavailable: self(.transferErrorSftpUnavailable)
        case .sftp(let error): message(for: error)
        case .entries(let failed, let first, let path): self(.transferErrorEntries, failed, path, message(for: first))
        case .reconnectGaveUp(let error): self(.transferErrorReconnectGaveUp, message(for: error))
        case .routeChanged: self(.transferErrorRouteChanged)
        case .stopped(let reason): message(for: reason)
        }
    }

    func message(for reason: TransferStopReason) -> String {
        switch reason {
        case .accessChanged: self(.transferErrorAccessChanged)
        case .sessionEnded: self(.transferErrorSessionEnded)
        case .localFile: self(.transferErrorLocalFile)
        case .tooLarge: self(.transferErrorTooLarge)
        case .replacementInterrupted(let name): self(.transferErrorReplacementInterrupted, name)
        }
    }

    func message(for error: SFTPError) -> String {
        if case .localFailure(_, let code) = error {
            switch code {
            case EACCES, EPERM, EROFS: return self(.transferErrorLocalPermission)
            case ENOSPC, EDQUOT: return self(.transferErrorLocalFull)
            default: break
            }
        }
        return message(for: error as any DomainError)
    }

    /// A few words for a row; the full message goes in its help text.
    func shortMessage(for failure: TransferFailure, at bytes: UInt64) -> String {
        let error: SFTPError?
        switch failure {
        case .connection: return self(.transferShortConnect)
        case .sftpUnavailable: return self(.transferShortNoSftp)
        case .routeChanged: return self(.transferShortRouteChanged)
        case .stopped(let reason):
            switch reason {
            case .accessChanged: return self(.transferShortAccessChanged)
            case .sessionEnded: return self(.transferShortSessionEnded)
            case .localFile: return self(.transferShortLocalFile)
            case .tooLarge, .replacementInterrupted: return self(.transferShortFailed)
            }
        case .entries(let failed, _, _): return self(.transferShortEntries, failed)
        case .reconnectGaveUp(let underlying): error = underlying
        case .sftp(let underlying): error = underlying
        }
        switch error {
        case .connectionLost?, .closed?, .timedOut?, .notStarted?:
            return bytes > 0 ? self(.transferShortLostAt, self.bytes(bytes)) : self(.transferShortLost)
        case .serverStatus(.permissionDenied, _)?: return self(.transferShortDenied)
        case .serverStatus(.noSuchFile, _)?: return self(.transferShortMissing)
        case .localFailure(_, let code)?:
            switch code {
            case EACCES, EPERM, EROFS: return self(.transferShortLocalDenied)
            case ENOSPC, EDQUOT: return self(.transferShortDiskFull)
            default: return self(.transferShortFailed)
            }
        case .nameCollision?: return self(.transferShortNameCollision)
        default: return self(.transferShortFailed)
        }
    }

    func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(.byteCount(style: .file).locale(locale))
    }

    /// "1 h 4 min" or "12 s", at most two units.
    func duration(_ seconds: TimeInterval) -> String {
        let whole = max(1, Int(seconds.rounded(.up)))
        return Duration.seconds(whole).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2).locale(locale))
    }
}

/// How one transfer is drawn in rows, the popover and notifications.
@MainActor
struct TransferRowText {
    var state: TransferRow.State
    var detail: String
    var trailingNote: String?
    /// How far a failed or cancelled transfer came, in the full form only.
    var history: String?

    /// `full` adds percent, average speed and duration, as the Transfers screen shows them.
    init(_ item: TransferItem, hostName: String?, localizer l: Localizer, now: Date, full: Bool = false) {
        let progress = item.progress
        // A folder of empty files has no bytes to count; its file count says enough.
        let amount: String? = {
            guard let total = progress.totalBytes else { return l.bytes(progress.completedBytes) }
            if item.isDirectory, total == 0 { return nil }
            return l(.transferBytesOf, l.bytes(progress.completedBytes), l.bytes(total))
        }()
        var parts: [String] = []
        trailingNote = nil
        let percent: String? = {
            guard full, let fraction = progress.fraction else { return nil }
            // Rounded down, so that 100% means done.
            return (Double(Int(fraction * 100)) / 100).formatted(.percent.precision(.fractionLength(0)).locale(l.locale))
        }()
        let average = full ? item.averageBytesPerSecond.map { l(.transferAverageSpeed, l.bytes(UInt64($0))) } : nil
        let took: String? = {
            guard full, let started = item.startedAt, let finished = item.finishedAt else { return nil }
            return l(.transferTook, l.duration(finished.timeIntervalSince(started)))
        }()
        let agent = !full && item.requester != nil ? l(.transferByAgent) : nil
        switch item.state {
        case .running:
            state = .running
            if let amount { parts.append(amount) }
            if let percent { parts.append(percent) }
            if item.isDirectory, let files = progress.totalFiles { parts.append(l(.transferFilesOf, progress.completedFiles, files)) }
            if let agent { parts.append(agent) }
            if let hostName, !hostName.isEmpty { parts.append(hostName) }
            if let speed = item.bytesPerSecond, speed > 0 { parts.append(l(.transferSpeed, l.bytes(UInt64(speed)))) }
            if let average { parts.append(average) }
            if let left = item.remainingSeconds { parts.append(l(.transferTimeLeft, l.duration(left))) }
        case .paused:
            state = .paused
            if let amount { parts.append(amount) }
            if let percent { parts.append(percent) }
            if let hostName, !hostName.isEmpty { parts.append(hostName) }
            if let average { parts.append(average) }
            trailingNote = l(.transferStatePaused)
        case .finished(let outcome):
            state = .finished
            if !item.isDirectory, outcome.transferredBytes == 0, outcome.skippedFiles > 0 {
                parts.append(l(.transferSkippedExisting))
            } else {
                if !item.isDirectory || outcome.transferredBytes > 0 { parts.append(l.bytes(outcome.transferredBytes)) }
                if item.isDirectory { parts.append(l(.transferFilesCount, outcome.transferredFiles)) }
                if outcome.skippedFiles > 0 { parts.append(l(.transferSkippedCount, outcome.skippedFiles)) }
            }
            if let took { parts.append(took) }
            if let average { parts.append(average) }
            if let agent { parts.append(agent) }
            if let hostName, !hostName.isEmpty {
                parts.append(item.direction == .upload ? l(.transferToHost, hostName) : l(.transferFromHost, hostName))
            }
            if let finished = item.finishedAt, let ago = Presentation.lastSeen(finished, now: now, localizer: l) { parts.append(ago) }
        case .failed(let failure):
            state = .failed(l.shortMessage(for: failure, at: progress.completedBytes))
            trailingNote = hostName
        case .cancelled:
            state = .failed(l(.transferStateCancelled))
            trailingNote = hostName
        default:
            state = .running
            parts.append(Self.waitingText(item.state, localizer: l, now: now))
            if progress.completedBytes > 0, let amount { parts.append(amount) }
            if let hostName, !hostName.isEmpty { parts.append(hostName) }
        }
        detail = Self.join(parts)
        if full, item.state.isSettled {
            if case .finished = item.state { return }
            let reached = [progress.completedBytes > 0 ? amount : nil, percent, took, average].compactMap { $0 }
            history = reached.isEmpty ? nil : Self.join(reached)
        }
    }

    /// Joins detail parts so that a wrapped line breaks only after a separator: "12 MB/s"
    /// never splits, and no line starts with a dot.
    static func join(_ parts: [String]) -> String {
        parts.map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: "\u{00A0}\u{00B7} ")
    }

    static func waitingText(_ state: TransferState, localizer l: Localizer, now: Date) -> String {
        switch state {
        case .queued: return l(.transferStateQueued)
        case .connecting: return l(.transferStateConnecting)
        case .waitingForUser: return l(.transferStateWaiting)
        case .preparing: return l(.transferStatePreparing)
        case .conflict: return l(.transferStateConflict)
        case .reconnecting(_, let next):
            if let next, next > now { return l(.transferStateReconnectingIn, l.countdown(to: next, now: now)) }
            return l(.transferStateReconnecting)
        default: return ""
        }
    }
}
