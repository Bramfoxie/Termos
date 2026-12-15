/// The line protocol between the app and the route helper. Each message is one line of
/// printable ASCII ending in a line feed, with fields separated by single spaces.
///
/// The helper writes `HELLO <version> <pid>` once it is ready. Requests and their answers:
///
///     PING <seq>                        -> OK <seq>
///     ADD <seq> <cidr> <target> <0|1>   -> OK <seq> <interface> | ERR <seq> <code> [<detail>]
///     DEL <seq> <cidr>                  -> OK <seq> | ERR <seq> system <detail> (the route stays)
///     LIST <seq>                        -> ROUTE <seq> <cidr> <target> <displaced|-> <present|missing> ... then OK <seq>
///
/// The last field of ADD allows the helper to replace a static route that it did not add.
/// The last field of ROUTE says whether the table still has the route as the helper added it;
/// a missing route is added again by the next ADD for it.
public enum HelperProtocol {
    public static let version = 2
    /// No line of either side is longer, line feed included.
    public static let maxLineLength = 256
    /// The helper refuses to hold more routes.
    public static let maxRoutes = 256
    /// Sequence numbers are decimal and at most this long.
    static let maxSequenceDigits = 9
}

public enum HelperRequest: Equatable, Sendable {
    case ping(seq: Int)
    case add(seq: Int, network: IPNetwork, target: RouteTarget, replace: Bool)
    case remove(seq: Int, network: IPNetwork)
    case list(seq: Int)

    public var seq: Int {
        switch self {
        case .ping(let seq), .add(let seq, _, _, _), .remove(let seq, _), .list(let seq): seq
        }
    }

    public var line: String {
        switch self {
        case .ping(let seq): "PING \(seq)"
        case .add(let seq, let network, let target, let replace): "ADD \(seq) \(network.cidr) \(target) \(replace ? 1 : 0)"
        case .remove(let seq, let network): "DEL \(seq) \(network.cidr)"
        case .list(let seq): "LIST \(seq)"
        }
    }

    public enum ParseFailure: Error, Equatable, Sendable {
        /// The line has no readable sequence number; the answer uses 0.
        case malformed
        case malformedRequest(seq: Int)
        case forbidden(seq: Int, RoutePolicy.Violation)
    }

    /// Parses one line without its line feed. Every field is checked: the address with
    /// `inet_pton`, the prefix against the policy, interface names by their characters.
    public static func parse(_ line: String) -> Result<HelperRequest, ParseFailure> {
        let fields = line.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count >= 2, let seq = HelperFields.sequence(fields[1]) else { return .failure(.malformed) }
        switch (fields[0], fields.count) {
        case ("PING", 2):
            return .success(.ping(seq: seq))
        case ("LIST", 2):
            return .success(.list(seq: seq))
        case ("DEL", 3):
            return network(fields[2], seq: seq).map { .remove(seq: seq, network: $0) }
        case ("ADD", 5):
            guard let target = RouteTarget(fields[3]), fields[4] == "0" || fields[4] == "1" else {
                return .failure(.malformedRequest(seq: seq))
            }
            return network(fields[2], seq: seq).flatMap { network in
                guard target.family(matches: network.family) else { return .failure(.malformedRequest(seq: seq)) }
                return .success(.add(seq: seq, network: network, target: target, replace: fields[4] == "1"))
            }
        default:
            return .failure(.malformedRequest(seq: seq))
        }
    }

    /// The prefix is required in the protocol, so a host route is written `/32` or `/128`.
    private static func network(_ field: Substring, seq: Int) -> Result<IPNetwork, ParseFailure> {
        guard field.contains("/"), let network = IPNetwork(field), network.cidr == field else {
            return .failure(.malformedRequest(seq: seq))
        }
        if let violation = RoutePolicy.violation(for: network) { return .failure(.forbidden(seq: seq, violation)) }
        return .success(network)
    }
}

public enum HelperErrorCode: String, Sendable, Equatable {
    case malformed
    /// Detail: the `RoutePolicy.Violation`.
    case forbidden
    /// The interface or gateway of the target does not exist.
    case noTarget = "no-target"
    /// A static route that the helper did not add has the destination; ADD with replace may
    /// replace it. Detail: its target.
    case conflict
    /// A route that the helper did not add has the destination and is not replaced: it is not
    /// static, or it rejects traffic. Detail: its target.
    case conflictLocked = "conflict-locked"
    case limit
    /// The route command failed. Detail: `exists`, `unreachable`, `not-found` or `failed`.
    /// After a failed delete the route stays with the helper and is deleted at withdrawal.
    case system
    /// The route was added but the table shows another entry, which is left alone. Detail: its target.
    case mismatch
}

