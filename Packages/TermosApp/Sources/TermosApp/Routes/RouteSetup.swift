import Foundation
import TermosRoutes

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
            lookup: SystemRouteLookup())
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
