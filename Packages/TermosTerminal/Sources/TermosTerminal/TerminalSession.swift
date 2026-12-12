import AppKit
import SwiftTerm
import TermosCore

/// Receives coalesced output batches before they reach the terminal.
///
/// Runs off the main thread on the feed queue. Called at most once per
/// display frame with up to one batch. Reserved for a future opt-in prompt
/// detector; the session itself never decodes bytes.
public typealias TerminalByteTap = @Sendable (Data) -> Void

/// Owns one SwiftTerm terminal and its pipeline for one `TerminalIO`.
///
/// The session creates its view, pumps output through a frame paced queue,
/// and forwards input and resizes to the IO. Parsing continues while the
/// view is hidden; rendering suspends on its own through
/// `suspendsRenderingWhenNotVisible`.
///
/// Per session the feed queue holds at most 1 MiB plus one 64 KiB
/// read. Each flush copies up to 256 KiB into the parser. The local PTY
/// adds a 64 KiB stage and 1 MiB input queue. A tap owns any copies it keeps.
@MainActor
@Observable
public final class TerminalSession: TerminalViewDelegate {
    private let io: any TerminalIO
    /// The SwiftTerm view this session owns. The session sets its delegate,
    /// paste gate and handlers at creation: replacing them bypasses the link,
    /// clipboard and paste policy, so hosts must go through the session.
    public let terminalView: TermosTerminalView

    public var appearance: TerminalAppearance {
        didSet { applyAppearance() }
    }
    /// Security policy for link, clipboard, paste and image decisions.
    ///
    /// Image and parser limits are captured when the session is created:
    /// SwiftTerm exposes no public API to adjust them on a running
    /// terminal, so changing `allowKittyImages` or
    /// `maxKittyImageBytesPerScreen` requires a new session. All other
    /// rules are consulted per request and apply immediately.
    public var policy: TerminalSecurityPolicy
    public var securityDelegate: (any TerminalSecurityDelegate)?
    public var byteTap: TerminalByteTap? {
        didSet { pushTap() }
    }    /// Receives file URLs dropped on the terminal. The app decides the drop
    /// meaning; the session never touches the files itself.
    public var onDropURLs: (([URL]) -> Void)?

    /// Fires on the main thread when the terminal reports changed rows.
    /// The app can mirror it for badges or diagnostics; the session uses it
    /// for `hasUnseenOutput` tracking.
    public var onUpdate: (() -> Void)?

    public private(set) var title = ""
    public private(set) var currentDirectory: String?
    public private(set) var bellCount = 0
    public private(set) var cols: Int
    public private(set) var rows: Int
    /// Set when output arrives while the view is hidden, cleared on show.
    public private(set) var hasUnseenOutput = false
    public private(set) var isRunning = true
    public private(set) var usesMetalRenderer = false

    public private(set) var transportError: (any Error)?
    private let pump: FeedPump
    private let pumpQueue = DispatchQueue(label: "com.termos.terminal.pump", qos: .userInitiated)
    nonisolated private let pipeline = PipelineBox()
    private var viewVisible = false
    /// Largest OSC 52 clipboard write held for approval. Larger writes are
    /// denied outright instead of piling unbounded text in approval tasks.
    private static let maxClipboardApprovalBytes = 1 << 20

    /// Coalesces hidden-output badges so one frame's feeds notify once.
    private let unseenTracker = UnseenTracker()
    /// Approval tasks awaiting a user dialog. Cancelled by `dispose`.
    private var approvalTasks: [Task<Void, Never>] = []
    /// Whether a clipboard approval dialog is already pending. New OSC 52
    /// writes are denied while one waits, so concurrent requests cannot
    /// pile unbounded text in approval tasks.
    private var clipboardApprovalPending = false
    /// Permanent disposal already ran. Temporary hiding uses `setViewVisible`.
    private var disposed = false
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
        self.policy = policy
        self.securityDelegate = securityDelegate

