import Testing
import TermosRouteCore

@Test(arguments: ["192.0.2.5", "10.0.0.1", "2001:db8::1", "2001:DB8:0:0:0:0:0:1", "::ffff:192.0.2.1"])
func addressesParse(_ text: String) {
    #expect(IPAddress(text) != nil)
}

@Test(arguments: ["", "1.2.3", "01.2.3.4", "1.2.3.4 ", " 1.2.3.4", "256.1.1.1", "::g", "1.2.3.4/8", "fe80::1%en0", "[::1]", "1.2.3.4.5", "example.com"])
func malformedAddressesAreRefused(_ text: String) {
    #expect(IPAddress(text) == nil)
}

@Test func addressesPrintCanonically() {
    #expect(IPAddress("2001:DB8:0:0:0:0:0:1")?.description == "2001:db8::1")
    #expect(IPAddress("192.0.2.5")?.description == "192.0.2.5")
}

@Test func networksParseWithAndWithoutPrefix() throws {
    let host = try #require(IPNetwork("192.0.2.5"))
    #expect(host.isHost && host.prefix == 32)
    #expect(host.description == "192.0.2.5")
    #expect(host.cidr == "192.0.2.5/32")
    let network = try #require(IPNetwork("10.1.0.0/16"))
    #expect(network.description == "10.1.0.0/16")
    #expect(network.contains(IPAddress("10.1.200.3")!))
    #expect(!network.contains(IPAddress("10.2.0.1")!))
    #expect(IPNetwork("2001:db8::/48")?.prefix == 48)
}

@Test func hostBitsSuggestTheNetwork() {
    #expect(IPNetwork.parse("10.1.2.3/16") == .failure(.hostBitsSet(suggestion: IPNetwork("10.1.0.0/16")!)))
}

@Test(arguments: ["10.0.0.0/", "10.0.0.0/033", "10.0.0.0/-1", "10.0.0.0/33", "2001:db8::/129", "10.0.0.0/+8", "10.0.0.0/8/8"])
func badPrefixesAreRefused(_ text: String) {
    #expect(IPNetwork(text) == nil)
}

@Test func networksOverlap() {
    #expect(IPNetwork("10.0.0.0/8")!.overlaps(IPNetwork("10.1.0.0/16")!))
    #expect(!IPNetwork("10.0.0.0/8")!.overlaps(IPNetwork("11.0.0.0/8")!))
    #expect(!IPNetwork("10.0.0.0/8")!.overlaps(IPNetwork("2001:db8::/32")!))
}

@Test func gatewaysNeedAZoneOnlyWhenLinkLocal() {
    #expect(GatewayAddress("fe80::1%en0")?.zone == "en0")
    #expect(GatewayAddress("fe80::1") == nil)
    #expect(GatewayAddress("192.0.2.1%en0") == nil)
    #expect(GatewayAddress("fe80::1%en0;x") == nil)
    #expect(GatewayAddress("192.0.2.1")?.description == "192.0.2.1")
}

@Test func interfaceNamesAreChecked() {
    #expect(InterfaceName.isValid("utun4"))
    #expect(InterfaceName.isValid("en0"))
    #expect(!InterfaceName.isValid("lo0"))
    #expect(!InterfaceName.isValid("UTUN4"))
    #expect(!InterfaceName.isValid("4utun"))
    #expect(!InterfaceName.isValid("utun4 "))
    #expect(!InterfaceName.isValid("a234567890123456"))
    #expect(!InterfaceName.isValid(""))
}

@Test(arguments: [
    ("0.0.0.0/0", RoutePolicy.Violation.defaultRoute),
    ("::/0", .defaultRoute),
    ("10.0.0.0/7", .tooWide),
    ("2000::/15", .tooWide),
    ("127.0.0.1/32", .loopback),
    ("127.0.0.0/8", .loopback),
    ("::1/128", .loopback),
    ("224.0.0.1/32", .multicast),
    ("ff02::1/128", .multicast),
    ("169.254.10.1/32", .linkLocal),
    ("fe80::1/128", .linkLocal),
    ("255.255.255.255/32", .broadcast),
    ("0.0.0.0/32", .unspecified),
    ("::/128", .unspecified),
    ("240.0.0.0/8", .reserved),
    ("::ffff:192.0.2.1/128", .reserved),
])
func forbiddenDestinations(_ text: String, _ violation: RoutePolicy.Violation) throws {
    #expect(RoutePolicy.violation(for: try #require(IPNetwork(text))) == violation)
}

@Test(arguments: ["192.168.1.100/32", "10.0.0.0/8", "203.0.113.0/24", "2001:db8::/32", "2001:db8::5/128"])
func allowedDestinations(_ text: String) throws {
    #expect(RoutePolicy.violation(for: try #require(IPNetwork(text))) == nil)
}

@Test func loopbackIsInTheRoutingTable() throws {
    let entry = try #require(try RouteTable.bestMatch(for: IPAddress("127.0.0.1")!))
    #expect(entry.interfaceName == "lo0")
    #expect(try RouteTable.exact(IPNetwork("198.51.100.0/24")!) == nil)
}
