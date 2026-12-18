import AppKit
import SwiftTerm
import TermosCore

/// Receives coalesced output batches before they reach the terminal.
///
/// Runs off the main thread on the feed queue. A display frame can deliver
/// multiple slices of up to 256 KiB. Reserved for a future opt-in prompt
/// detector; the session itself never decodes bytes.
public typealias TerminalByteTap = @Sendable (Data) -> Void

public enum TerminalZoomAction: Sendable {
    case zoomIn
    case zoomOut
    case reset
}

/// Owns one SwiftTerm terminal and its pipeline for one `TerminalIO`.
///
/// The session creates its view, pumps output through a frame paced queue,
/// and forwards input and resizes to the IO. Parsing continues while the
/// view is hidden; rendering suspends on its own through
/// `suspendsRenderingWhenNotVisible`.
///
/// Per session the feed queue holds at most 1 MiB plus one 64 KiB
/// read. Each slice copies up to 256 KiB into the parser. The local PTY
/// adds a 64 KiB stage and a single 64 KiB input chunk. A tap owns any copies it keeps.
@MainActor
@Observable
public final class TerminalSession {
    private let io: any TerminalIO
    let terminalView: TermosTerminalView
    let bridge = Bridge()

    public var dimensions: (cols: Int, rows: Int) {
        let grid = terminalView.terminalDimensions
        return (grid.cols, grid.rows)
    }

    public var visibleRows: [String] {
        terminalView.visibleRowsText(0..<dimensions.rows)
    }

    package var renderedFrames: Int { terminalView.diagnostics.renders }
    package var queuedPeak: Int { get async { await pump.highWater } }

    public var appearance: TerminalAppearance {
        didSet {
            if !zooming { configuredFontSize = appearance.fontSize }
            applyAppearance()
        }
    }
    @ObservationIgnored private var configuredFontSize: CGFloat
    @ObservationIgnored private var zooming = false
    /// When the terminal last reported changed rows. Not observable.
    @ObservationIgnored public private(set) var lastUpdate = ContinuousClock.now
    @ObservationIgnored var settleTask: Task<Void, Never>?
    var settleDelay = Duration.milliseconds(80)

    /// Font points relative to the last font size set through `appearance`.
    public var currentZoom: CGFloat {
        get { appearance.fontSize - configuredFontSize }
        set {
            guard !disposed, !newValue.isNaN else { return }
            let range = TerminalAppearance.fontSizeRange
            let size = min(max(configuredFontSize + newValue, range.lowerBound), range.upperBound)
            guard size != appearance.fontSize else { return }
            zooming = true
            defer { zooming = false }
            appearance.fontSize = size
        }
    }

    /// The host handles shortcut and menu requests when this callback is set.
    public var onZoomRequest: ((TerminalZoomAction) -> Void)?
    public var policy: TerminalSecurityPolicy
    public var securityDelegate: (any TerminalSecurityDelegate)? {
        didSet { approval?.cancel() }
    }
    public var byteTap: TerminalByteTap? {
        didSet { pushTap() }
    }
    /// Receives file URLs dropped on the terminal. The app decides the drop
    /// meaning; the session never touches the files itself.
    public var onDropURLs: (([URL]) -> Void)?
    public var dropDelegate: (any TerminalDropDelegate)? {
        get { terminalView.dropDelegate }
        set { terminalView.dropDelegate = newValue }
    }

    /// Fires on the main thread when the terminal reports changed rows.
    public var onUpdate: (() -> Void)?
    /// Fires on the main thread once the terminal has reported no changed rows for
    /// `settleDelay`. Heavy output postpones it, so it costs nothing per frame.
    public var onSettled: (@MainActor () -> Void)? {
        didSet { if onSettled == nil { settleTask?.cancel(); settleTask = nil } }
    }
    /// Fires on the main thread when the user types or pastes into the terminal.
    public var onUserInput: (@MainActor () -> Void)?
    /// Asked before an unmodified Tab goes to the shell. Returns true when the host took
    /// the key, which then does not reach the shell.
    public var onTab: (@MainActor () -> Bool)?

