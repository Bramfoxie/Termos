import AppKit
import Foundation
import Network

/// Changes of the Mac that affect live connections.
public enum SystemEvent: Sendable, Equatable {
    case willSleep
    case didWake
    /// A usable network path appeared or changed, for example after joining another Wi-Fi.
    case networkChanged
    case networkLost
    case screenLocked
    case screenUnlocked
}

/// Delivers system events on the main actor. Replaced by a fake in tests.
@MainActor
public protocol SystemEventSource: AnyObject {
    func start(_ handler: @escaping @MainActor (SystemEvent) -> Void)
    func stop()
}

/// Workspace notifications, screen lock notifications and an `NWPathMonitor`.
@MainActor
public final class MacSystemEvents: SystemEventSource {
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var monitor: NWPathMonitor?
    private var lastPath: (satisfied: Bool, interfaces: [String])?

    public init() {}

    public func start(_ handler: @escaping @MainActor (SystemEvent) -> Void) {
        stop()
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let pairs: [(NotificationCenter, Notification.Name, SystemEvent)] = [
            (workspace, NSWorkspace.willSleepNotification, .willSleep),
            (workspace, NSWorkspace.didWakeNotification, .didWake),
            (distributed, Notification.Name("com.apple.screenIsLocked"), .screenLocked),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), .screenUnlocked),
        ]
        for (center, name, event) in pairs {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handler(event) }
            }
            observers.append((center, token))
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.name)
            Task { @MainActor in
                guard let self else { return }
                let previous = self.lastPath
                self.lastPath = (satisfied, interfaces)
                guard let previous else { return }
                if !satisfied {
                    if previous.satisfied { handler(.networkLost) }
                } else if !previous.satisfied || previous.interfaces != interfaces {
                    handler(.networkChanged)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.termos.session.path"))
        self.monitor = monitor
    }

    public func stop() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        monitor?.cancel()
        monitor = nil
        lastPath = nil
    }
}
