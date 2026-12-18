import SwiftUI
import TermosCore
import TermosDesign
import TermosSession
import TermosSFTP
import TermosStore
import TermosTerminal

/// The terminal screen of a window: tabs in the title bar, the active terminal, and the
/// state of its connection drawn inside the tab.
struct TerminalScreen: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l
    @Environment(\.colorScheme) private var colorScheme

    private var environment: AppEnvironment { window.environment }

    var body: some View {
        let handle = window.activeHandle
        let watch = window.activeWatch
        let host = (handle?.hostID ?? watch?.hostID).flatMap { environment.library.host($0) }
        let summary = handle.map { SessionPresentation.summary($0, library: environment.library) }
            ?? watch.map { AIPresentation.summary($0, library: environment.library) }
        let palette = TerminalStyle.prismPalette(settings: environment.settings, host: host, isDark: colorScheme == .dark)
        VStack(spacing: 0) {
            TerminalTitleBar(window: window)
            ZStack {
                if let handle, let summary {
                    TerminalTabContent(window: window, handle: handle, summary: summary)
                } else if let watch, let summary {
                    AIWatchTabContent(window: window, watch: watch, summary: summary)
                        .id(watch.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            ZStack(alignment: .top) {
                palette.background.color
                if let summary {
                    // The terminal draws its default background clear, so the glow
                    // continues behind the first rows of the grid.
                    HostGlow(color: summary.color, intensity: colorScheme == .dark ? 0.55 : 0.8)
                        .frame(height: 260)
                        .allowsHitTesting(false)
                }
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea(.container, edges: .top)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .onAppear { environment.sessions.isDark = colorScheme == .dark }
        .onChange(of: colorScheme) { _, scheme in environment.sessions.isDark = scheme == .dark }
    }
}

/// The title bar row: room for the window buttons, then the tab strip and tools.
private struct TerminalTitleBar: View {
    static let height: CGFloat = 52
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        let environment = window.environment
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 10) {
                TabStrip(
                    tabs: window.tabs.map { SessionPresentation.tab($0, library: environment.library, localizer: l, now: context.date) }
                        + window.watchTabs.map {
                            AIPresentation.tab($0, approvals: environment.aiAccess.approvals, library: environment.library, localizer: l)
                        },
                    selection: Binding(get: { window.activeSession }, set: { if let id = $0 { window.show(id) } }),
                    labels: TabStripLabels(home: l(.tabHome), newTab: l(.tabNew), close: l(.tabClose), overflow: l(.tabOverflow), agent: l(.tabAgent)),
                    onHome: { window.showLibrary() },
                    onNewTab: { window.newTab() },
                    onClose: { window.requestClose($0) },
                    onMove: { moved, target in
                        guard environment.sessions.handle(moved) != nil, environment.sessions.handle(target) != nil else { return }
                        environment.sessions.reorder(moved, before: target)
                    }
                )
                Spacer(minLength: 8)
                if let watch = window.activeWatch {
                    AIDrivingCapsule(window: window, watch: watch)
                }
                if window.activeHandle != nil {
                    PrismIconButton(systemImage: "magnifyingglass", accessibilityLabel: l(.menuFind), style: .toolbar, diameter: 30) {
                        window.activeHandle?.showFind()
                    }
                    .help(Text(verbatim: l(.menuFind)))
                }
                PrismIconButton(systemImage: "arrow.left.arrow.right", accessibilityLabel: l(.sidebarForwards), style: .toolbar, diameter: 30) {
                    window.selection = .forwards
                    window.showLibrary()
                }
                .help(Text(verbatim: l(.sidebarForwards)))
                TransfersButton(window: window)
                if let handle = window.activeHandle {
                    PrismIconButton(systemImage: "sidebar.right", accessibilityLabel: l(.filesToggle), style: .toolbar, diameter: 30) {
                        handle.showsFiles.toggle()
                    }
                    .background {
                        if handle.showsFiles {
                            Circle().fill(PrismColorToken.accent.opacity(0.16)).accessibilityHidden(true)
                        }
                    }
                    .help(Text(verbatim: l(.filesToggleHelp)))
                    .accessibilityValue(Text(verbatim: handle.showsFiles ? l(.filesShown) : ""))
                }
            }
        }
        .padding(.leading, 84)
        .padding(.trailing, 16)
        .frame(height: Self.height)
        .background(WindowDragArea())
    }
}

/// Opens the transfers popover; shows how many transfers run.
private struct TransfersButton: View {
    let window: WindowModel
    @State private var showsPopover = false
    @Environment(\.localizer) private var l

    var body: some View {
        let center = window.environment.transfers
        let active = center.activeCount
        PrismIconButton(systemImage: "arrow.up.arrow.down", accessibilityLabel: l(.sidebarTransfers), style: .toolbar, diameter: 30) {
            showsPopover.toggle()
        }
        .overlay(alignment: .topTrailing) {
            if active > 0 {
                Text(verbatim: active.formatted(.number.locale(l.locale)))
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 15, minHeight: 15)
                    .background(Capsule().fill(PrismColorToken.accent))
                    .offset(x: 4, y: -3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .help(Text(verbatim: l(.sidebarTransfers)))
        .accessibilityValue(Text(verbatim: active > 0 ? l(.transfersOverline, active) : ""))
        .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
            TransfersPopover(center: center) {
                showsPopover = false
                window.selection = .transfers
                window.showLibrary()
            }
        }
    }
}

/// Lets an empty part of the custom title bar move the window, as a real title bar does.
private struct WindowDragArea: View {
    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents(true)
    }
}

/// The terminal of one tab with whatever its connection needs from the user on top.
private struct TerminalTabContent: View {
    /// Space between the title bar and the first terminal row.
    static let topInset: CGFloat = 20
    let window: WindowModel
    @Bindable var handle: SessionHandle
    let summary: HostSummary
    @Environment(\.localizer) private var l

    @State private var dropNotice: DropNotice?
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        HStack(spacing: 0) {
            terminal
            if handle.showsFiles, let center = environment?.transfers {
                RemoteFilesPanel(handle: handle, model: center.browser(for: handle), summary: summary, center: center)
                    .id(handle.id)
                    .padding([.top, .trailing, .bottom], PrismRadius.windowPanelInset)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.2), value: handle.showsFiles)
        // A tab switch keeps this view and swaps the handle, so onAppear would wire only
        // the tab shown first.
        .onChange(of: handle.id, initial: true) {
            handle.terminal.dropDelegate = handle.drop
            handle.drop.onDrop = { urls in upload(urls) }
        }
    }

    private var browserFolder: SFTPPath? {
        handle.showsFiles ? handle.files?.path : nil
    }

    private func destination(usesBrowserFolder: Bool) -> TerminalDropTarget.Destination {
        TerminalDropTarget.destination(
            usesBrowserFolder: usesBrowserFolder, browserFolder: browserFolder,
            shellDirectory: handle.terminal.currentDirectory, home: handle.files?.files.home)
    }

    private static func display(_ path: SFTPPath) -> String {
        path.string == "." ? "~" : path.string
    }

    private func upload(_ urls: [URL]) {
        guard let center = environment?.transfers, !urls.isEmpty else { return }
        let directory = destination(usesBrowserFolder: NSEvent.modifierFlags.contains(.option)).path
        center.upload(urls, to: directory, on: handle.target)
        let notice = DropNotice(count: urls.count, directory: Self.display(directory))
        dropNotice = notice
        Task {
            try? await Task.sleep(for: .seconds(3))
            if dropNotice == notice { dropNotice = nil }
        }
    }

    /// Height the reconnecting banner occupies at the top, plus its offset.
    private static let reconnectingBannerSpace: CGFloat = 64

    private var terminal: some View {
        let session = handle.session
        let reconnecting: Bool = if case .reconnecting = session.state { true } else { false }
        return ZStack(alignment: .top) {
            TerminalView(session: handle.terminal, wantsFocus: session.prompt == nil && handle.security.question == nil && !handle.isFinding)
                .padding(.horizontal, 28)
                // Reserve the banner strip so it floats over blank space,
                // not over the first terminal lines.
                .padding(.top, reconnecting ? Self.reconnectingBannerSpace : Self.topInset)
                .padding(.bottom, 52)
                .accessibilityLabel(Text(verbatim: summary.name))
            overlay(for: session.state)
            VStack(spacing: 8) {
                if let refusal = handle.security.refusal {
                    Banner(.warning, title: refusalText(refusal), dismissLabel: l(.securityDismiss)) {
                        handle.security.dismissRefusal()
                    }
                    .frame(maxWidth: 560)
                }
                if session.state == .connected, let error = handle.terminal.inputError, !handle.security.inputFailureDismissed {
                    Banner(.warning, title: l(.terminalInputFailed, inputErrorText(error)), dismissLabel: l(.securityDismiss)) {
                        handle.security.dismissInputFailure()
                    }
                    .frame(maxWidth: 560)
                }
                if session.state == .connected, let failure = handle.sudoFill.failure {
                    Banner(.warning, title: l(.sudoFillNotSent, sudoFailureText(failure)), dismissLabel: l(.securityDismiss)) {
                        handle.sudoFill.dismissFailure()
                    }
                    .frame(maxWidth: 560)
                }
                if handle.isFinding {
                    HStack {
                        Spacer()
                        FindBar(handle: handle)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            if let question = handle.security.question {
                Scrim()
                SecurityQuestionCard(question: question, hostName: summary.name) { handle.security.answer($0) }
                    .frame(maxHeight: .infinity)
            }
            if let hover = handle.drop.hover {
                let target = destination(usesBrowserFolder: hover.usesBrowserFolder)
                TerminalDropOverlay(
                    hover: hover, summary: summary, directory: Self.display(target.path),
                    isBrowserFolder: target.isBrowserFolder,
                    canUseBrowserFolder: browserFolder != nil && handle.terminal.currentDirectory != nil)
                    .transition(.opacity)
            }
            if let dropNotice {
                DropNoticeCard(notice: dropNotice, summary: summary)
                    .frame(maxHeight: .infinity)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .allowsHitTesting(false)
            }
        }
        .animation(.smooth(duration: 0.2), value: dropNotice)
        .animation(.smooth(duration: 0.15), value: handle.drop.hover)
        .overlay(alignment: .bottom) {
            if let offer = handle.sudoFill.current {
                SudoFillPill(
                    login: offer.login, tint: summary.color,
                    onFill: { handle.sudoFill.fill() }, onDismiss: { handle.sudoFill.dismiss() }
                )
                .padding(.bottom, 52)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.18), value: handle.sudoFill.current)
        .overlay(alignment: .bottom) {
            TerminalStatusPill(items: statusItems)
                .padding(.bottom, 12)
                .accessibilityLabel(Text(verbatim: l(.terminalStatusLabel) + ": " + statusItems.joined(separator: ", ")))
        }
    }

    private var statusItems: [String] {
        var items = [summary.address]
        if let os = summary.osName ?? handle.session.detectedOS { items.append(os) }
        items.append(l(.terminalSize, handle.terminal.cols, handle.terminal.rows))
        return items
    }

    @ViewBuilder private func overlay(for state: SessionState) -> some View {
        switch state {
        case .connected:
            EmptyView()
        case .connecting(let progress):
            Scrim()
            ConnectingCard(summary: summary, progress: progress, title: l(.sessionConnectingTitle, summary.name)) {
                handle.session.disconnect()
            }
            .frame(maxHeight: .infinity)
        case .waitingForUser(let prompt, _):
            Scrim()
            SessionPromptCard(prompt: prompt, host: summary, secretRejected: handle.session.secretRejected) {
                handle.session.answer($0, to: prompt)
            }
            .frame(maxHeight: .infinity)
        case .reconnecting(let attempt, let next):
            ReconnectingBanner(attempt: attempt, next: next) { handle.session.retryNow() }
                .padding(.top, 8)
        case .failed(let failure):
            Scrim()
            EndedCard(
                summary: summary,
                status: .failed,
                title: l(.sessionFailedTitle, summary.name),
                hop: SessionPresentation.failedHop(handle.session.failedAt, localizer: l),
                message: l.message(for: failure),
                primary: (l(.sessionRetry), { handle.session.retry() }),
                editHost: handle.hostID.map { id in { window.editHost(id) } },
                close: { window.requestClose(handle.id) }
            )
            .frame(maxHeight: .infinity)
        case .disconnected(let end):
            Scrim(strength: .soft)
            EndedCard(
                summary: summary,
                status: .idle,
                title: endTitle(end),
                message: endMessage(end),
                primary: (l(.sessionReconnect), { handle.session.retry() }),
                editHost: nil,
                close: { window.requestClose(handle.id) }
            )
            .frame(maxHeight: .infinity)
        }
    }

    private func endTitle(_ end: SessionEnd) -> String {
        switch end {
        case .exited: l(.sessionExitedTitle, summary.name)
        case .screenLocked, .disconnected: l(.sessionDisconnectedTitle, summary.name)
        }
    }

    private func endMessage(_ end: SessionEnd) -> String {
        switch end {
        case .exited(let status): l(.sessionExitedMessage, Int(status))
        case .screenLocked: l(.sessionDisconnectedLocked)
        case .disconnected: l(.sessionDisconnectedMessage)
        }
    }

    private func inputErrorText(_ error: any Error) -> String {
        if let error = error as? any DomainError { return l.message(for: error) }
        return l(.errorUnexpected)
    }

    private func sudoFailureText(_ failure: SudoFillOffer.Failure) -> String {
        switch failure {
        case .store(let error): l(error)
        case .unavailable: l(.sudoFillUnavailable)
        case .other: l(.errorUnexpected)
        }
    }

    private func refusalText(_ refusal: TerminalRequestRefusal) -> String {
        switch refusal {
        case .pasteTooLarge(let maximum):
            l(.securityRefusedTooLarge, Int64(maximum).formatted(.byteCount(style: .memory).locale(l.locale)))
        case .approvalPending:
            l(.securityRefusedPending)
        }
    }
}

struct DropNotice: Equatable {
    let id = UUID()
    var count: Int
    var directory: String
}

/// Confirms where dropped files are uploading, in the style of the drop target.
private struct DropNoticeCard: View {
    let notice: DropNotice
    let summary: HostSummary
    @Environment(\.localizer) private var l

    var body: some View {
        HStack(spacing: 16) {
            HostTile(symbol: .system("arrow.up"), color: summary.color, size: 52)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: l(.filesDropUploading, notice.count, summary.name))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Label {
                    Text(verbatim: notice.directory)
                        .font(PrismTextStyle.monoCaption.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                } icon: {
                    Image(systemName: "folder").foregroundStyle(PrismColorToken.inkTertiary)
                }
            }
            Spacer(minLength: 12)
            Text(verbatim: l(.filesDropOptionHint))
                .font(PrismTextStyle.caption.font)
                .foregroundStyle(PrismColorToken.inkTertiary)
                .frame(width: 130, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .frame(width: 520)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .combine)
    }
}

/// Dims what is under a card so the card reads first.
struct Scrim: View {
    enum Strength {
        /// Under a card that needs an answer.
        case modal
        /// Under a card about a session that ended, whose last output stays readable.
        case soft
    }

    var strength: Strength = .modal
    @Environment(\.colorScheme) private var colorScheme

    /// Light terminal text on a dark background stays bright under a thin layer, so dark
    /// needs a denser one than light for the card to read first.
    static func opacity(_ strength: Strength, isDark: Bool) -> Double {
        switch (strength, isDark) {
        case (.modal, false): 0.55
        case (.modal, true): 0.82
        case (.soft, false): 0.35
        case (.soft, true): 0.6
        }
    }

    var body: some View {
        Rectangle()
            .fill(PrismColorToken.background)
            .opacity(Self.opacity(strength, isDark: colorScheme == .dark))
            .ignoresSafeArea()
            .allowsHitTesting(true)
            .accessibilityHidden(true)
    }
}

/// Progress of a connection, one row per hop.
struct ConnectingCard: View {
    let summary: HostSummary
    let progress: ConnectProgress
    let title: String
    let onCancel: () -> Void
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(spacing: 0) {
            HostTile(symbol: summary.symbol, color: summary.color, size: 56)
                .statusRing(.connecting, tileSize: 56)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            if progress.hops.count > 1, let active = progress.activeHop {
                Text(verbatim: l(.sessionConnectingHopOf, String(active + 1), String(progress.hops.count)))
                    .font(PrismTextStyle.callout.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .padding(.top, 4)
            }
            if !progress.hops.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(progress.hops.enumerated()), id: \.offset) { index, hop in
                        hopRow(hop, index: index)
                        if index < progress.hops.count - 1 {
                            PrismHairline()
                        }
                    }
                }
                .padding(.horizontal, 12)
                .background {
                    let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                    shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                }
                .padding(.top, 14)
            }
            Button(action: onCancel) { Text(verbatim: l(.sessionCancel)) }
                .buttonStyle(.prism(.secondary, fullWidth: true))
                .keyboardShortcut(.cancelAction)
                .padding(.top, 18)
        }
        .padding(24)
        .frame(width: 400)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
    }

    private func hopRow(_ hop: RouteHop, index: Int) -> some View {
        let active = progress.activeHop ?? 0
        let status: ConnectionStatus = index < active ? .connected : (index == active ? .connecting : .idle)
        let current = progress.phase == .authenticating ? l(.sessionConnectingHopSigningIn) : l(.sessionConnectingHopActive)
        let text = index < active ? l(.sessionConnectingHopDone) : (index == active ? current : l(.sessionConnectingHopWaiting))
        let role = index == progress.hops.count - 1 ? l(.sessionConnectingHopTarget) : l(.sessionConnectingHopJump)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: hop.name)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                // The address wraps rather than being cut: it is what tells two jump hosts apart.
                Text(verbatim: role + "\u{00A0}\u{00B7} " + hop.address)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            StatusLabel(text, status: status, size: .small)
                .fixedSize()
        }
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

