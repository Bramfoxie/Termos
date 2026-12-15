import Testing
import TermosRouteCore

@Test func requestsRoundTrip() throws {
    let requests: [HelperRequest] = [
        .ping(seq: 1),
        .list(seq: 2),
        .remove(seq: 3, network: IPNetwork("192.168.1.100")!),
        .add(seq: 4, network: IPNetwork("192.168.1.100")!, target: .interface("utun4"), replace: false),
        .add(seq: 5, network: IPNetwork("203.0.113.0/24")!, target: .gateway(GatewayAddress("192.0.2.1")!), replace: true),
        .add(seq: 6, network: IPNetwork("2001:db8::/48")!, target: .gateway(GatewayAddress("fe80::1%en0")!), replace: false),
    ]
    for request in requests {
        #expect(HelperRequest.parse(request.line) == .success(request))
    }
    #expect(HelperRequest.add(seq: 4, network: IPNetwork("192.168.1.100")!, target: .interface("utun4"), replace: false).line
        == "ADD 4 192.168.1.100/32 if:utun4 0")
}

@Test(arguments: [
    "",
    "PING",
    "PING x",
    "PING 01",
    "PING 1234567890",
    "PING -1",
    "PING  1",
])
func requestsWithoutSequenceAreMalformed(_ line: String) {
    if case .failure(.malformed) = HelperRequest.parse(line) {} else {
        Issue.record("accepted \(line)")
    }
}

@Test(arguments: [
    "PING 1 extra",
    "ping 1",
    "ADD 1 192.168.1.100 if:utun4 0",
    "ADD 1 192.168.1.100/32 if:utun4",
    "ADD 1 192.168.1.100/32 if:utun4 2",
    "ADD 1 192.168.001.100/32 if:utun4 0",
    "ADD 1 192.168.1.101/24 if:utun4 0",
    "ADD 1 2001:DB8::1/128 if:utun4 0",
    "ADD 1 192.168.1.100/32 if:lo0 0",
    "ADD 1 192.168.1.100/32 if:utun4;reboot 0",
    "ADD 1 192.168.1.100/32 utun4 0",
    "ADD 1 192.168.1.100/32 gw:127.0.0.1 0",
    "ADD 1 192.168.1.100/32 gw:fe80::1 0",
    "ADD 1 192.168.1.100/32 gw:2001:db8::1 0",
    "ADD 1 2001:db8::1/128 gw:192.0.2.1 0",
    "DEL 1",
    "DEL 1 192.168.1.100",
    "LIST 1 2",
    "FLUSH 1",
])
func malformedRequestsAreRefusedWithTheirSequence(_ line: String) {
    if case .failure(.malformedRequest(seq: 1)) = HelperRequest.parse(line) {} else {
        Issue.record("accepted \(line)")
    }
}

@Test func forbiddenDestinationsAreNamed() {
    #expect(HelperRequest.parse("ADD 7 0.0.0.0/0 if:utun4 0") == .failure(.forbidden(seq: 7, .defaultRoute)))
    #expect(HelperRequest.parse("DEL 8 127.0.0.1/32") == .failure(.forbidden(seq: 8, .loopback)))
    #expect(HelperRequest.parse("ADD 9 10.0.0.0/7 if:utun4 0") == .failure(.forbidden(seq: 9, .tooWide)))
}

@Test func responsesRoundTrip() {
    let responses: [HelperResponse] = [
        .hello(version: 1, pid: 4242),
        .ok(seq: 1, detail: nil),
        .ok(seq: 2, detail: "utun4"),
        .error(seq: 3, code: .conflict, detail: "gw:192.0.2.1"),
        .error(seq: 4, code: .malformed, detail: nil),
        .error(seq: 7, code: .conflictLocked, detail: "if:en0"),
        .route(seq: 5, network: IPNetwork("192.168.1.100")!, target: .interface("utun4"), displaced: nil, present: true),
        .route(seq: 6, network: IPNetwork("10.0.0.0/8")!, target: .interface("utun4"), displaced: .interface("en0"), present: false),
    ]
    for response in responses {
        #expect(HelperResponse.parse(response.line) == response)
    }
    #expect(HelperResponse.parse("OK 1 two words") == nil)
    #expect(HelperResponse.parse("ERR 1 unknown") == nil)
    #expect(HelperResponse.parse("HELLO 1") == nil)
    #expect(HelperResponse.parse("ROUTE 1 10.0.0.0/8 if:utun4") == nil)
    #expect(HelperResponse.parse("ROUTE 1 10.0.0.0/8 if:utun4 - gone") == nil)
}

@Test func lineBufferSplitsAcrossReads() {
    var buffer = LineBuffer()
    #expect(buffer.append(Array("PI".utf8)) == .success([]))
    #expect(buffer.append(Array("NG 1\nLIST 2\nPI".utf8)) == .success(["PING 1", "LIST 2"]))
    #expect(buffer.hasPartialLine)
}

@Test func lineBufferRefusesLongLines() {
    var buffer = LineBuffer()
    #expect(buffer.append([UInt8](repeating: 0x41, count: HelperProtocol.maxLineLength)) == .failure(.tooLong))
    var exact = LineBuffer()
    let longest = [UInt8](repeating: 0x41, count: HelperProtocol.maxLineLength - 1) + [0x0a]
    #expect(exact.append(longest) == .success([String(repeating: "A", count: HelperProtocol.maxLineLength - 1)]))
}

@Test(arguments: [UInt8(0x00), 0x0d, 0x09, 0x7f, 0xc3, 0xff])
func lineBufferRefusesBytesOutsidePrintableASCII(_ byte: UInt8) {
    var buffer = LineBuffer()
    #expect(buffer.append([0x50, byte, 0x0a]) == .failure(.badByte))
}
