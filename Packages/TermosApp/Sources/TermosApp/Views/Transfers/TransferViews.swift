import SwiftUI
import TermosDesign
import TermosSession
import TermosStore

/// Every transfer of the app, grouped by host.
struct TransfersView: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        let center = window.environment.transfers
        let groups = center.groups
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                ScreenHeader(overline: l(.transfersOverline, center.activeCount), title: l(.sidebarTransfers)) { presentation in
                    if center.hasFinished {
                        HeaderActionButton(title: l(.transfersClearFinished), systemImage: "trash", presentation: presentation) {
                            center.engine.clearFinished()
                        }
                    }
                }
                .padding(.bottom, 20)
                if groups.isEmpty {
                    ServiceEmptyCard(systemImage: "arrow.up.arrow.down", title: l(.transfersEmptyTitle), message: l(.transfersEmptyMessage)) {
                        EmptyView()
                    }
                } else {
                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(groups) { group in
                            TransferGroupSection(group: group, center: center)
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(WindowBackdrop(colors: [.blue, .indigo], intensity: 0.8))
    }
}

private struct TransferGroupSection: View {
    let group: TransferGroup
    let center: TransferCenter
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HostTile(symbol: group.summary.symbol, color: group.summary.color, size: 24)
                    .accessibilityHidden(true)
                Text(verbatim: group.summary.name)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: group.summary.address)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                Spacer()
                Text(verbatim: l(.transfersItemsCount, group.items.count))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            GlassList {
                ForEach(group.items) { item in
                    TransferItemRow(
                        item: item, center: center, color: group.summary.color, hostName: nil, showsSecondary: true,
                        detailed: true)
                }
            }
        }
    }
}

/// One transfer with its main action on the row and every action in the context menu.
struct TransferItemRow: View {
    let item: TransferItem
    let center: TransferCenter
    let color: HostColor
    /// Shown in the detail line when the row is not under a host header.
    let hostName: String?
    var showsSecondary = false
    /// Adds paths, the agent session and the measured figures.
    var detailed = false
    @Environment(\.localizer) private var l

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let text = TransferRowText(item, hostName: hostName, localizer: l, now: context.date, full: detailed)
            VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                TransferRow(
                    fileName: item.destinationName,
                    direction: item.direction == .upload ? .upload : .download,
                    color: color,
                    progress: item.progress.fraction,
                    state: text.state,
                    detail: text.detail,
                    trailingNote: text.trailingNote,
                    action: primaryAction,
                    fileSystemImage: item.isDirectory ? "folder" : "doc")
                if showsSecondary, let secondary = secondaryAction {
                    PrismIconButton(systemImage: secondary.systemImage, accessibilityLabel: secondary.title, style: .toolbar, diameter: 22, action: secondary.handler)
                        .help(Text(verbatim: secondary.title))
                        .padding(.trailing, 10)
                }
            }
            if detailed { details(history: text.history) }
            if showsSecondary, case .failed(let failure) = item.state {
                Text(verbatim: l.message(for: failure))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 56)
                    .padding(.trailing, 12)
                    .padding(.bottom, 10)
                    .padding(.top, -4)
            }
            }
        }
        .help(Text(verbatim: helpText))
        .contextMenu { menu }
    }

    private var helpText: String {
        let path = item.hasLocalFile ? item.destinationDescription : item.serverPath
        if case .failed(let failure) = item.state { return l.message(for: failure) + "\n" + path }
        return path
    }

    private func details(history: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let requester = item.requester {
                Label {
                    Text(verbatim: l(
                        .transferAgentSession, requester.sessionName,
                        requester.sessionStarted.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(l.locale))))
                } icon: {
                    Image(systemName: "sparkles")
                }
                .font(PrismTextStyle.caption.font)
                .foregroundStyle(PrismColorToken.inkSecondary)
            }
            pathLine(source: true)
            pathLine(source: false)
            if let history {
                Text(verbatim: history)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 56)
        .padding(.trailing, 12)
        .padding(.bottom, 10)
        .padding(.top, -4)
    }

    private func pathLine(source: Bool) -> some View {
        let local = source == (item.direction == .upload)
        let path = local ? item.localPath.map { ($0 as NSString).abbreviatingWithTildeInPath } : item.serverPath
        let text = if let path {
            l(source ? .transferPathFrom : .transferPathTo, path)
        } else {
            l(source ? .transferPathFromAgent : .transferPathToAgent)
        }
        return Text(verbatim: text)
            .font(PrismTextStyle.monoCaption.font)
            .foregroundStyle(PrismColorToken.inkTertiary)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private var primaryAction: TransferRow.Action? {
        let engine = center.engine
        let showInFinder = TransferRow.Action(
            title: l(.transferShowInFinder), systemImage: "magnifyingglass", accessibilityLabel: l(.transferShowInFinder)
        ) { center.showInFinder(item) }
        // An agent transfer cannot be paused or run again from here, only stopped.
        if item.requester != nil {
            guard case .finished = item.state, item.hasLocalFile else { return nil }
            return showInFinder
        }
        switch item.state {
        case .running, .connecting, .preparing, .reconnecting, .queued:
            return TransferRow.Action(systemImage: "pause.fill", accessibilityLabel: l(.transferPause)) { engine.pause(item.id) }
        case .paused:
            return TransferRow.Action(title: l(.transferResume), systemImage: "play.fill", accessibilityLabel: l(.transferResume)) { engine.resume(item.id) }
        case .failed, .cancelled:
            return TransferRow.Action(title: l(.transferRetry), systemImage: "arrow.clockwise", accessibilityLabel: l(.transferRetry)) { engine.retry(item.id) }
        case .finished:
            return showInFinder
        case .conflict, .waitingForUser:
            return nil
        }
    }

    private var secondaryAction: (title: String, systemImage: String, handler: () -> Void)? {
        let engine = center.engine
        if item.state.isSettled {
            return (l(.transferRemove), "xmark", { engine.remove(item.id) })
        }
        return (l(.transferCancel), "xmark", { engine.cancel(item.id) })
    }

    @ViewBuilder private var menu: some View {
        let engine = center.engine
        switch item.state {
        case _ where item.requester != nil:
            EmptyView()
        case .paused:
            Button { engine.resume(item.id) } label: { Text(verbatim: l(.transferResume)) }
        case .failed, .cancelled:
            Button { engine.retry(item.id) } label: { Text(verbatim: l(.transferRetry)) }
        case .finished:
            EmptyView()
        default:
            Button { engine.pause(item.id) } label: { Text(verbatim: l(.transferPause)) }
        }
        if !item.state.isSettled {
            Button { engine.cancel(item.id) } label: { Text(verbatim: l(.transferCancel)) }
        }
        Divider()
        Button { center.showInFinder(item) } label: { Text(verbatim: l(.transferShowInFinder)) }
            .disabled(!item.hasLocalFile || item.direction == .download && !item.state.isSettled)
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.hasLocalFile ? item.destinationDescription : item.serverPath, forType: .string)
        } label: {
            Text(verbatim: l(item.hasLocalFile ? .transferCopyPath : .transferCopyRemotePath))
        }
        if item.state.isSettled {
            Divider()
            Button { engine.remove(item.id) } label: { Text(verbatim: l(.transferRemove)) }
        }
    }
}

