import Foundation
import Testing

@testable import TermosStore

@Test func acceptsValidHostnames() async throws {
    for host in [
        "example.com", "host", "localhost", "a.b.c",
        "a-1.example.com", "xn--mnchen-3ya.de",
        "192.168.1.1", "10.0.0.1", "255.255.255.255",
        "::1", "2001:db8::1", "fe80::1%en0",
    ] {
        #expect(try StoreValidation.hostname(host) == host, "expected \(host) to validate")
    }
}

@Test func rejectsInvalidHostnames() {
    for host in [
        "", "   ", "exa mple.com", "999.999.999.999", "256.1.1.1", "1.2.3.4.5",
        "1.2.3", "abc:def", ":::", "host_name", "-bad.com", "bad-.com",
        "a..b", String(repeating: "a", count: 64) + ".com", "host\nname", "ok\u{07}",
        "exa$mple.com", "01.2.3.4", "1.02.3.4", "00.0.0.0",
        "[example.com]", "[1.2.3.4]", "[::1", "::1]", "[]",
        "fe80::1%en0%extra", "fe80::1%eth 0", "fe80::1%",
        String(repeating: "\u{FC}", count: 63) + ".com",
    ] {
        #expect(throws: StoreError.self, "expected \(host) to fail") {
            try StoreValidation.hostname(host)
        }
    }
}

@Test func validatesPorts() async throws {
    #expect(try StoreValidation.port(1) == 1)
    #expect(try StoreValidation.port(22) == 22)
    #expect(try StoreValidation.port(65535) == 65535)
    for port in [0, -1, 65536] {
        #expect(throws: StoreError.invalidPort) { try StoreValidation.port(port) }
    }
}

@Test func validatesLabels() async throws {
    #expect(try StoreValidation.label("  name  ") == "name")
    #expect(throws: StoreError.emptyLabel) { try StoreValidation.label("") }
    #expect(throws: StoreError.emptyLabel) { try StoreValidation.label("   ") }
    #expect(throws: StoreError.emptyLabel) { try StoreValidation.label("a\tb") }
}

@Test func validatesUsernames() async throws {
    #expect(try StoreValidation.username("") == "")
    #expect(try StoreValidation.username("deploy") == "deploy")
    #expect(throws: StoreError.invalidUsername) { try StoreValidation.username("a\nb") }
}

@Test func validatesBindAddresses() async throws {
    for address in ["127.0.0.1", "0.0.0.0", "::", "::1", "localhost"] {
        #expect(try StoreValidation.bindAddress(address) == address)
    }
    for address in ["", "999.0.0.1", "abc:def"] {
        #expect(throws: StoreError.self) { try StoreValidation.bindAddress(address) }
    }
}

@Test func validatesTintPaletteAndFont() async throws {
    #expect(try StoreValidation.paletteID(nil) == nil)
    #expect(try StoreValidation.paletteID("prism-night") == "prism-night")
    for bad in ["", " ", "night day", "n\u{00EF}ght", String(repeating: "a", count: 65)] {
        #expect(throws: StoreError.invalidPalette) { try StoreValidation.paletteID(bad) }
    }
    #expect(try StoreValidation.symbol(nil) == nil)
    #expect(try StoreValidation.symbol("server.rack") == "server.rack")
    #expect(try StoreValidation.symbol("os:ubuntu") == "os:ubuntu")
    #expect(try StoreValidation.symbol(String(repeating: "a", count: 64)) != nil)
    for bad in ["", " ", "a b", "ser\u{00E9}ver", "a/b", "a\n", String(repeating: "a", count: 65)] {
        #expect(throws: StoreError.invalidSymbol) { try StoreValidation.symbol(bad) }
    }
    #expect(try StoreValidation.fontSize(nil) == nil)
    #expect(try StoreValidation.fontSize(13) == 13)
    #expect(throws: StoreError.invalidFontSize) { try StoreValidation.fontSize(0) }
    #expect(throws: StoreError.invalidFontSize) { try StoreValidation.fontSize(-2) }
    #expect(throws: StoreError.invalidFontSize) { try StoreValidation.fontSize(.nan) }
    #expect(throws: StoreError.invalidFontSize) { try StoreValidation.fontSize(.infinity) }
    #expect(try StoreValidation.fontFamily(nil) == nil)
    #expect(try StoreValidation.fontFamily("SF Mono") == "SF Mono")
    #expect(throws: StoreError.invalidFontSize) { try StoreValidation.fontFamily("  ") }
}

