import Foundation
import TermosStore

/// An address typed into quick connect: `host`, `user@host`, `host:port`, `user@host:port`,
/// `[v6]:port`, optionally with an `ssh://` prefix.
public struct QuickConnectAddress: Sendable, Equatable, Hashable {
    public var user: String?
    /// Canonical form from `StoreValidation.hostname`, IPv6 without brackets.
    public var host: String
    public var port: Int?

    public init(user: String?, host: String, port: Int?) {
        self.user = user
        self.host = host
        self.port = port
    }

    /// Parses `text`, or returns nil when it is not a valid address.
    public static func parse(_ text: String) -> QuickConnectAddress? {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.lowercased().hasPrefix("ssh://") { rest.removeFirst(6) }
        if rest.hasSuffix("/") { rest.removeLast() }
        guard !rest.isEmpty, !rest.contains(where: \.isWhitespace) else { return nil }

        var user: String?
        if let at = rest.lastIndex(of: "@") {
            let name = String(rest[..<at])
            guard !name.isEmpty, (try? StoreValidation.username(name)) != nil else { return nil }
            user = name
            rest = String(rest[rest.index(after: at)...])
        }

        var hostPart = rest
        var port: Int?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            hostPart = String(rest[rest.index(after: rest.startIndex)..<close])
            let tail = rest[rest.index(after: close)...]
            if !tail.isEmpty {
                guard tail.hasPrefix(":"), let value = Int(tail.dropFirst()) else { return nil }
                port = value
            }
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {
            hostPart = String(rest[..<colon])
            guard let value = Int(rest[rest.index(after: colon)...]) else { return nil }
            port = value
        }

        if let port, (try? StoreValidation.port(port)) == nil { return nil }
        guard let host = try? StoreValidation.hostname(hostPart) else { return nil }
        return QuickConnectAddress(user: user, host: host, port: port)
    }

    /// `user@host:port`, with brackets around an IPv6 host when a port follows.
    public var displayString: String {
        var hostText = host
        if port != nil, host.contains(":") { hostText = "[\(host)]" }
        var result = user.map { "\($0)@" } ?? ""
        result += hostText
        if let port { result += ":\(port)" }
        return result
    }
}

enum HostSearch {
    /// Hosts whose name, address or user name contains every word of `query`, best first:
    /// name prefix, then name match, then address or user match. Ties keep library order.
    static func matches(_ query: String, in hosts: [HostSnapshot], username: (HostSnapshot) -> String) -> [HostSnapshot] {
        let words = normalized(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return hosts }
        var ranked: [(rank: Int, index: Int, host: HostSnapshot)] = []
        for (index, host) in hosts.enumerated() {
            let name = normalized(host.label)
            let address = normalized(host.hostname)
            let user = normalized(username(host))
            let combined = "\(name) \(address) \(user) \(user)@\(address)"
            guard words.allSatisfy({ combined.contains($0) }) else { continue }
            let first = words[0]
            let rank = name.hasPrefix(first) ? 0 : name.contains(first) ? 1 : 2
            ranked.append((rank, index, host))
        }
        return ranked.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map(\.host)
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