/// The transfers popover of the terminal title bar.
struct TransfersPopover: View {
    let center: TransferCenter
    let onShowAll: () -> Void
    @Environment(\.localizer) private var l

    var body: some View {
        let items = Array(center.items.reversed().prefix(8))
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: l(.sidebarTransfers))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if center.hasFinished {
                    Button { center.engine.clearFinished() } label: { Text(verbatim: l(.transfersClearFinished)) }
                        .buttonStyle(.prismLink)
                }
            }
            if items.isEmpty {
                PanelEmptyState(systemImage: "tray", title: l(.homeTransfersEmptyTitle), message: l(.homeTransfersEmptyMessage))
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        let summary = center.summary(for: item.target)
                        TransferItemRow(item: item, center: center, color: summary.color, hostName: summary.name.replacingOccurrences(of: "-", with: "\u{2011}"), showsSecondary: true)
                    }
                }
                if center.items.count > items.count {
                    Button(action: onShowAll) { Text(verbatim: l(.transfersShowAll, center.items.count)) }
                        .buttonStyle(.prismLink)
                }
            }
        }
        .padding(14)
        .frame(width: 400)
    }
}

/// A conflict or a connection question of a transfer, over the window that was key last.
struct TransferAttentionOverlay: View {
    let center: TransferCenter
    /// A connection question the window already shows in a terminal tab. Transfers that
    /// wait on the same connection attempt, even for another host with the same route,
    /// wait for that answer instead of asking again.
    var shownPrompt: SessionPrompt?
    @Environment(\.localizer) private var l

