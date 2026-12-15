import Darwin
import RouteHelperTesting
import TermosRouteCore
import TermosRouteHelperKit
import Testing

private let nas = IPNetwork("192.168.1.100")!
private let subnet = IPNetwork("10.20.0.0/16")!
private let router = RouteTarget.gateway(GatewayAddress("192.0.2.1")!)

private func add(_ network: IPNetwork, _ target: RouteTarget, replace: Bool = false, seq: Int = 1) -> String {
    HelperRequest.add(seq: seq, network: network, target: target, replace: replace).line
}

@Test func addedRoutesAreListedAndRemoved() {
    let backend = MemoryRouteBackend()
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"))) == [.ok(seq: 1, detail: "utun4")])
    #expect(helper.handle(line: add(subnet, router, seq: 2)) == [.ok(seq: 2, detail: "en0")])
    #expect(helper.handle(line: "LIST 3") == [
        .route(seq: 3, network: nas, target: .interface("utun4"), displaced: nil, present: true),
        .route(seq: 3, network: subnet, target: router, displaced: nil, present: true),
        .ok(seq: 3, detail: nil),
    ])
    #expect(helper.handle(line: "DEL 4 \(nas.cidr)") == [.ok(seq: 4, detail: nil)])
    #expect(backend.entries[nas] == nil)
    #expect(helper.owned.map(\.network) == [subnet])
}

@Test func addingTheSameRouteTwiceChangesNothing() {
    let backend = MemoryRouteBackend()
    let helper = RouteHelper(backend: backend)
    _ = helper.handle(line: add(nas, .interface("utun4")))
    #expect(helper.handle(line: add(nas, .interface("utun4"), seq: 2)) == [.ok(seq: 2, detail: "utun4")])
    #expect(helper.owned.count == 1)
}

@Test func movingAnOwnedRouteReplacesIt() {
    let backend = MemoryRouteBackend(interfaces: ["en0", "utun4", "utun7"])
    let helper = RouteHelper(backend: backend)
    _ = helper.handle(line: add(nas, .interface("utun4")))
    #expect(helper.handle(line: add(nas, .interface("utun7"), seq: 2)) == [.ok(seq: 2, detail: "utun7")])
    #expect(backend.entries[nas]?.interfaceName == "utun7")
    #expect(helper.owned.map(\.target) == [.interface("utun7")])
}

@Test func aForeignStaticRouteIsAConflict() {
    let backend = MemoryRouteBackend()
    backend.seed(nas, target: .interface("en0"))
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"))) == [.error(seq: 1, code: .conflict, detail: "if:en0")])
    #expect(backend.entries[nas]?.interfaceName == "en0")
    #expect(helper.owned.isEmpty)
}

@Test func aReplacedRouteIsPutBackOnRemoval() {
    let backend = MemoryRouteBackend()
    backend.seed(subnet, target: router)
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(subnet, .interface("utun4"), replace: true)) == [.ok(seq: 1, detail: "utun4")])
    #expect(helper.owned.first?.displaced == router)
    _ = helper.handle(line: "DEL 2 \(subnet.cidr)")
    #expect(backend.entries[subnet]?.target == router)
}

@Test func aReplacedRouteStaysAwayWhenItsInterfaceIsGone() {
    let backend = MemoryRouteBackend(interfaces: ["en0", "utun4", "utun9"])
    backend.seed(nas, target: .interface("utun9"))
    let helper = RouteHelper(backend: backend)
    _ = helper.handle(line: add(nas, .interface("utun4"), replace: true))
    backend.interfaces.remove("utun9")
    helper.withdrawAll()
    #expect(backend.entries[nas] == nil)
}

@Test func rejectRoutesAreNeverReplaced() {
    let backend = MemoryRouteBackend()
    backend.seed(nas, target: .interface("en0"), flags: RTF_UP | RTF_STATIC | RTF_REJECT)
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"), replace: true)) == [.error(seq: 1, code: .conflictLocked, detail: "if:en0")])
}

