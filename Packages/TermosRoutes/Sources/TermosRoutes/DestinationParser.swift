import TermosRouteCore

/// Reads typed destinations: one or more addresses or subnets separated by commas, spaces or
/// new lines.
public enum DestinationParser {
    public enum Problem: Error, Equatable, Sendable {
        case notAnAddress
        case badPrefix
        case hostBitsSet(suggestion: IPNetwork)
        case forbidden(RoutePolicy.Violation)
    }

    public struct Entry: Equatable, Sendable {
        public let text: String
        public let result: Result<IPNetwork, Problem>
    }

    public static func parse(_ text: String) -> [Entry] {
        var seen = Set<IPNetwork>()
        var entries: [Entry] = []
        for token in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace || $0.isNewline }) {
            let entry = Entry(text: String(token), result: parseOne(token))
            if case .success(let network) = entry.result {
                guard seen.insert(network).inserted else { continue }
            }
            entries.append(entry)
        }
        return entries
    }

    public static func parseOne(_ token: some StringProtocol) -> Result<IPNetwork, Problem> {
        switch IPNetwork.parse(token) {
        case .failure(.notAnAddress): return .failure(.notAnAddress)
        case .failure(.badPrefix): return .failure(.badPrefix)
        case .failure(.hostBitsSet(let suggestion)): return .failure(.hostBitsSet(suggestion: suggestion))
        case .success(let network):
            if let violation = RoutePolicy.violation(for: network) { return .failure(.forbidden(violation)) }
            return .success(network)
        }
    }
}
