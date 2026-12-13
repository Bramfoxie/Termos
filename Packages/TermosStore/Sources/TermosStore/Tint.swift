import Foundation

/// The color of a host, folder or forward. The raw value is what the store keeps.
public enum TintName: String, Codable, Sendable, CaseIterable {
    case coral
    case orange
    case amber
    case green
    case teal
    case blue
    case indigo
    case violet
    case pink
    case slate

    /// The color that the first schema's palette index 0 to 7 stood for.
    init?(schemaV1Index index: Int?) {
        guard let index, Self.schemaV1Order.indices.contains(index) else { return nil }
        self = Self.schemaV1Order[index]
    }

    private static let schemaV1Order: [TintName] = [
        .coral, .orange, .amber, .green, .teal, .blue, .indigo, .violet,
    ]
}

/// Whether the agent asks before it runs a command on a host.
public enum HostCommandConfirmation: Int, Codable, Sendable, CaseIterable {
    case followDefault = 0
    case alwaysConfirm = 1
    case neverConfirm = 2
}

/// Whether a session of the host shows the AI tab.
public enum HostAITabVisibility: Int, Codable, Sendable, CaseIterable {
    case followDefault = 0
    case on = 1
    case off = 2
}
