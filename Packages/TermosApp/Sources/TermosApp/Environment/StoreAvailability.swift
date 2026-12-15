import AppKit
import Foundation
import Observation
import TermosStore

/// Checks behind the screen a window shows while the store file is not open.
enum StoreAvailability {
    /// True when another process with this app's bundle identifier runs.
    static func otherInstanceRunning() -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .contains { $0.processIdentifier != me && !$0.isTerminated }
    }

    /// True while the store at `storeURL` still cannot be migrated: another process has its files
    /// open, or, for the default store, another instance of the app runs.
    static func isInUse(_ storeURL: URL) -> Bool {
        if !StoreUsage.otherProcesses(using: storeURL).isEmpty { return true }
        let isDefaultStore = (try? defaultStoreDirectory())?.standardizedFileURL
            == storeURL.deletingLastPathComponent().standardizedFileURL
        return isDefaultStore && otherInstanceRunning()
    }

    /// Quits and starts the app again with the same arguments. The new process waits until this
    /// one has exited, so it does not count this one as another instance.
    @MainActor
    static func relaunch() {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        waiter.arguments = [
            "-c",
            "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; app=\"$2\"; shift 2; exec /usr/bin/open -n \"$app\" --args \"$@\"",
            "termos-relaunch",
            String(ProcessInfo.processInfo.processIdentifier),
            Bundle.main.bundleURL.path,
        ] + CommandLine.arguments.dropFirst()
        guard (try? waiter.run()) != nil else { return }
        NSApp.terminate(nil)
    }
}

/// What the store screen does when the user chooses Try again.
@MainActor
@Observable
final class StoreUnavailableModel {
    let status: RecordStorageStatus
    /// Set when Try again found the other Termos still running.
    private(set) var stillInUse = false
    @ObservationIgnored private let isInUse: (URL) -> Bool
    @ObservationIgnored private let relaunch: @MainActor () -> Void

    init(
        status: RecordStorageStatus,
        isInUse: @escaping (URL) -> Bool = StoreAvailability.isInUse,
        relaunch: @escaping @MainActor () -> Void = StoreAvailability.relaunch
    ) {
        self.status = status
        self.isInUse = isInUse
        self.relaunch = relaunch
    }

    /// The folder that holds the store file, when it is known.
    var dataFolder: URL? {
        switch status {
        case .inUse(let url): url.deletingLastPathComponent()
        case .openFailed(let directory): directory
        case .persistent, .temporary: nil
        }
    }

    /// Starts the app again, which opens and migrates the store, unless the other Termos still has
    /// it. The store is not opened in this process, whose windows are bound to an empty store.
    func tryAgain() {
        if case .inUse(let url) = status, isInUse(url) {
            stillInUse = true
            return
        }
        stillInUse = false
        relaunch()
    }
}