    public private(set) var title = ""
    public private(set) var currentDirectory: String?
    public private(set) var bellCount = 0
    public private(set) var cols: Int
    public private(set) var rows: Int
    /// Set when output arrives while the view is hidden, cleared on show.
    public private(set) var hasUnseenOutput = false
    public private(set) var isRunning = true
    /// Whether text is selected. Observable, for enabling Copy.
    public private(set) var hasSelection = false
    public private(set) var usesMetalRenderer = false

    /// The error from the most recent failed input write, cleared by the next
    /// write that succeeds. Input after a failure is still sent.
    public private(set) var inputError: (any Error)?
    /// Set when the output side ends with a failure.
    public private(set) var transportError: (any Error)?
    private let pump: FeedPump
    private let feedClock: FeedClock
    private let input: AsyncStream<PendingInput>.Continuation
    private var inputTask: Task<Void, Never>?
    nonisolated private let pipeline = PipelineBox()
    private var viewVisible = false
    private static let maximumPasteBytes = 64 << 20

    /// Coalesces hidden-output badges so one frame's feeds notify once.
    let unseenTracker = UnseenTracker()
    private(set) var approval: Task<Void, Never>?
    var checkedOpen: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private(set) var disposed = false
    private let log = AppLog(category: .terminal)

    public init(
        io: any TerminalIO,
        appearance: TerminalAppearance = TerminalAppearance(),
        policy: TerminalSecurityPolicy = TerminalSecurityPolicy(),
        securityDelegate: (any TerminalSecurityDelegate)? = nil,
        scrollbackLimit: Int = 10_000,
        byteTap: TerminalByteTap? = nil
    ) {
        self.io = io
        self.appearance = appearance
        self.configuredFontSize = appearance.fontSize
        self.policy = policy
        self.securityDelegate = securityDelegate
        let (inputStream, input) = AsyncStream.makeStream(of: PendingInput.self)
        self.input = input

        let options = ParserLimits.options(history: scrollbackLimit)
        historyLimit = options.scrollback
        let font = Self.resolveFont(name: appearance.fontName, size: appearance.fontPointSize)
        let view = TermosTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), font: font, options: options)
        self.terminalView = view
        self.cols = view.terminalDimensions.cols
        self.rows = view.terminalDimensions.rows

        let sender = view.feedSender
        let filter = ControlStringFilter()
        let unseen = unseenTracker
        let pump = FeedPump(sink: { batch in
            sender.feed(byteArray: filter.filter(batch)[...])
            // Badges must not depend on frame effects: every completed feed
            // while hidden marks unseen output, even for a detached view.
            unseen.noteFeed()
        }, tap: byteTap)
        self.pump = pump
        self.feedClock = FeedClock(pump: pump)
        unseen.onFirstFeed = { [weak self] generation in
            Task { @MainActor [weak self] in
                self?.markUnseenFromFeed(generation)
            }
        }

        bridge.owner = self
        view.terminalDelegate = bridge
        view.notifyUpdateChanges = true
        view.isHidden = true
        view.suspendsRenderingWhenNotVisible = true
        view.pasteGate = { [weak self] in self?.paste($0) }
        view.dropHandler = { [weak self] urls in
            self?.onDropURLs?(urls)
        }
        view.fontSizeHandler = { [weak self] delta in
            if delta == 0 { self?.resetZoom() }
            else if delta > 0 { self?.zoomIn() }
            else { self?.zoomOut() }
        }
        view.didMoveToWindowHandler = { [weak self, weak view] in
            guard let self, let view else { return }
            feedClock.bind(to: view)
            enableMetalIfPossible()
        }
        view.visibilityChangedHandler = { [weak feedClock] in feedClock?.refresh() }
        view.selectionChangedHandler = { [weak self] in self?.refreshSelection() }
        feedClock.bind(to: view)

        applyAppearance()

        startPipeline()
        inputTask = Task.detached { [weak self, io] in
            var failing = false
            for await message in inputStream {
                if Task.isCancelled { return }
                do {
                    try await message.write(to: io)
                    if failing {
                        failing = false
                        await self?.noteInputRecovered()
                    }
                } catch {
                    if Task.isCancelled { return }
                    failing = true
                    await self?.noteInputError(error)
                }
            }
        }
    }

    isolated deinit {
        dispose()
    }

    var shutdownRenderer: @MainActor (TermosTerminalView) -> Bool = { $0.updateUiClosed() }
    private(set) var rendererShutdown: Task<Void, Never>?

    /// Enables the Metal renderer once the view joins a window. SwiftTerm
    /// requires the window for drawable setup; enabling earlier leaves the
    /// frame driver without a present path. Retries a few times because the
    /// first join can race drawable creation.
    private func enableMetalIfPossible(attempt: Int = 0) {
        guard !disposed, !usesMetalRenderer else { return }
        guard terminalView.window != nil else { return }
        do {
            try terminalView.setUseMetal(true)
            usesMetalRenderer = terminalView.isUsingMetalRenderer
        } catch {
            usesMetalRenderer = false
            log.logger.info("Metal renderer unavailable, using CoreGraphics: \(error, privacy: .public)")
        }
        if !usesMetalRenderer, attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.enableMetalIfPossible(attempt: attempt + 1)
            }
        }
    }

    /// Restyles the running terminal without recreating its view.
    public func applyAppearance() {
        guard !disposed else { return }
        let colors = appearance.palette.nsColors
        terminalView.font = Self.resolveFont(name: appearance.fontName, size: appearance.fontPointSize)
        terminalView.installColors(appearance.palette.swiftTermColors)
        terminalView.nativeForegroundColor = colors.foreground
        let opacity = min(max(appearance.backgroundOpacity, 0), 1)
        terminalView.nativeBackgroundColor = colors.background.withAlphaComponent(opacity)
        terminalView.caretColor = colors.cursor
        terminalView.highlightsAllSearchMatches = true
        terminalView.searchMatchBackgroundColor = NSColor(hex: appearance.palette.searchMatch)
        terminalView.searchMatchForegroundColor = NSColor(hex: appearance.palette.searchMatchText)
        applySelectionColors()
        terminalView.setCursorStyle(appearance.cursor.swiftTermStyle)
    }

    /// True between a find step and `clearSearch`.
    private var searching = false

    /// SwiftTerm draws the current find match as the selection, so the selection takes the
    /// match colors while a search runs. Its default selection text is black, which
    /// disappears on a dark selection.
    private func applySelectionColors() {
        let palette = appearance.palette
        terminalView.selectedTextBackgroundColor = NSColor(hex: searching ? palette.currentMatch : palette.selection)
        terminalView.selectedTextForegroundColor = NSColor(hex: searching ? palette.currentMatchText : palette.selectionText)
    }

    private func setSearching(_ value: Bool) {
        guard searching != value else { return }
        searching = value
        applySelectionColors()
    }

    /// At 200 columns and 25 rows, the highest peak RSS measured by the
    /// debug memory probe was 84.6 MB with the default 10000 history lines
    /// and 266.5 MB at the 100000-line maximum. Each process parsed 262144
    /// full ASCII lines in one session without Metal. Other content can use more.
    public private(set) var historyLimit: Int

    package func resizeProbe(cols: Int, rows: Int) {
        terminalView.resize(cols: cols, rows: rows)
    }

    /// Each terminal keeps 10000 history lines by default. A limit of zero
    /// disables scrollback. Limits above 100000 are clamped.
    public func setScrollbackLimit(_ lines: Int) {
        let limit = min(max(0, lines), ParserLimits.maximumHistory)
        guard !disposed, historyLimit != limit else { return }
        historyLimit = limit
        terminalView.changeScrollback(limit)
    }

    /// Tells the session whether its view is on screen. Output that arrives
    /// while hidden sets `hasUnseenOutput`; showing clears it.
    public func setViewVisible(_ visible: Bool) {
        guard !disposed, visible != viewVisible else { return }
        unseenTracker.setVisible(visible)
        viewVisible = visible
        terminalView.isHidden = !visible
        if visible {
            hasUnseenOutput = false
            terminalView.needsDisplay = true
        }
    }

    /// Output feeds call this on the main thread. The flag is set only
    /// while the view stays hidden, so a show that lands first wins.
    private func markUnseenFromFeed(_ generation: UInt64) {
        guard !disposed, !viewVisible, unseenTracker.matches(generation) else { return }
        hasUnseenOutput = true
    }

    private func refreshSelection() {
        guard !disposed else { return }
        let active = terminalView.selectionActive
        if hasSelection != active { hasSelection = active }
    }

    /// The selected text, or nil when nothing is selected.
    public var selectedText: String? {
        terminalView.getSelection()
    }

    /// Copies the selection to the clipboard. Does nothing without a selection.
    public func copySelection() {
        guard !disposed, let text = terminalView.getSelection(), !text.isEmpty else { return }
        terminalView.clipboard.write(text)
    }

    /// Pastes the clipboard text through the same checks as `paste(_:)`.
    public func pasteFromClipboard() {
        guard !disposed, let text = terminalView.clipboard.read() else { return }
        paste(text)
    }

    public func selectAll() {
        guard !disposed else { return }
        terminalView.selectAll()
        refreshSelection()
    }

    public func clearSelection() {
        guard !disposed else { return }
        terminalView.selectNone()
        refreshSelection()
    }

    /// Erases the screen and the scrollback in the local terminal. Nothing
    /// is sent to the host, so the shell prompt reappears only when the
    /// host draws it again.
    public func clearBuffer() {
        guard !disposed else { return }
        terminalView.feedSender.feed(text: "\u{1b}[H\u{1b}[2J\u{1b}[3J")
    }

    /// Selects the next match for `term` in scrollback.
    @discardableResult
    public func findNext(_ term: String) -> Bool {
        setSearching(true)
        return terminalView.findNext(term)
    }

    /// Selects the previous match for `term` in scrollback.
    @discardableResult
    public func findPrevious(_ term: String) -> Bool {
        setSearching(true)
        return terminalView.findPrevious(term)
    }

    /// Position of the current match among all matches for `term`.
    public func searchMatchSummary(_ term: String) -> (index: Int, total: Int) {
        terminalView.searchMatchSummary(term)
    }

    /// Clears the current search and its highlights.
    public func clearSearch() {
        terminalView.clearSearch()
        setSearching(false)
    }

    /// Stops the pipeline and ends the IO. Queued bytes are dropped;
    /// only a natural EOF drains them first. The view keeps its scrollback.
    /// Temporary hiding uses `setViewVisible`; permanent tab closure uses
    /// `dispose`, which also releases delegates and pending approvals.
    public func stop() {
        feedClock.stop()
        pump.cancel()
        input.finish()
        inputTask?.cancel()
        isRunning = false
        pipeline.shutdown()
    }

    /// Permanently tears the session down for tab closure. Unlike `stop`,
    /// this cancels pending approval dialogs, clears every host callback
    /// and detaches the view delegate so no later output can reach the app.
    public func dispose() {
        guard !disposed else { return }
        disposed = true
        unseenTracker.setVisible(true)
        bridge.owner = nil
        approval?.cancel()
        approval = nil
        securityDelegate = nil
        onUpdate = nil
        onSettled = nil
        onUserInput = nil
        onTab = nil
        onZoomRequest = nil
        onDropURLs = nil
        dropDelegate = nil
        byteTap = nil
        stop()
        terminalView.terminalDelegate = nil
        terminalView.pasteGate = nil
        terminalView.dropHandler = nil
        terminalView.fontSizeHandler = nil
        terminalView.didMoveToWindowHandler = nil
        terminalView.visibilityChangedHandler = nil
        terminalView.selectionChangedHandler = nil
        terminalView.removeFromSuperview()
        rendererShutdown = Task { [pump, terminalView, shutdownRenderer] in
            await pump.abort()
            while !shutdownRenderer(terminalView) {
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    package func waitForRendererShutdown() async {
        await rendererShutdown?.value
    }

    private func startPipeline() {
        let io = io
        let pump = pump
        let task = Task.detached(priority: .userInitiated) { [weak self, io, pump] in
            var cause: (any Error)?
            do {
                while !Task.isCancelled {
                    try await pump.waitForRoom()
                    guard let chunk = try await io.read() else { break }
                    guard !chunk.isEmpty, chunk.count <= terminalChunkLimit else {
                        throw TerminalIOError.oversizedChunk
                    }
                    await pump.append(chunk)
                }
            } catch {
                cause = error
            }
            guard !Task.isCancelled else { return }
            await pump.drainRemaining()
            await pump.finish()
            let failure = cause
            await MainActor.run { [weak self] in
                guard let self, self.isRunning else { return }
                self.pipeline.outputEnded()
                if let failure { self.transportError = failure }
                self.noteOutputEnded()
            }
        }
        pipeline.start(io: io, task: task)
    }

    private func noteOutputEnded() {
        feedClock.stop()
        isRunning = false
    }

    private func pushTap() {
        guard !disposed else { return }
        let tap = byteTap
        Task { [pump] in
            await pump.setTap(tap)
        }
    }

    public func zoomIn() { requestZoom(.zoomIn) }

    public func zoomOut() { requestZoom(.zoomOut) }

    public func resetZoom() { requestZoom(.reset) }

    private func requestZoom(_ action: TerminalZoomAction) {
        guard !disposed else { return }
        if let onZoomRequest {
            onZoomRequest(action)
            return
        }
        switch action {
        case .zoomIn: currentZoom += 1
        case .zoomOut: currentZoom -= 1
        case .reset: currentZoom = 0
        }
    }

    /// Sends the captured UTF-8 bytes, framed only when bracketed paste is active.
    public func paste(_ text: String) {
        guard !disposed, !text.isEmpty else { return }
        guard text.utf8.count <= Self.maximumPasteBytes else {
            securityDelegate?.terminalRequestRefused(.pasteTooLarge(maximumBytes: Self.maximumPasteBytes))
            return
        }
        guard canRequest(.paste) else { return }
        if !policy.pasteNeedsConfirmation(text) {
            commitPaste(text)
            return
        }
        approve({ await $0.confirmPaste(text: text) }) { $0.commitPaste(text) }
    }

    private func commitPaste(_ text: String) {
        let bracketed = terminalView.terminalStateSnapshot().bracketedPasteMode
        onUserInput?()
        input.yield(.paste(text, bracketed: bracketed))
    }

    private func send(_ bytes: Data) {
        guard !disposed else { return }
        onUserInput?()
        input.yield(.bytes(bytes))
    }

    /// Gives the host the first answer to a Tab key. True when the host took it.
    func consumeTab() -> Bool {
        guard !disposed, let onTab else { return false }
        return onTab()
    }

    func noteUpdate() {
        guard onSettled != nil, !disposed else { return }
        lastUpdate = .now
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            while let self, !self.disposed {
                let remaining = self.settleDelay - (ContinuousClock.now - self.lastUpdate)
                if remaining <= .zero { break }
                try? await Task.sleep(for: remaining)
            }
            guard let self, !Task.isCancelled else { return }
            self.settleTask = nil
            self.onSettled?()
        }
    }

    private func noteInputError(_ error: any Error) {
        guard !disposed else { return }
        inputError = error
        securityDelegate?.terminalInputFailed(error)
    }

    private func noteInputRecovered() {
        guard !disposed else { return }
        inputError = nil
    }

    private func canRequest(_ request: TerminalApprovalRequest) -> Bool {
        guard approval != nil else { return true }
        securityDelegate?.terminalRequestRefused(.approvalPending(request))
        return false
    }

    private func approve(
        _ ask: @escaping @MainActor (any TerminalSecurityDelegate) async -> Bool,
        commit: @escaping @MainActor (TerminalSession) -> Void
    ) {
        guard !disposed, approval == nil, let delegate = securityDelegate else { return }
        approval = Task { [weak self] in
            defer { self?.approval = nil }
            guard !Task.isCancelled, await ask(delegate), !Task.isCancelled,
                  let self, !self.disposed else { return }
            commit(self)
        }
    }

    private func openCheckedLink(_ request: TerminalLinkRequest) {
        let link = request.link
        guard !disposed, canRequest(.link), securityDelegate != nil,
              link.utf8.count <= 8192,
              let url = policy.linkCandidate(link),
              request.isAllowedByDefaultPolicy(link) else { return }
        approve({ await $0.confirmLinkOpen(url: url) }) { session in
            guard session.policy.linkApproval(for: link) == .needsApproval,
                  request.isAllowedByDefaultPolicy(link) else { return }
            session.checkedOpen(url)
        }
    }

    private func copy(_ content: Data) {
        guard !disposed, canRequest(.clipboardWrite), securityDelegate != nil,
              content.count <= ParserLimits.clipboardBytes,
              policy.clipboardWriteApproval() != .denied,
              let text = String(data: content, encoding: .utf8) else { return }
        if policy.clipboardWriteApproval() == .allowed {
            terminalView.clipboard.write(text)
        } else {
            approve({ await $0.confirmClipboardWrite(text: text) }) { session in
                guard session.policy.clipboardWriteApproval() == .needsApproval else { return }
                session.terminalView.clipboard.write(text)
            }
        }
    }

    private static func resolveFont(name: String, size: CGFloat) -> NSFont {
        if !name.isEmpty, let font = NSFont(name: name, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    @MainActor final class Bridge: TerminalViewDelegate {
        weak var owner: TerminalSession?

        func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
            owner?.cols = newCols
            owner?.rows = newRows
            owner?.io.resize(cols: newCols, rows: newRows)
        }

        func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {
            owner?.title = title
        }

        func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {
            guard let directory else {
                owner?.currentDirectory = nil
                return
            }
            if let url = URL(string: directory), url.isFileURL {
                owner?.currentDirectory = url.path
            } else {
                owner?.currentDirectory = directory
            }
        }

        func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
            owner?.send(Data(data))
        }

        func scrolled(source: SwiftTerm.TerminalView, position: Double) {}

        func requestOpenLink(source: SwiftTerm.TerminalView, request: TerminalLinkRequest) {
            owner?.openCheckedLink(request)
        }

        func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {
        }

        func bell(source: SwiftTerm.TerminalView) {
            guard let owner else { return }
            owner.bellCount += 1
            NSSound.beep()
        }

        func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
            owner?.copy(content)
        }

        func clipboardRead(source: SwiftTerm.TerminalView) -> Data? {
            nil
        }

        func kittyClipboardCapabilities(source: SwiftTerm.TerminalView) -> KittyClipboardCapabilities {
            []
        }

        func kittyClipboardAvailableMimeTypes(
            source: SwiftTerm.TerminalView,
            location: KittyClipboardLocation
        ) -> [String]? {
            nil
        }

        func kittyClipboardRead(
            source: SwiftTerm.TerminalView,
            location: KittyClipboardLocation,
            mimeType: String
        ) -> KittyClipboardReadResult? {
            nil
        }

        func kittyClipboardWrite(
            source: SwiftTerm.TerminalView,
            location: KittyClipboardLocation,
            content: KittyClipboardWriteContent
        ) -> KittyClipboardWriteResult {
            .unsupported
        }

        func kittyClipboardRequestPermission(
            source: SwiftTerm.TerminalView,
            request: KittyClipboardPermissionRequest
        ) -> KittyClipboardPermissionResult {
            .deny
        }

        func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {
            owner?.onUpdate?()
            owner?.noteUpdate()
        }

        func notification(source: SwiftTerm.TerminalView, title: String, body: String) {}

        func progressReport(source: SwiftTerm.TerminalView, report: Terminal.ProgressReport) {}
    }
}