/// A connection that ended or failed, with what the user can do next.
private struct EndedCard: View {
    let summary: HostSummary
    let status: ConnectionStatus
    let title: String
    var hop: String? = nil
    let message: String
    let primary: (String, () -> Void)
    let editHost: (() -> Void)?
    let close: () -> Void
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(spacing: 0) {
            HostTile(symbol: summary.symbol, color: summary.color, size: 56)
                .statusRing(status, tileSize: 56)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            if let hop {
                Text(verbatim: hop)
                    .font(PrismTextStyle.callout.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            Text(verbatim: message)
                .font(PrismTextStyle.callout.font)
                .foregroundStyle(status == .failed ? PrismColorToken.statusBadText : PrismColorToken.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            VStack(spacing: 8) {
                Button(action: primary.1) { Text(verbatim: primary.0) }
                    .buttonStyle(.prism(.primary, fullWidth: true))
                    .keyboardShortcut(.defaultAction)
                if let editHost {
                    Button(action: editHost) { Text(verbatim: l(.sessionEditHost)) }
                        .buttonStyle(.prism(.secondary, fullWidth: true))
                }
                Button(action: close) { Text(verbatim: l(.sessionCloseTab)) }
                    .buttonStyle(.prism(.secondary, fullWidth: true))
            }
            .padding(.top, 18)
        }
        .padding(24)
        .frame(width: 400)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
    }
}

/// Shown over a terminal whose connection was lost while it tries again.
private struct ReconnectingBanner: View {
    let attempt: Int
    let next: Date?
    let onRetry: () -> Void
    @Environment(\.localizer) private var l

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 12) {
                StatusGlyph(status: .connecting, diameter: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: l(.sessionReconnectingAttempt, attempt))
                        .font(PrismTextStyle.bodyEmphasis.font)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: nextText(now: context.date))
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                }
                Spacer(minLength: 12)
                Button(action: onRetry) { Text(verbatim: l(.sessionRetryNow)) }
                    .buttonStyle(.prism(.secondary, size: .small))
            }
            .padding(.horizontal, 16)
            .frame(width: 420, height: 56)
            .prismGlass(in: Capsule(), level: .strong, shadow: .float)
            .accessibilityElement(children: .combine)
        }
    }

    private func nextText(now: Date) -> String {
        guard let next, next > now else { return l(.sessionReconnectingNow) }
        return l(.sessionReconnectingNext, l.countdown(to: next, now: now))
    }
}

