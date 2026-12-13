import AppKit
import Foundation
import LocalAuthentication
import TermosStore

public enum OwnerAuthenticationError: Error, Sendable, Equatable {
    case cancelled
    case unavailable
    case failed
}

/// Confirms that the device owner is present before a secret is shown or copied.
public protocol OwnerAuthenticator: Sendable {
    /// `reason` is shown in the system prompt.
    func authenticate(reason: String) async throws(OwnerAuthenticationError)
}

/// Touch ID or Apple Watch, falling back to the account password.
public struct DeviceOwnerAuthenticator: OwnerAuthenticator {
    public init() {}

    public func authenticate(reason: String) async throws(OwnerAuthenticationError) {
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            throw .unavailable
        }
        do {
            try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel: throw .cancelled
            case .passcodeNotSet, .biometryNotAvailable: throw .unavailable
            default: throw .failed
            }
        } catch {
            throw .failed
        }
    }
}

/// The general pasteboard, reduced to what secret copying needs.
@MainActor
public protocol Pasteboard: AnyObject {
    /// Increases on every write by any app.
    var changeCount: Int { get }
    func write(_ string: String)
    func clear()
}

@MainActor
public final class SystemPasteboard: Pasteboard {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func write(_ string: String) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        // Clipboard managers that honor this type skip the entry.
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.writeObjects([item])
    }

    public func clear() {
        pasteboard.clearContents()
    }
}

/// Waits; injected so tests control time.
public protocol Sleeper: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct TaskSleeper: Sleeper {
    public init() {}
    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// Holds the bearer token agents present to the local MCP server.
///
/// The token is kept in its own secret store, apart from host secrets, so orphan
/// reconciliation of identities never touches it.
public struct AITokenStore: Sendable {
    static let tokenRef = UUID(uuidString: "6F1D5A52-6C1B-4C56-9D0E-6E1A3B7C4A01")!

    private let store: any SecretStore

    public init(store: any SecretStore) {
        self.store = store
    }

    /// The saved token, creating one on first use.
    public func token() throws -> String {
        if let existing = try store.load(Self.tokenRef), !existing.isEmpty {
            return existing
        }
        return try regenerate()
    }

    @discardableResult
    public func regenerate() throws -> String {
        let token = Self.makeToken()
        try store.save(token, ref: Self.tokenRef)
        return token
    }

    func replace(with token: String) throws {
        try store.save(token, ref: Self.tokenRef)
    }

    /// 24 random bytes as URL safe base64 without padding.
    static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<24).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