/// Coalesces hidden-output badges so one frame's feeds notify once.
///
/// Thread safe: feeds arrive on the pump queue while visibility flips on
/// the main thread. The first feed of a hidden stint fires `onFirstFeed`
/// exactly once; showing resets the stint.
final class UnseenTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var armed = false
    private var visible = false
    var onFirstFeed: (@Sendable (UInt64) -> Void)?

    func noteFeed() {
        let token: UInt64? = lock.withLock {
            guard !visible, !armed else { return nil }
            armed = true
            return generation
        }
        if let token { onFirstFeed?(token) }
    }

    func matches(_ token: UInt64) -> Bool {
        lock.withLock { token == generation && !visible && armed }
    }

    func setVisible(_ value: Bool) {
        lock.withLock {
            visible = value
            generation &+= 1
            armed = false
        }
    }
}

/// Owns the cancellable pipeline pieces so both `stop` and `deinit` tear
/// them down. Internals stay under one lock; closing the IO is safe from any
/// thread.
private final class PipelineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var io: (any TerminalIO)?
    private var stopped = false

    func start(io: any TerminalIO, task: Task<Void, Never>) {
        lock.withLock {
            self.io = io
            self.task = task
        }
    }

    func outputEnded() {
        lock.withLock {
            task = nil
        }
    }

    func shutdown() {
        let (task, io): (Task<Void, Never>?, (any TerminalIO)?) = lock.withLock {
            guard !stopped else { return (nil, nil) }
            stopped = true
            let parts = (self.task, self.io)
            self.task = nil
            self.io = nil
            return parts
        }
        task?.cancel()
        io?.close()
    }
}