/// Searches the scrollback of the terminal.
struct FindBar: View {
    @Bindable var handle: SessionHandle
    @FocusState private var focused: Bool
    @State private var summary: (index: Int, total: Int) = (0, 0)
    @Environment(\.localizer) private var l

    var body: some View {
        HStack(spacing: 8) {
            PrismSearchField(text: $handle.findText, prompt: l(.findPlaceholder), clearLabel: l(.commonClear), focus: $focused)
                .frame(width: 240)
                .onSubmit { step(forward: true) }
            Text(verbatim: countText)
                .font(PrismTextStyle.monoCaption.font)
                .foregroundStyle(PrismColorToken.inkTertiary)
                .frame(minWidth: 64)
            PrismIconButton(systemImage: "chevron.up", accessibilityLabel: l(.findPrevious), diameter: 26) { step(forward: false) }
            PrismIconButton(systemImage: "chevron.down", accessibilityLabel: l(.findNext), diameter: 26) { step(forward: true) }
            Button { close() } label: { Text(verbatim: l(.commonDone)) }
                .buttonStyle(.prism(.secondary, size: .small))
                .keyboardShortcut(.cancelAction)
        }
        .padding(8)
        .prismGlass(in: Capsule(), level: .strong, shadow: .float)
        // The field joins the window after this view appears, and focus set before that
        // is lost; the next turn of the main queue finds it in place.
        .onChange(of: handle.findRequest, initial: true) {
            DispatchQueue.main.async { focused = true }
        }
        // Reopening recreates this view while the query stays on the handle:
        // run it again instead of reporting no matches for a query never run.
        .onAppear {
            if !handle.findText.isEmpty { step(forward: true) }
        }
        .onChange(of: handle.findText) { _, _ in step(forward: true) }
    }

