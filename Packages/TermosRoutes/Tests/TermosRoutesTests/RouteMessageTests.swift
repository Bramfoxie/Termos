import Darwin
import Testing

@testable import TermosRouteCore

/// A routing message as the kernel writes it: the header, then each address padded to 4 bytes.
private func message(flags: Int32, addresses: [(index: Int32, bytes: [UInt8])]) -> [UInt8] {
    var body: [UInt8] = []
    var mask: Int32 = 0
    for address in addresses.sorted(by: { $0.index < $1.index }) {
        mask |= 1 << address.index
        let length = Int(address.bytes.first ?? 0)
        let padded = length > 0 ? (length + 3) & ~3 : 4
        body += address.bytes + [UInt8](repeating: 0, count: max(0, padded - address.bytes.count))
    }
    var header = rt_msghdr()
    header.rtm_version = UInt8(RTM_VERSION)
    header.rtm_type = UInt8(RTM_GET)
    header.rtm_flags = flags
    header.rtm_addrs = mask
    header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + body.count)
    return withUnsafeBytes(of: header) { Array($0) } + body
}

/// A `sockaddr_in` of `length` bytes; the kernel may shorten addresses.
private func inet(_ address: [UInt8], length: UInt8 = 16) -> [UInt8] {
    let full: [UInt8] = [16, UInt8(AF_INET), 0, 0] + address + [UInt8](repeating: 0, count: 8)
    return [length] + full[1..<Int(length)]
}

private func inet6(_ address: [UInt8], length: UInt8 = 28) -> [UInt8] {
    let full: [UInt8] = [28, UInt8(AF_INET6), 0, 0, 0, 0, 0, 0] + address + [0, 0, 0, 0]
    return [length] + full[1..<Int(length)]
}

@Test func aFullMessageIsRead() throws {
    let bytes = message(flags: RTF_UP | RTF_GATEWAY | RTF_HOST, addresses: [
        (RTAX_DST, inet([192, 0, 2, 5])), (RTAX_GATEWAY, inet([192, 0, 2, 1])),
    ])
    let entry = try #require(RouteTable.entry(message: bytes, family: .v4))
    #expect(entry.network == IPNetwork("192.0.2.5/32"))
    #expect(entry.gateway?.address == IPAddress("192.0.2.1"))
}

@Test func aDestinationTooShortForItsAddressIsNotRead() {
    // Without the length check the next address would be read as the destination.
    let bytes = message(flags: RTF_UP | RTF_GATEWAY | RTF_HOST, addresses: [
        (RTAX_DST, inet([192, 0, 2, 5], length: 4)), (RTAX_GATEWAY, inet([192, 0, 2, 1])),
    ])
    #expect(RouteTable.entry(message: bytes, family: .v4) == nil)
    let short6 = message(flags: RTF_UP | RTF_HOST, addresses: [
        (RTAX_DST, inet6([0x20, 0x01, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [1], length: 12)),
    ])
    #expect(RouteTable.entry(message: short6, family: .v6) == nil)
}

@Test func aGatewayTooShortForItsAddressIsIgnored() throws {
    let bytes = message(flags: RTF_UP | RTF_GATEWAY | RTF_HOST, addresses: [
        (RTAX_DST, inet([192, 0, 2, 5])), (RTAX_GATEWAY, inet([192, 0, 2, 1], length: 6)),
        (RTAX_NETMASK, inet([255, 255, 255, 255])),
    ])
    let entry = try #require(RouteTable.entry(message: bytes, family: .v4))
    #expect(entry.gateway == nil)
}

@Test func aShortenedMaskAtTheEndIsRead() throws {
    let bytes = message(flags: RTF_UP | RTF_GATEWAY, addresses: [
        (RTAX_DST, inet([10, 1, 0, 0])), (RTAX_GATEWAY, inet([192, 0, 2, 1])),
        (RTAX_NETMASK, [6, 0, 0, 0, 255, 255]),
    ])
    let entry = try #require(RouteTable.entry(message: bytes, family: .v4))
    #expect(entry.network == IPNetwork("10.1.0.0/16"))
}