        var options = TerminalOptions()
        options.cols = 80
        options.rows = 24
        options.scrollback = max(0, scrollbackLimit)
        options.enableSixelReported = false
        options.kittyGraphics.storageLimitBytesPerScreen = policy.allowKittyImages
            ? UInt32(clamping: policy.maxKittyImageBytesPerScreen)
            : 0
        let font = Self.resolveFont(name: appearance.fontName, size: appearance.fontPointSize)
        let view = TermosTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), font: font, options: options)
        self.terminalView = view
        self.cols = view.terminalDimensions.cols
        self.rows = view.terminalDimensions.rows

        let sender = view.feedSender
        let unseen = unseenTracker
        let pump = FeedPump(sink: { batch in
            sender.feed(byteArray: Array(batch)[...])
            // Badges must not depend on frame effects: every completed feed
            // while hidden marks unseen output, even for a detached view.
            unseen.noteFeed()
        }, tap: byteTap)
        self.pump = pump
        unseen.onFirstFeed = { [weak self] in
            Task { @MainActor [weak self] in
                self?.markUnseenFromFeed()
            }
        }

        view.terminalDelegate = self
        view.notifyUpdateChanges = true
        view.suspendsRenderingWhenNotVisible = true
        view.pasteGate = { [weak self] text, commit in
            // A gone session denies: returning false would fall through to
            // an ungated paste of unapproved bytes.
            guard let self else { return true }
            return self.deferPasteIfNeeded(text: text, commit: commit)
        }
        view.dropHandler = { [weak self] urls in
            self?.onDropURLs?(urls)
        }
        view.fontSizeHandler = { [weak self] delta in
            self?.adjustFontSize(delta: delta)
        }
        view.didMoveToWindowHandler = { [weak self] in
            self?.enableMetalIfPossible()
        }

        applyAppearance()

        startPipeline()
    }

    deinit {
        pump.cancel()
        pipeline.shutdown()
    }

    /// Enables the Metal renderer once the view joins a window. SwiftTerm
    /// requires the window for drawable setup; enabling earlier leaves the
    /// frame driver without a present path. Retries a few times because the
    /// first join can race drawable creation.
    private func enableMetalIfPossible(attempt: Int = 0) {        guard !usesMetalRenderer else { return }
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
        let colors = appearance.palette.nsColors
        terminalView.font = Self.resolveFont(name: appearance.fontName, size: appearance.fontPointSize)
        terminalView.installColors(appearance.palette.swiftTermColors)
        terminalView.nativeForegroundColor = colors.foreground
        terminalView.nativeBackgroundColor = colors.background
        terminalView.caretColor = colors.cursor
        terminalView.selectedTextBackgroundColor = colors.selection
        terminalView.layer?.backgroundColor = colors.background.cgColor
        terminalView.setCursorStyle(appearance.cursor.swiftTermStyle)
    }

    /// Changes the scrollback limit in lines, effective immediately.
    public func setScrollbackLimit(_ lines: Int) {
        terminalView.changeScrollback(max(0, lines))
    }

    /// Tells the session whether its view is on screen. Output that arrives
    /// while hidden sets `hasUnseenOutput`; showing clears it.
    public func setViewVisible(_ visible: Bool) {
        viewVisible = visible
        if visible {
            hasUnseenOutput = false
            unseenTracker.reset()
        }
    }

    /// Output feeds call this on the main thread. The flag is set only
    /// while the view stays hidden, so a show that lands first wins.
    private func markUnseenFromFeed() {
        guard !disposed, !viewVisible else { return }
        hasUnseenOutput = true
    }

    /// Selects the next match for `term` in scrollback.
    @discardableResult
    public func findNext(_ term: String) -> Bool {
        terminalView.findNext(term)
    }

    /// Selects the previous match for `term` in scrollback.
    @discardableResult
    public func findPrevious(_ term: String) -> Bool {
        terminalView.findPrevious(term)
    }

    /// Position of the current match among all matches for `term`.
    public func searchMatchSummary(_ term: String) -> (index: Int, total: Int) {
        terminalView.searchMatchSummary(term)
    }

    /// Clears the current search and its highlights.
    public func clearSearch() {
        terminalView.clearSearch()
    }

    /// Stops the pipeline and ends the IO. Queued bytes are dropped;
    /// only a natural EOF drains them first. The view keeps its scrollback.
    /// Temporary hiding uses `setViewVisible`; permanent tab closure uses
    /// `dispose`, which also releases delegates and pending approvals.
    public func stop() {
        pump.cancel()
        isRunning = false
        pipeline.shutdown()
    }

    /// Permanently tears the session down for tab closure. Unlike `stop`,
    /// this cancels pending approval dialogs, clears every host callback
    /// and detaches the view delegate so no later output can reach the app.
    /// The view keeps its last frame; `stop` is enough for temporary hiding.
    public func dispose() {
        guard !disposed else { return }
        disposed = true
        unseenTracker.reset()
        for task in approvalTasks {
            task.cancel()
        }
        approvalTasks.removeAll()
        clipboardApprovalPending = false
        onUpdate = nil
        onDropURLs = nil
        byteTap = nil
        setViewVisible(false)
        stop()
        terminalView.terminalDelegate = nil
        terminalView.pasteGate = nil
        terminalView.dropHandler = nil
        terminalView.fontSizeHandler = nil
        terminalView.didMoveToWindowHandler = nil
    }

    private func startPipeline() {
        let io = io
        let pump = pump
        let timer = Self.makeFlushTimer(pump: pump, queue: pumpQueue)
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
        pipeline.start(io: io, timer: timer, task: task)
    }

    /// Builds the frame timer outside actor isolation so its handler never
    /// carries MainActor isolation onto the pump queue.
    nonisolated private static func makeFlushTimer(pump: FeedPump, queue: DispatchQueue) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1 / 60, repeating: 1 / 60, leeway: .milliseconds(2))
        timer.setEventHandler {
            pump.scheduleTick()
        }
        timer.resume()
        return timer
    }

    private func noteOutputEnded() {
        isRunning = false
    }

    private func pushTap() {
        let tap = byteTap
        Task { [pump] in
            await pump.setTap(tap)
        }
    }

    private func adjustFontSize(delta: CGFloat) {
        var next = appearance
        if delta == 0 {
            next.fontSize = 13
        } else {
            next.fontSize = min(max(next.fontSize + delta, 9), 22)
        }
        appearance = next
    }

    private func deferPasteIfNeeded(text: String, commit: @escaping () -> Void) -> Bool {
        guard policy.pasteNeedsConfirmation(text) else { return false }
        // No delegate means no approval: consume the paste and send nothing.
        // Falling through would hand unapproved bytes to the shell.
        guard let delegate = securityDelegate else { return true }
        let task = Task { [weak self] in
            guard let self else { return }
            let approved = await delegate.confirmPaste(text: text)
            guard approved, !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.disposed else { return }
                commit()
            }
        }
        trackApproval(task)
        return true
    }

    /// Tracks an approval dialog task so `dispose` can cancel it.
    private func trackApproval(_ task: Task<Void, Never>) {
        approvalTasks.removeAll(where: \.isCancelled)
        approvalTasks.append(task)
    }

    private static func resolveFont(name: String, size: CGFloat) -> NSFont {
        if !name.isEmpty, let font = NSFont(name: name, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    // MARK: - TerminalViewDelegate

    public func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        cols = newCols
        rows = newRows
        io.resize(cols: newCols, rows: newRows)
    }

    public func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {
        self.title = title
    }

    public func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {
        guard let directory else {
            currentDirectory = nil
            return
        }
        if let url = URL(string: directory), url.isFileURL {
            currentDirectory = url.path
        } else {
            currentDirectory = directory
        }
    }

    public func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        if !io.write(Data(data)) { transportError = TerminalIOError.inputRejected }
    }

    public func scrolled(source: SwiftTerm.TerminalView, position: Double) {}

    public func requestOpenLink(source: SwiftTerm.TerminalView, request: TerminalLinkRequest) {
        openCheckedLink(request)
    }

    public func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {
        openLegacyLink(link)
    }

    /// Opens a link through SwiftTerm's checked opener. SwiftTerm blocks
    /// unsafe local files and confirms unusual targets; the session adds
    /// its own scheme policy and host approval on top. Without a delegate,
    /// anything needing approval is denied.
    private func openCheckedLink(_ request: TerminalLinkRequest) {
        let link = request.link
        switch policy.linkApproval(for: link) {
        case .denied:
            return
        case .allowed:
            guard request.isAllowedByDefaultPolicy(link) else { return }
            request.openDefault()
        case .needsApproval:
            guard let url = URL(string: link),
                  let delegate = securityDelegate,
                  request.isAllowedByDefaultPolicy(link)
            else { return }
            let task = Task { [weak self] in
                guard let self else { return }
                let approved = await delegate.confirmLinkOpen(url: url)
                guard approved, !Task.isCancelled else { return }
                await MainActor.run { [weak self, request] in
                    guard let self, !self.disposed else { return }
                    // Revalidate against both policies: neither may have
                    // widened while the dialog stood open.
                    guard self.policy.linkApproval(for: link) == .needsApproval,
                          request.isAllowedByDefaultPolicy(link)
                    else { return }
                    request.openDefault()
                }
            }
            trackApproval(task)
        }
    }

    /// Deprecated-path entry: the caller already carries a checked URL
    /// (SwiftTerm hands the approved target back through this method), so
    /// the session applies its own scheme policy before opening.
    private func openLegacyLink(_ link: String) {
        openLink(link)
    }

    private func openLink(_ link: String) {
        switch policy.linkApproval(for: link) {
        case .allowed:
            if let url = URL(string: link) {
                NSWorkspace.shared.open(url)
            }
        case .needsApproval:
            guard let url = URL(string: link), let delegate = securityDelegate else { return }
            Task {
                if await delegate.confirmLinkOpen(url: url) {
                    NSWorkspace.shared.open(url)
                }
            }
        case .denied:
            break
        }
    }

    public func bell(source: SwiftTerm.TerminalView) {
        bellCount += 1
        NSSound.beep()
    }

    public func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        switch policy.clipboardWriteApproval() {
        case .allowed:
            writeClipboard(text)
        case .denied:
            break
        case .needsApproval:
            // No delegate means no approval: deny rather than writing blind.
            guard let delegate = securityDelegate else { return }
            // One pending approval at a time, and bounded text: concurrent
            // OSC 52 writes must not pile unbounded payloads in tasks.
            guard !clipboardApprovalPending,
                  text.utf8.count <= Self.maxClipboardApprovalBytes
            else { return }
            clipboardApprovalPending = true
            let task = Task { [weak self] in
                guard let self else { return }
                let approved = await delegate.confirmClipboardWrite(text: text)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.clipboardApprovalPending = false
                    guard approved, !Task.isCancelled, !self.disposed else { return }
                    // Revalidate: the policy may have tightened to deny
                    // while the dialog stood open.
                    guard self.policy.clipboardWriteApproval() == .needsApproval else { return }
                    self.writeClipboard(text)
                }
            }
            trackApproval(task)
        }
    }

    private func writeClipboard(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }

    public func clipboardRead(source: SwiftTerm.TerminalView) -> Data? {
        nil
    }

    public func kittyClipboardCapabilities(source: SwiftTerm.TerminalView) -> KittyClipboardCapabilities {
        []
    }

    public func kittyClipboardAvailableMimeTypes(
        source: SwiftTerm.TerminalView,
        location: KittyClipboardLocation
    ) -> [String]? {
        nil
    }

    public func kittyClipboardRead(
        source: SwiftTerm.TerminalView,
        location: KittyClipboardLocation,
        mimeType: String
    ) -> KittyClipboardReadResult? {
        nil
    }

    public func kittyClipboardWrite(
        source: SwiftTerm.TerminalView,
        location: KittyClipboardLocation,
        content: KittyClipboardWriteContent
    ) -> KittyClipboardWriteResult {
        .unsupported
    }

    public func kittyClipboardRequestPermission(
        source: SwiftTerm.TerminalView,
        request: KittyClipboardPermissionRequest
    ) -> KittyClipboardPermissionResult {
        .deny
    }

    public func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}

    public func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {
        if !viewVisible {
            hasUnseenOutput = true
        }
        onUpdate?()
    }

    public func notification(source: SwiftTerm.TerminalView, title: String, body: String) {}

    public func progressReport(source: SwiftTerm.TerminalView, report: Terminal.ProgressReport) {}
}