    var body: some View {
        if let item = center.attention.first(where: { item in
            if case .waitingForUser(let prompt) = item.state { return prompt != shownPrompt }
            return true
        }) {
            ZStack {
                Scrim()
                switch item.state {
                case .conflict(let conflict):
                    TransferConflictCard(conflict: conflict, item: item, host: center.summary(for: item.target)) { resolution, all in
                        center.engine.resolve(conflict.id, with: resolution, applyToAll: all)
                    } onCancel: {
                        center.engine.cancel(item.id)
                    }
                case .waitingForUser(let prompt):
                    SessionPromptCard(prompt: prompt, host: center.summary(for: item.target), secretRejected: false) { answer in
                        center.engine.answer(answer, to: prompt, for: item.id)
                    }
                default:
                    EmptyView()
                }
            }
            .id(item.id)
        }
    }
}

/// Asks what to do with a file or folder that is already at the destination.
struct TransferConflictCard: View {
    let conflict: TransferConflict
    let item: TransferItem
    let host: HostSummary
    let onResolve: (TransferConflictResolution, Bool) -> Void
    let onCancel: () -> Void
    @State private var applyToAll = false
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(spacing: 0) {
            HostTile(symbol: .system(conflict.existing.isDirectory ? "folder.fill" : "doc.fill"), color: host.color, size: 56)
                .accessibilityHidden(true)
            Text(verbatim: l(.transferConflictTitle, conflict.name))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: conflict.direction == .upload ? l(.transferConflictRemote, conflict.location, host.name) : l(.transferConflictLocal, conflict.location))
                .font(PrismTextStyle.callout.font)
                .foregroundStyle(PrismColorToken.inkSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(.top, 6)
            VStack(spacing: 0) {
                infoRow(l(.transferConflictExisting), conflict.existing)
                PrismHairline()
                infoRow(l(.transferConflictIncoming), conflict.incoming)
            }
            .padding(.horizontal, 12)
            .background {
                let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
            }
            .padding(.top, 14)
            if !conflict.canReplace {
                Text(verbatim: l(.transferConflictKindsDiffer))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            if conflict.othersInBatch > 0 {
                Toggle(isOn: $applyToAll) { Text(verbatim: l(.transferConflictApplyAll, conflict.othersInBatch)) }
                    .toggleStyle(PrismSwitchToggleStyle())
                    .font(PrismTextStyle.callout.font)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
            }
            VStack(spacing: 8) {
                if conflict.canReplace {
                    Button { onResolve(.overwrite, applyToAll) } label: { Text(verbatim: l(.transferConflictReplace)) }
                        .buttonStyle(.prism(.primary, fullWidth: true))
                        .keyboardShortcut(.defaultAction)
                }
                Button { onResolve(.keepBoth, applyToAll) } label: { Text(verbatim: l(.transferConflictKeepBoth)) }
                    .buttonStyle(.prism(conflict.canReplace ? .secondary : .primary, fullWidth: true))
                    .keyboardShortcut(conflict.canReplace ? nil : .defaultAction)
                if canResume {
                    Button { onResolve(.resume, applyToAll) } label: { Text(verbatim: l(.transferConflictResume)) }
                        .buttonStyle(.prism(.secondary, fullWidth: true))
                }
                Button { onResolve(.skip, applyToAll) } label: { Text(verbatim: l(.transferConflictSkip)) }
                    .buttonStyle(.prism(.secondary, fullWidth: true))
                Button(action: onCancel) { Text(verbatim: l(.commonCancel)) }
                    .buttonStyle(.prism(.secondary, fullWidth: true))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 18)
        }
        .padding(24)
        .frame(width: 500)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
    }

    /// Resume continues a shorter file of the same name; it makes no sense for folders.
    private var canResume: Bool {
        guard conflict.canReplace, !conflict.existing.isDirectory, !conflict.incoming.isDirectory,
              let existing = conflict.existing.size, let incoming = conflict.incoming.size else { return false }
        return existing < incoming
    }

    private func infoRow(_ title: String, _ info: TransferFileInfo) -> some View {
        HStack {
            Text(verbatim: title)
                .font(PrismTextStyle.bodyEmphasis.font)
                .foregroundStyle(PrismColorToken.inkPrimary)
            Spacer()
            Text(verbatim: describe(info))
                .font(PrismTextStyle.monoCaption.font)
                .foregroundStyle(PrismColorToken.inkSecondary)
        }
        .frame(height: 36)
        .accessibilityElement(children: .combine)
    }

    private func describe(_ info: TransferFileInfo) -> String {
        var parts: [String] = []
        if info.isDirectory {
            parts.append(l(.transferConflictFolder))
        } else if let size = info.size {
            parts.append(l.bytes(size))
        }
        if let modified = info.modified {
            parts.append(modified.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(l.locale)))
        }
        return parts.joined(separator: " \u{00B7} ")
    }
}
