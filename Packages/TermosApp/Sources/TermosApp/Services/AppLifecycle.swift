import AppKit
import Observation
import SwiftUI
import TermosDesign

/// Asks before quitting while sessions or forwards are live, then closes them.
@MainActor
@Observable
public final class QuitCoordinator {
    /// True while a window shows the quit question.
    public var isAsking: Bool { askingWindow != nil }
    /// The one window that shows the quit question.
    public private(set) var askingWindow: UUID?
    /// The main window that was key last. The question goes there, so it still appears
    /// when quitting from the Dock or while the Settings window is key.
    @ObservationIgnored public var lastKeyWindow: UUID?
    /// How long quitting waits for SSH processes to end.
    public static let deadline = Duration.seconds(3)

    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored var hasWindow: () -> Bool = { NSApp.windows.contains { $0.isVisible && $0.canBecomeMain } }
    @ObservationIgnored var hasSheet: () -> Bool = { NSApp?.windows.contains { $0.attachedSheet != nil } ?? false }
    /// The question as an alert, for when no window can show the card.
    @ObservationIgnored var askInAlert: (() -> Bool)?

    init() {}

    func attach(_ environment: AppEnvironment) {
        self.environment = environment
    }

    /// The answer to `applicationShouldTerminate`.
    public func shouldTerminate() -> NSApplication.TerminateReply {
        guard let environment else { return .terminateNow }
        if !Self.hasLiveWork(environment) {
            finish()
            return .terminateLater
        }
        // A sheet covers the card, and closing it would drop what the user typed there.
        if hasWindow(), !hasSheet(), let window = presentingWindow(environment) {
            askingWindow = window
        } else if askInAlert?() ?? runAlert() {
            finish()
        } else {
            NSApp.reply(toApplicationShouldTerminate: false)
        }
        return .terminateLater
    }

    /// Terminal sessions, forwards and transfers, and agent commands, transfers and questions.
    static func hasLiveWork(_ environment: AppEnvironment) -> Bool {
        environment.sessions.hasLiveWork || environment.aiAccess.hasLiveWork
    }

    public func confirm() {
        askingWindow = nil
        finish()
    }

    public func cancel() {
        askingWindow = nil
        NSApp.reply(toApplicationShouldTerminate: false)
    }

    private func presentingWindow(_ environment: AppEnvironment) -> UUID? {
        let windows = environment.sessions.windowIDs
        if let lastKeyWindow, windows.contains(lastKeyWindow) { return lastKeyWindow }
        return windows.first
    }

    private func finish() {
        guard let environment else {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        Task {
            await environment.aiAccess.shutdown()
            await environment.sessions.shutdown(deadline: Self.deadline)
            SSHSetup.removeIsolatedState(launch: environment.launch)
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    private func runAlert() -> Bool {
        guard let environment else { return true }
        let l = environment.settings.localizer
        let alert = NSAlert()
        alert.messageText = l(.quitTitle)
        alert.informativeText = l(.quitMessage)
        alert.addButton(withTitle: l(.quitConfirm))
        alert.addButton(withTitle: l(.commonCancel))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// AppKit refuses to quit while a sheet is open, without asking the application delegate.
/// This lets every sheet of the app through to `applicationShouldTerminate`.
@MainActor
final class SheetQuitAllowance {
    private let center: NotificationCenter
    private var observer: (any NSObjectProtocol)?

    init(center: NotificationCenter = .default) {
        self.center = center
        observer = center.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            // The sheet is attached only after the notification returns.
            Task { @MainActor in
                for sheet in window.sheets { sheet.preventsApplicationTerminationWhenModal = false }
            }
        }
    }

    isolated deinit {
        if let observer { center.removeObserver(observer) }
    }
}

/// The application delegate. It creates the environment of the running app, so quitting
/// can ask about live sessions before any window closes.
@MainActor
public final class TermosAppDelegate: NSObject, NSApplicationDelegate {
    public let environment: AppEnvironment
    private let sheets = SheetQuitAllowance()

    public override init() {
        environment = AppEnvironment.live(launch: LaunchOptions(arguments: CommandLine.arguments))
        super.init()
        environment.quit.attach(environment)
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quit from the Dock menu reaches an app in the background; its question needs the keyboard.
        if QuitCoordinator.hasLiveWork(environment), !sender.isActive { sender.activate() }
        return environment.quit.shouldTerminate()
    }

    /// Sessions keep running when the last window closes; reopening shows them again.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

/// The quit question over the key window: what will close, and the two answers.
struct QuitCard: View {
    let environment: AppEnvironment
    @Environment(\.localizer) private var l

    var body: some View {
        let sessions = environment.sessions.liveHandles
        let forwards = environment.sessions.forwards.runningCount
        let transfers = environment.transfers.activeCount
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                BrandMark(size: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: l(.quitTitle))
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: l(.quitMessage))
                        .font(PrismTextStyle.callout.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !sessions.isEmpty || forwards > 0 || transfers > 0 {
                VStack(spacing: 0) {
                    ForEach(sessions.prefix(6)) { handle in
                        let summary = SessionPresentation.summary(handle, library: environment.library)
                        HStack(spacing: 10) {
                            HostTile(symbol: summary.symbol, color: summary.color, size: 24)
                            Text(verbatim: summary.name)
                                .font(PrismTextStyle.bodyEmphasis.font)
                                .foregroundStyle(PrismColorToken.inkPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 12)
                            Text(verbatim: summary.address)
                                .font(PrismTextStyle.monoCaption.font)
                                .foregroundStyle(PrismColorToken.inkTertiary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 7)
                    }
                    if forwards > 0 {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.left.arrow.right")
                                .frame(width: 24)
                                .foregroundStyle(PrismColorToken.accent)
                            Text(verbatim: l(.quitForwards, forwards))
                                .font(PrismTextStyle.bodyEmphasis.font)
                                .foregroundStyle(PrismColorToken.inkPrimary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.vertical, 7)
                    }
                    if transfers > 0 {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.up.arrow.down")
                                .frame(width: 24)
                                .foregroundStyle(PrismColorToken.accent)
                            Text(verbatim: l(.quitTransfers, transfers))
                                .font(PrismTextStyle.bodyEmphasis.font)
                                .foregroundStyle(PrismColorToken.inkPrimary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.vertical, 7)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background {
                    let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                    shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                }
                .padding(.top, 14)
            }
            HStack(spacing: 8) {
                Spacer()
                Button { environment.quit.cancel() } label: { Text(verbatim: l(.commonCancel)) }
                    .buttonStyle(.prism(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button { environment.quit.confirm() } label: { Text(verbatim: l(.quitConfirm)) }
                    .buttonStyle(.prism(.destructive))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 18)
        }
        .padding(22)
        .frame(width: 440)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
    }
}