/// Coalesces hidden-output badges so one frame's feeds notify once.
///
/// Thread safe: feeds arrive on the pump queue while visibility flips on
/// the main thread. The first feed of a hidden stint fires `onFirstFeed`
/// exactly once; showing resets the stint.
private final class UnseenTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    var onFirstFeed: (() -> Void)?

    func noteFeed() {
        var handler: (() -> Void)?
        lock.withLock {
            if armed {
                handler = nil
            } else {
                armed = true
                handler = onFirstFeed
            }
        }
        handler?()
    }

    func reset() {
        lock.withLock { armed = false }
    }
}

/// Owns the cancellable pipeline pieces so both `stop` and `deinit` tear
/// them down. Internals stay under one lock; closing the IO is safe from any
/// thread.
private final class PipelineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var task: Task<Void, Never>?
    private var io: (any TerminalIO)?
    private var stopped = false

    func start(io: any TerminalIO, timer: DispatchSourceTimer, task: Task<Void, Never>) {
        lock.withLock {
            self.io = io
            self.timer = timer
            self.task = task
        }
    }

    func outputEnded() {
        lock.withLock {
            timer?.cancel()
            timer = nil
            task = nil
        }
    }

    func shutdown() {
        let (timer, task, io): (DispatchSourceTimer?, Task<Void, Never>?, (any TerminalIO)?) = lock.withLock {
            guard !stopped else { return (nil, nil, nil) }
            stopped = true
            let parts = (self.timer, self.task, self.io)
            self.timer = nil
            self.task = nil
            self.io = nil
            return parts
        }
        timer?.cancel()
        task?.cancel()
        io?.close()
    }
}

extension TerminalPalette {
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