@Test func onlyStaticRoutesAreReplaced() {
    let backend = MemoryRouteBackend()
    backend.seed(subnet, target: .interface("en0"), flags: RTF_UP | RTF_CLONING)
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(subnet, .interface("utun4"), replace: true)) == [.error(seq: 1, code: .conflictLocked, detail: "if:en0")])
    #expect(backend.entries[subnet]?.flags == RTF_UP | RTF_CLONING)
    #expect(helper.owned.isEmpty)
}

@Test func clonedEntriesAreNotConflicts() {
    let backend = MemoryRouteBackend()
    backend.seed(nas, target: .interface("en0"), flags: RTF_UP | RTF_HOST | RTF_LLINFO | RTF_WASCLONED)
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"))) == [.ok(seq: 1, detail: "utun4")])
    #expect(helper.owned.first?.displaced == nil)
    helper.withdrawAll()
    #expect(backend.entries[nas] == nil)
}

@Test func routesThatNoLongerPointThereAreLeftAlone() {
    let backend = MemoryRouteBackend(interfaces: ["en0", "utun4"])
    let helper = RouteHelper(backend: backend)
    _ = helper.handle(line: add(nas, .interface("utun4")))
    try? backend.delete(nas)
    backend.seed(nas, target: .interface("en0"))
    helper.withdrawAll()
    #expect(backend.entries[nas]?.interfaceName == "en0")
}

@Test func missingInterfacesAreRefused() {
    let helper = RouteHelper(backend: MemoryRouteBackend())
    #expect(helper.handle(line: add(nas, .interface("utun9"))) == [.error(seq: 1, code: .noTarget, detail: nil)])
    #expect(helper.handle(line: add(nas, .gateway(GatewayAddress("fe80::1%en9")!), seq: 2)).first == .error(seq: 2, code: .malformed, detail: nil))
}

@Test func failedCommandsPutTheReplacedRouteBack() {
    let backend = MemoryRouteBackend()
    backend.seed(nas, target: .interface("en0"))
    backend.failures[nas] = (.interface("utun4"), .unreachable)
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"), replace: true)) == [.error(seq: 1, code: .system, detail: "unreachable")])
    #expect(backend.entries[nas]?.interfaceName == "en0")
    #expect(helper.owned.isEmpty)
}

@Test func anEntryThatIsNotTheAddedRouteIsLeftAlone() {
    let backend = MemoryRouteBackend()
    backend.rewrites[nas] = .interface("en0")
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"))) == [.error(seq: 1, code: .mismatch, detail: "if:en0")])
    #expect(backend.entries[nas]?.interfaceName == "en0")
    #expect(helper.owned.isEmpty)
}

@Test func aFailedDeleteIsAnErrorAndTheRouteStaysUntilWithdrawal() {
    let backend = MemoryRouteBackend()
    let helper = RouteHelper(backend: backend)
    _ = helper.handle(line: add(nas, .interface("utun4")))
    backend.failingDeletes = [nas]
    #expect(helper.handle(line: "DEL 2 \(nas.cidr)") == [.error(seq: 2, code: .system, detail: "failed")])
    #expect(helper.owned.map(\.network) == [nas])
    #expect(helper.handle(line: "LIST 3").count == 2)
    helper.withdrawAll()
    #expect(helper.owned.map(\.network) == [nas])
    backend.failingDeletes = []
    helper.withdrawAll()
    #expect(helper.owned.isEmpty)
    #expect(backend.entries[nas] == nil)
}

@Test func aMoveIsRefusedWhileTheOldEntryCannotBeDeleted() {
    let backend = MemoryRouteBackend(interfaces: ["en0", "utun4", "utun7"])
    let helper = RouteHelper(backend: backend)
    _ = helper.handle(line: add(nas, .interface("utun4")))
    backend.failingDeletes = [nas]
    #expect(helper.handle(line: add(nas, .interface("utun7"), seq: 2)) == [.error(seq: 2, code: .system, detail: "failed")])
    #expect(helper.owned.map(\.target) == [.interface("utun4")])
}

