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
/// Memory under a flood stays bounded: the PTY stage holds at most 1 MiB,
/// the feed queue at most 8 MiB plus one in flight source chunk, and one
/// frame batch at most 4 MiB. A full queue stops the reader, so the child
/// throttles on a full kernel buffer instead of this process accumulating
/// memory.
@MainActor
@Observable
public final class TerminalSession: TerminalViewDelegate {
    public let io: any TerminalIO
    public let terminalView: TermosTerminalView

    public var appearance: TerminalAppearance {
        didSet { applyAppearance() }
    }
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

    private let pump: FeedPump
    private let pumpQueue = DispatchQueue(label: "com.termos.terminal.pump", qos: .userInitiated)
    nonisolated(unsafe) private let pipeline = PipelineBox()
    private var viewVisible = false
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
        let pump = FeedPump(sink: { batch in
            sender.feed(byteArray: Array(batch)[...])
        }, tap: byteTap)
        self.pump = pump

        view.terminalDelegate = self
        view.notifyUpdateChanges = true
        view.suspendsRenderingWhenNotVisible = true
        view.pasteGate = { [weak self] text, commit in
            guard let self else { return false }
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
        }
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
    public func stop() {
        Task { [pump] in
            await pump.abort()
        }
        pipeline.shutdown()
    }

    private func startPipeline() {
        let io = io
        let pump = pump
        let timer = Self.makeFlushTimer(pump: pump, queue: pumpQueue)
        let task = Task.detached(priority: .userInitiated) { [weak self, io, pump] in
            var graceful = false
            do {
                while !Task.isCancelled {
                    try await pump.waitForRoom()
                    guard let chunk = try await io.read() else {
                        graceful = true
                        break
                    }
                    await pump.append(chunk)
                }
            } catch {
                graceful = false
            }
            if graceful, !Task.isCancelled {
                await pump.drainRemaining()
            }
            await pump.finish()
            await MainActor.run { [weak self] in
                self?.pipeline.shutdown()
                self?.noteOutputEnded()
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
            Task { await pump.flushTick() }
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
        guard let delegate = securityDelegate else { return true }
        Task {
            if await delegate.confirmPaste(text: text) {
                commit()
            }
        }
        return true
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
        io.write(Data(data))
    }

    public func scrolled(source: SwiftTerm.TerminalView, position: Double) {}

    public func requestOpenLink(source: SwiftTerm.TerminalView, request: TerminalLinkRequest) {
        openLink(request.link)
    }

    public func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {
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
            guard let delegate = securityDelegate else { return }
            Task {
                if await delegate.confirmClipboardWrite(text: text) {
                    writeClipboard(text)
                }
            }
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
