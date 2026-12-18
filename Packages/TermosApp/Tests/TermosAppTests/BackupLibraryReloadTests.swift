import Foundation
import TermosBackup
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Backup library reload", .removesDefaultsSuites)
struct BackupLibraryReloadTests {
    @Test func replacingRuntimeRecordsPreservesForwardIntentAndDoesNotRetargetLiveRoutes() async throws {
        let environment = try await makeEnvironment()
        let host = try await environment.hosts.create(NewHost(label: "Gateway", hostname: "first.test"))
        let route = try #require(try await environment.routes.create([
            NewNetworkRoute(name: "Gateway route", destinationKind: .host, hostID: host.id, via: .direct)
        ]).first)
        let rule = ForwardRule(listenPort: 4240, destinationHost: "remote.test", destinationPort: 80)
        let forward = try await environment.forwards.create(NewForward(
            name: "Web", hostID: host.id, kind: .local, rules: [rule], enabled: true, autoStart: .always
        ))
        let library = environment.library
        await library.reload()
        var stopped: [UUID] = []
        var runtime: [NetworkRouteSnapshot] = []
        library.beforePublishingRestoredForwards = { ids in
            #expect(library.forwards.first?.rules == [rule])
            stopped = ids
        }
        library.onRoutesLoaded = { runtime = $0 }

        _ = try await library.restoreBackup {
            var newRule = rule
            newRule.listenPort = 4241
            _ = try await environment.forwards.update(forward.id, ForwardEdit(
                name: forward.name, hostID: host.id, kind: .local, rules: [newRule], enabled: true, autoStart: .always
            ))
            _ = try await environment.hosts.update(host.id, HostEdit(label: "Gateway", hostname: "second.test"))
            return BackupApplyResult(restored: [
                BackupRecord(kind: .forward, id: forward.id, name: forward.name),
                BackupRecord(kind: .host, id: host.id, name: host.label),
            ], identitiesWithoutSecrets: [], settings: nil)
        }

        #expect(stopped == [forward.id])
        #expect(library.forwards.first?.rules.first?.listenPort == 4241)
        #expect(library.forwards.first?.autoStart == .always)
        #expect(library.forwards.first?.enabled == true)
        #expect(library.route(route.id)?.hostAddress == "second.test")
        #expect(runtime.first?.hostAddress == "first.test")
        await library.reload()
        #expect(runtime.first?.hostAddress == "first.test")

        _ = try await environment.routes.update(route.id, NetworkRouteEdit(
            name: "Edited route", enabled: true, destinationKind: .host, hostID: host.id, via: .direct
        ))
        await library.reload()
        #expect(runtime.first?.hostAddress == "second.test")
    }
}
