import Foundation
import SwiftData
import Testing
import TermosStore

@testable import TermosApp

@MainActor
@Suite("Store unavailable", .removesDefaultsSuites)
struct StoreUnavailableTests {
    private let directory = URL(fileURLWithPath: "/tmp/termos-store-unavailable", isDirectory: true)

    @Test func aStoreInUseIsReportedWithItsFileAndAnEmptyStore() {
        let (container, status) = AppEnvironment.openRecords(.directory(directory), open: { _, _ in
            throw StoreOpenError.inUseByAnotherProcess
        })
        #expect(status == .inUse(directory.appendingPathComponent(storeFileName)))
        #expect(status.isUnavailable)
        let inMemory = container.configurations.allSatisfy { $0.isStoredInMemoryOnly }
        #expect(inMemory)
    }

    @Test func anyOtherFailureIsReportedWithItsDirectory() {
        struct Broken: Error {}
        let (_, status) = AppEnvironment.openRecords(.directory(directory), open: { _, _ in throw Broken() })
        #expect(status == .openFailed(directory))
        #expect(status.isUnavailable)
    }

    @Test func onlyTheDefaultStoreAsksAboutOtherInstances() throws {
        var asked: [Bool] = []
        let open: (URL, () -> Bool) throws -> ModelContainer = { _, otherInstanceRunning in
            asked.append(otherInstanceRunning())
            return try makeStoreContainer(inMemory: true)
        }
        _ = AppEnvironment.openRecords(.directory(directory), otherInstanceRunning: { true }, open: open)
        _ = AppEnvironment.openRecords(.persistent, otherInstanceRunning: { true }, open: open)
        #expect(asked == [false, true])
    }

    @Test func tryAgainWaitsWhileTheOtherTermosRuns() {
        let store = directory.appendingPathComponent(storeFileName)
        var inUse = true
        var relaunches = 0
        let model = StoreUnavailableModel(status: .inUse(store), isInUse: { _ in inUse }, relaunch: { relaunches += 1 })
        model.tryAgain()
        #expect(model.stillInUse)
        #expect(relaunches == 0)
        inUse = false
        model.tryAgain()
        #expect(!model.stillInUse)
        #expect(relaunches == 1)
        #expect(model.dataFolder == directory)
    }

    @Test func tryAgainAfterAFailedOpenStartsAgain() {
        var relaunches = 0
        let model = StoreUnavailableModel(status: .openFailed(nil), isInUse: { _ in true }, relaunch: { relaunches += 1 })
        model.tryAgain()
        #expect(relaunches == 1)
        #expect(model.dataFolder == nil)
    }

    @Test func nothingStartsOnTheEmptyStoreOfAnUnavailableRun() async throws {
        let defaults = makeDefaults()
        let environment = AppEnvironment(
            container: try makeStoreContainer(inMemory: true), secretStore: InMemorySecretStore(),
            tokenStore: InMemorySecretStore(), secretStatus: .keychain,
            recordStatus: .inUse(directory.appendingPathComponent(storeFileName)), defaults: defaults)
        environment.settings.aiEnabled = true
        await environment.start()
        #expect(environment.aiAccess.serverState == .stopped)
    }
}