@Test func validatesLocalAndRemoteRules() async throws {
    let complete = ForwardRule(bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "db", destinationPort: 5432)
    #expect(try StoreValidation.rules([complete], kind: .local).count == 1)
    #expect(try StoreValidation.rules([complete], kind: .remote).count == 1)
    let missingPort = ForwardRule(bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "db")
    #expect(throws: StoreError.incompleteRule) { try StoreValidation.rules([missingPort], kind: .local) }
    let emptyHost = ForwardRule(
        bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "  ", destinationPort: 5432)
    #expect(throws: StoreError.incompleteRule) { try StoreValidation.rules([emptyHost], kind: .remote) }
    let badPort = ForwardRule(bindAddress: "127.0.0.1", listenPort: 0, destinationHost: "db", destinationPort: 1)
    #expect(throws: StoreError.invalidPort) { try StoreValidation.rules([badPort], kind: .local) }
    let badBind = ForwardRule(bindAddress: "", listenPort: 8080, destinationHost: "db", destinationPort: 1)
    #expect(throws: StoreError.invalidBindAddress) { try StoreValidation.rules([badBind], kind: .local) }
    #expect(throws: StoreError.incompleteRule) { try StoreValidation.rules([], kind: .local) }
}

@Test func validatesDynamicRules() async throws {
    let dynamic = ForwardRule(bindAddress: "127.0.0.1", listenPort: 1080)
    #expect(try StoreValidation.rules([dynamic], kind: .dynamic).count == 1)
    let withHost = ForwardRule(bindAddress: "127.0.0.1", listenPort: 1080, destinationHost: "db")
    #expect(throws: StoreError.incompleteRule) { try StoreValidation.rules([withHost], kind: .dynamic) }
    let withPort = ForwardRule(bindAddress: "127.0.0.1", listenPort: 1080, destinationPort: 5432)
    #expect(throws: StoreError.incompleteRule) { try StoreValidation.rules([withPort], kind: .dynamic) }
}

@Test func rejectsDuplicateListenPorts() {
    let first = ForwardRule(bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "a", destinationPort: 80)
    let second = ForwardRule(bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "b", destinationPort: 80)
    #expect(throws: StoreError.duplicateListenPort) {
        try StoreValidation.rules([first, second], kind: .local)
    }
}

@Test func normalizesRuleEndpoints() throws {
    let padded = ForwardRule(
        bindAddress: "  127.0.0.1 ", listenPort: 8080,
        destinationHost: "  example.org  ", destinationPort: 80)
    let normalized = try StoreValidation.rules([padded], kind: .local)
    #expect(normalized.count == 1)
    #expect(normalized[0].bindAddress == "127.0.0.1")
    #expect(normalized[0].destinationHost == "example.org")
    #expect(normalized[0].id == padded.id)
}

@Test func allowsDistinctBindsOnOnePort() throws {
    let first = ForwardRule(bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "a", destinationPort: 80)
    let second = ForwardRule(bindAddress: "192.168.1.1", listenPort: 8080, destinationHost: "b", destinationPort: 80)
    #expect(try StoreValidation.rules([first, second], kind: .local).count == 2)
}

@Test func rejectsWildcardOverlap() {
    let wildcard = ForwardRule(bindAddress: "0.0.0.0", listenPort: 8080, destinationHost: "a", destinationPort: 80)
    let specific = ForwardRule(bindAddress: "127.0.0.1", listenPort: 8080, destinationHost: "b", destinationPort: 80)
    #expect(throws: StoreError.duplicateListenPort) {
        try StoreValidation.rules([wildcard, specific], kind: .local)
    }
    let wildcard6 = ForwardRule(bindAddress: "::", listenPort: 8080, destinationHost: "a", destinationPort: 80)
    let specific6 = ForwardRule(bindAddress: "::1", listenPort: 8080, destinationHost: "b", destinationPort: 80)
    #expect(throws: StoreError.duplicateListenPort) {
        try StoreValidation.rules([wildcard6, specific6], kind: .local)
    }
}