private enum PendingInput: Sendable {
    case bytes(Data)
    case paste(String, bracketed: Bool)

    func write(to io: any TerminalIO) async throws {
        switch self {
        case .bytes(let bytes):
            try await io.write(bytes)
        case .paste(let text, let bracketed):
            if bracketed { try await io.write(Data("\u{1b}[200~".utf8)) }
            let bytes = text.utf8
            var start = bytes.startIndex
            while start != bytes.endIndex {
                try Task.checkCancellation()
                let end = bytes.index(start, offsetBy: terminalChunkLimit, limitedBy: bytes.endIndex) ?? bytes.endIndex
                try await io.write(Data(bytes[start..<end]))
                start = end
            }
            if bracketed { try await io.write(Data("\u{1b}[201~".utf8)) }
        }
    }
}

extension TerminalAnsiPalette {
    var swiftTermColors: [SwiftTerm.Color] {
        ansi.map { hex in
            let scale = { (v: TerminalHexColor) -> UInt16 in UInt16(v) * 257 }
            return SwiftTerm.Color(
                red: scale((hex >> 16) & 0xFF),
                green: scale((hex >> 8) & 0xFF),
                blue: scale(hex & 0xFF)
            )
        }
    }
}

extension TerminalCursorStyle {
    var swiftTermStyle: SwiftTerm.CursorStyle {
        switch self {
        case .blinkingBlock: return .blinkBlock
        case .steadyBlock: return .steadyBlock
        case .blinkingUnderline: return .blinkUnderline
        case .steadyUnderline: return .steadyUnderline
        case .blinkingBar: return .blinkBar
        case .steadyBar: return .steadyBar
        }
    }
}