@Test func aLeftoverWithTheWantedTargetIsTakenOverAndNotRecordedAsDisplaced() {
    let backend = MemoryRouteBackend()
    backend.seed(nas, target: .interface("utun4"))
    backend.seed(subnet, target: router)
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"))) == [.ok(seq: 1, detail: "utun4")])
    #expect(helper.handle(line: add(subnet, router, replace: true, seq: 2)) == [.ok(seq: 2, detail: "en0")])
    #expect(helper.owned.map(\.displaced) == [nil, nil])
    helper.withdrawAll()
    #expect(backend.entries.isEmpty)
}

@Test func anAddThatFailsAfterTheKernelTookTheRouteIsCleanedUp() {
    let backend = MemoryRouteBackend()
    backend.failuresAfterInstall[nas] = .failed
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"))) == [.error(seq: 1, code: .system, detail: "failed")])
    #expect(backend.entries[nas] == nil)
    #expect(helper.owned.isEmpty)
}

@Test func aFailedAddThatCannotBeCleanedUpStaysForWithdrawal() {
    let backend = MemoryRouteBackend()
    backend.failuresAfterInstall[nas] = .failed
    backend.failingDeletes = [nas]
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: add(nas, .interface("utun4"))) == [.error(seq: 1, code: .system, detail: "failed")])
    #expect(helper.owned.map(\.network) == [nas])
    backend.failingDeletes = []
    helper.withdrawAll()
    #expect(backend.entries[nas] == nil)
}

@Test func theNumberOfRoutesIsLimited() {
    let helper = RouteHelper(backend: MemoryRouteBackend())
    for index in 0..<HelperProtocol.maxRoutes {
        let network = IPNetwork(address: IPAddress(family: .v4, bytes: [10, 1, UInt8(index / 256), UInt8(index % 256)])!, prefix: 32)!
        #expect(helper.handle(line: add(network, .interface("utun4"), seq: index + 1)).first == .ok(seq: index + 1, detail: "utun4"))
    }
    #expect(helper.handle(line: add(IPNetwork("10.2.0.1")!, .interface("utun4"), seq: 9999)) == [.error(seq: 9999, code: .limit, detail: nil)])
}

@Test func malformedAndForbiddenLinesAreAnswered() {
    let backend = MemoryRouteBackend()
    let helper = RouteHelper(backend: backend)
    #expect(helper.handle(line: "rm -rf /") == [.error(seq: 0, code: .malformed, detail: nil)])
    #expect(helper.handle(line: "ADD 5 0.0.0.0/0 if:utun4 0") == [.error(seq: 5, code: .forbidden, detail: "default-route")])
    #expect(backend.entries.isEmpty)
}

@Test func withdrawingRemovesEverythingNewestFirst() {
    let backend = MemoryRouteBackend()
    backend.seed(subnet, target: router)
    let helper = RouteHelper(backend: backend)
    _ = helper.handle(line: add(nas, .interface("utun4")))
    _ = helper.handle(line: add(subnet, .interface("utun4"), replace: true, seq: 2))
    helper.withdrawAll()
    #expect(helper.owned.isEmpty)
    #expect(backend.entries.keys.sorted() == [subnet])
    #expect(backend.entries[subnet]?.target == router)
}

@Test func routeCommandsUseArgumentsOnly() {
    #expect(SystemRouteBackend.arguments(.add, nas, .interface("utun4"))
        == ["-n", "add", "-inet", "-host", "192.168.1.100", "-interface", "utun4"])
    #expect(SystemRouteBackend.arguments(.add, subnet, router)
        == ["-n", "add", "-inet", "-net", "10.20.0.0", "-netmask", "255.255.0.0", "192.0.2.1"])
    #expect(SystemRouteBackend.arguments(.delete, IPNetwork("2001:db8::/48")!, nil)
        == ["-n", "delete", "-inet6", "-net", "2001:db8::", "-prefixlen", "48"])
    #expect(SystemRouteBackend.arguments(.add, IPNetwork("2001:db8::5")!, .gateway(GatewayAddress("fe80::1%en0")!))
        == ["-n", "add", "-inet6", "-host", "2001:db8::5", "fe80::1%en0"])
}
