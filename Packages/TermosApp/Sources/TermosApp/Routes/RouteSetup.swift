import Foundation
import TermosRoutes
import TermosStore

/// The route controller a run uses.
@MainActor
enum RouteSetup {
    static func controller(launch: LaunchOptions) -> RouteController {
        #if DEBUG
        if launch.routesDemo != nil { return RouteDemo.controller() }
        #endif
        return RouteController(
            launcher: AuthorizedHelperLauncher(
                helperURL: AuthorizedHelperLauncher.helperURL(in: .main),
                iconURL: Bundle.main.url(forResource: "AppIcon", withExtension: "icns")),
            observer: SystemNetworkObserver(),
            resolver: SystemHostResolver(),
            lookup: SystemRouteLookup(),
            lock: lockURL(launch.storeMode).map(FileRouteLock.init(url:)))
    }

    /// The lock file next to the store: Termos instances on the same data share it, so only one of
    /// them holds a route helper. Runs without a store file need no lock.
    static func lockURL(_ mode: LaunchOptions.StoreMode) -> URL? {
        let directory: URL? = switch mode {
        case .persistent: try? defaultStoreDirectory()
        case .directory(let url): url
        case .temporary, .sample: nil
        }
        return directory?.appendingPathComponent("Termos-routes.lock")
    }

    /// A controller that sees no network and cannot start a helper, for tests and previews.
    static func inert() -> RouteController {
        RouteController(launcher: NoHelper(), observer: NoNetwork(), resolver: NoResolver(), lookup: NoLookup())
    }
}

private struct NoHelper: RouteHelperLaunching {
    func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting {
        throw .helperUnavailable
    }
}

private struct NoNetwork: NetworkObserving {
    func snapshot() async -> NetworkSnapshot { .empty }
    func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

private struct NoResolver: HostResolving {
    func resolve(_ name: String) async -> [IPAddress]? { nil }
}

private struct NoLookup: RouteLookup {
    func bestMatch(_ address: IPAddress) -> RouteTableEntry? { nil }
    func exact(_ network: IPNetwork) -> RouteTableEntry? { nil }
}