@Test func rejectsLocalPortZeroAndWildcardShorthand() {
    let zero = ForwardRule(bindAddress: "127.0.0.1", listenPort: 0, destinationHost: "a", destinationPort: 80)
    #expect(throws: StoreError.invalidPort) {
        try StoreValidation.rules([zero], kind: .local)
    }
    let star = ForwardRule(bindAddress: "*", listenPort: 8080, destinationHost: "a", destinationPort: 80)
    #expect(throws: StoreError.invalidBindAddress) {
        try StoreValidation.rules([star], kind: .local)
    }
}

@Test func rejectsPreexistingJumpCycles() {
    let first = UUID()
    let second = UUID()
    let third = UUID()
    #expect(throws: StoreError.jumpHostCycle) {
        try StoreValidation.jumpHost(
            hostID: third, jumpHostID: first,
            links: [(id: first, jumpHostID: second), (id: second, jumpHostID: first)])
    }
}

@Test func detectsJumpHostCycles() async throws {
    let alice = UUID()
    let bob = UUID()
    let carol = UUID()
    #expect(try StoreValidation.jumpHost(hostID: alice, jumpHostID: nil, links: []) == nil)
    #expect(throws: StoreError.jumpHostCycle) {
        try StoreValidation.jumpHost(hostID: alice, jumpHostID: alice, links: [])
    }
    #expect(throws: StoreError.jumpHostCycle) {
        try StoreValidation.jumpHost(
            hostID: alice, jumpHostID: bob, links: [(alice, bob), (bob, alice)])
    }
    #expect(throws: StoreError.jumpHostCycle) {
        try StoreValidation.jumpHost(
            hostID: carol, jumpHostID: alice, links: [(alice, bob), (bob, carol), (carol, nil)])
    }
    #expect(try StoreValidation.jumpHost(
        hostID: carol, jumpHostID: bob, links: [(alice, bob), (bob, nil)]) == bob)
}

@Test func reportsEveryHostThatLoopsOrLeadsIntoALoop() {
    let ids = (0..<6).map { _ in UUID() }
    let jumps = [ids[0]: ids[1], ids[1]: ids[2], ids[2]: ids[1], ids[3]: ids[4], ids[5]: ids[5]]
    #expect(StoreValidation.cyclicJumpChains(from: ids, in: jumps) == [ids[0], ids[1], ids[2], ids[5]])
    #expect(StoreValidation.cyclicJumpChains(from: [ids[3]], in: jumps).isEmpty)
}

@Test func canonicalizesHostnames() throws {
    #expect(try StoreValidation.hostname("example.com.") == "example.com")
    #expect(try StoreValidation.hostname("0:0:0:0:0:0:0:1") == "::1")
    #expect(try StoreValidation.hostname("[::1]") == "::1")
    #expect(try StoreValidation.hostname("[2001:DB8::1]") == "2001:db8::1")
    #expect(try StoreValidation.hostname("FE80::1") == "fe80::1")
    #expect(try StoreValidation.hostname("Example.COM") == "example.com")
    #expect(try StoreValidation.hostname("m\u{FC}nchen.de") == "xn--mnchen-3ya.de")
    #expect(try StoreValidation.hostname("B\u{FC}cher.de") == "xn--bcher-kva.de")
    #expect(try StoreValidation.hostname("fe80::1%1") == "fe80::1%1")
}

@Test func canonicalizesBindAddresses() throws {
    #expect(try StoreValidation.bindAddress("[::]") == "::")
    #expect(try StoreValidation.bindAddress("LOCALHOST") == "localhost")
}

@Test func remoteRulesAllowListenPortZero() throws {
    let server = ForwardRule(bindAddress: "127.0.0.1", listenPort: 0, destinationHost: "db", destinationPort: 5432)
    #expect(try StoreValidation.rules([server], kind: .remote).first?.listenPort == 0)
    let other = ForwardRule(bindAddress: "127.0.0.1", listenPort: 0, destinationHost: "web", destinationPort: 80)
    #expect(try StoreValidation.rules([server, other], kind: .remote).count == 2)
    #expect(throws: StoreError.invalidPort) { try StoreValidation.rules([server], kind: .local) }
    let dynamic = ForwardRule(bindAddress: "127.0.0.1", listenPort: 0)
    #expect(throws: StoreError.invalidPort) { try StoreValidation.rules([dynamic], kind: .dynamic) }
}