public enum HelperResponse: Equatable, Sendable {
    case hello(version: Int, pid: Int32)
    case ok(seq: Int, detail: String?)
    case error(seq: Int, code: HelperErrorCode, detail: String?)
    case route(seq: Int, network: IPNetwork, target: RouteTarget, displaced: RouteTarget?, present: Bool)

    public var line: String {
        switch self {
        case .hello(let version, let pid): "HELLO \(version) \(pid)"
        case .ok(let seq, let detail): ["OK", String(seq), detail].compactMap { $0 }.joined(separator: " ")
        case .error(let seq, let code, let detail): ["ERR", String(seq), code.rawValue, detail].compactMap { $0 }.joined(separator: " ")
        case .route(let seq, let network, let target, let displaced, let present):
            "ROUTE \(seq) \(network.cidr) \(target) \(displaced?.description ?? "-") \(present ? "present" : "missing")"
        }
    }

    public static func parse(_ line: String) -> HelperResponse? {
        let fields = line.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count >= 2 else { return nil }
        switch fields[0] {
        case "HELLO":
            guard fields.count == 3, let version = HelperFields.sequence(fields[1]),
                  let pid = HelperFields.sequence(fields[2]), pid <= Int(Int32.max) else { return nil }
            return .hello(version: version, pid: Int32(pid))
        case "OK":
            guard (2...3).contains(fields.count), let seq = HelperFields.sequence(fields[1]) else { return nil }
            let detail = fields.count == 3 ? String(fields[2]) : nil
            guard detail.map(HelperFields.isDetail) ?? true else { return nil }
            return .ok(seq: seq, detail: detail)
        case "ERR":
            guard (3...4).contains(fields.count), let seq = HelperFields.sequence(fields[1]),
                  let code = HelperErrorCode(rawValue: String(fields[2])) else { return nil }
            let detail = fields.count == 4 ? String(fields[3]) : nil
            guard detail.map(HelperFields.isDetail) ?? true else { return nil }
            return .error(seq: seq, code: code, detail: detail)
        case "ROUTE":
            guard fields.count == 6, let seq = HelperFields.sequence(fields[1]),
                  let network = IPNetwork(fields[2]), let target = RouteTarget(fields[3]),
                  fields[5] == "present" || fields[5] == "missing" else { return nil }
            let displaced: RouteTarget?
            if fields[4] == "-" {
                displaced = nil
            } else {
                guard let parsed = RouteTarget(fields[4]) else { return nil }
                displaced = parsed
            }
            return .route(seq: seq, network: network, target: target, displaced: displaced, present: fields[5] == "present")
        default:
            return nil
        }
    }
}

enum HelperFields {
    static func sequence(_ field: Substring) -> Int? {
        guard !field.isEmpty, field.count <= HelperProtocol.maxSequenceDigits,
              field.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              field == "0" || field.first != "0" else { return nil }
        return Int(field)
    }

    static func isDetail(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }
}

/// Splits a byte stream into protocol lines and refuses anything that is not a line of the protocol.
public struct LineBuffer: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case tooLong
        case badByte
    }

    private var pending: [UInt8] = []
    private let maxLength: Int

    public init(maxLength: Int = HelperProtocol.maxLineLength) {
        self.maxLength = maxLength
    }

    /// Appends bytes and returns the complete lines without their line feeds. After a failure
    /// the buffer must not be used again: the stream cannot be trusted.
    public mutating func append(_ bytes: some Collection<UInt8>) -> Result<[String], Failure> {
        var lines: [String] = []
        for byte in bytes {
            if byte == 0x0a {
                lines.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
                continue
            }
            guard (0x20...0x7e).contains(byte) else { return .failure(.badByte) }
            guard pending.count + 1 < maxLength else { return .failure(.tooLong) }
            pending.append(byte)
        }
        return .success(lines)
    }

    public var hasPartialLine: Bool { !pending.isEmpty }
}
