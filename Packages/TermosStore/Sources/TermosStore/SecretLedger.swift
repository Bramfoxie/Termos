import Foundation
import SwiftData

public enum SecretLedgerState: Int, Codable, Sendable, CaseIterable {
    case staged = 0
    case retired = 1
}

@Model
public final class SecretLedgerEntry {
    @Attribute(.unique) public var ref: UUID = UUID()
    public var stateRaw: Int = SecretLedgerState.staged.rawValue
    public var createdAt: Date = Date()

    public init(ref: UUID = UUID(), state: SecretLedgerState = .staged, createdAt: Date = Date()) {
        self.ref = ref
        self.stateRaw = state.rawValue
        self.createdAt = createdAt
    }

    public var state: SecretLedgerState {
        get { SecretLedgerState(rawValue: stateRaw) ?? .staged }
        set { stateRaw = newValue.rawValue }
    }
}