    private var countText: String {
        if handle.findText.isEmpty { return "" }
        if summary.total == 0 { return l(.findNone) }
        return l(.findCount, summary.index, summary.total)
    }

    private func step(forward: Bool) {
        let term = handle.findText
        guard !term.isEmpty else {
            handle.terminal.clearSearch()
            summary = (0, 0)
            return
        }
        _ = forward ? handle.terminal.findNext(term) : handle.terminal.findPrevious(term)
        summary = handle.terminal.searchMatchSummary(term)
    }

    private func close() {
        handle.terminal.clearSearch()
        handle.isFinding = false
    }
}

/// Asks before a paste that can run commands, a clipboard write from the server, or a link.
private struct SecurityQuestionCard: View {
    let question: TerminalSecurityQuestion
    let hostName: String
    let onAnswer: (Bool) -> Void
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(PrismColorToken.statusWarnText)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: message)
                .font(PrismTextStyle.callout.font)
                .foregroundStyle(PrismColorToken.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            ScrollView {
                Text(verbatim: preview)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
            }
            .padding(.top, 14)
            if notShown > 0 {
                Text(verbatim: l(.securityPreviewNotShown, notShown))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            }
            VStack(spacing: 8) {
                Button { onAnswer(true) } label: { Text(verbatim: confirm) }
                    .buttonStyle(.prism(.primary, fullWidth: true))
                    .keyboardShortcut(.defaultAction)
                Button { onAnswer(false) } label: { Text(verbatim: l(.commonCancel)) }
                    .buttonStyle(.prism(.secondary, fullWidth: true))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 18)
        }
        .padding(24)
        .frame(width: 460)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        switch question {
        case .paste: l(.securityPasteTitle)
        case .clipboardWrite: l(.securityClipboardTitle, hostName)
        case .link: l(.securityLinkTitle)
        }
    }

    private var message: String {
        switch question {
        case .paste: l(.securityPasteMessage)
        case .clipboardWrite: l(.securityClipboardMessage)
        case .link: l(.securityLinkMessage)
        }
    }

    private var confirm: String {
        switch question {
        case .paste: l(.securityPasteConfirm)
        case .clipboardWrite: l(.securityClipboardConfirm)
        case .link: l(.securityLinkConfirm)
        }
    }

    private var symbol: String {
        switch question {
        case .paste: "doc.on.clipboard"
        case .clipboardWrite: "list.clipboard"
        case .link: "link"
        }
    }

    private var rawText: String {
        switch question {
        case .paste(let value), .clipboardWrite(let value): value
        case .link(let url): url.absoluteString
        }
    }

    /// Hidden characters are written as code points so nothing hides in the preview.
    private var preview: String {
        TerminalTextVisibility.visible(String(rawText.prefix(4000)))
    }

    private var notShown: Int { max(0, rawText.count - 4000) }
}
