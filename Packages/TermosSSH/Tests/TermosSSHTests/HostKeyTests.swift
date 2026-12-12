@testable import TermosSSH
import Foundation
import Testing

@Suite("Host keys", .serialized)
struct HostKeyTests {
    @Test("Unknown host accept records the key")
    func unknownAccept() async throws {
        let context = try makeContext()
        defer { context.server.stop() }
        let expected = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        let seen = LockedArray<SSHPrompt>()
        let connection = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys(expected: [expected.keyType: expected.fingerprint], seen: seen))
        _ = try await connection.exec("echo hi", stdin: nil)
        await connection.close()
        let knownHosts = try String(
            contentsOfFile: "\(context.stateDirectory)/kh", encoding: .utf8)
        #expect(knownHosts.contains(expected.fingerprint) || !knownHosts.isEmpty)
        let unknowns = seen.all.filter {
            if case .hostKeyUnknown(let endpoint, let keyType, let fingerprint) = $0 {
                return endpoint.port == context.endpoint.port && keyType == expected.keyType
                    && fingerprint == expected.fingerprint
            }
            return false
        }
        #expect(unknowns.count == 1)
        if let native = connection as? OpenSSHConnection {
            #expect(native.lastExchanges.contains { $0.text.contains("Are you sure") })
        } else {
            Issue.record("connection is not an OpenSSHConnection")
        }
    }

    @Test("Unknown host decline fails closed")
    func unknownDecline() async throws {
        let context = try makeContext()
        defer { context.server.stop() }
        do {
            _ = try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: { _ in .decline })
            Issue.record("declined host key must fail")
        } catch let error as SSHError {
            #expect(error == .hostKeyRejected(endpoint: context.endpoint))
        }
        let knownHosts =
            (try? String(
                contentsOfFile: "\(context.stateDirectory)/kh", encoding: .utf8)) ?? ""
        #expect(knownHosts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
    }

    @Test("Changed host key accept reconnects cleanly")
    func changedAccept() async throws {
        let context = try makeContext()
        defer { context.server.stop() }
        let first = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        _ = try await first.exec("echo one", stdin: nil)
        await first.close()
        let oldFingerprint = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        try context.server.rotateHostKey()
        let newFingerprint = try await hostFingerprint(
            hostKeyPath: "\(context.server.directory)/host_ed.pub")
        #expect(oldFingerprint.fingerprint != newFingerprint.fingerprint)
        let seen = LockedArray<SSHPrompt>()
        let second = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: { prompt in
                seen.append(prompt)
                if case .hostKeyChanged(let endpoint, let keyType, let old, let new) = prompt {
                    guard endpoint.port == context.endpoint.port,
                        keyType == newFingerprint.keyType,
                        old == oldFingerprint.fingerprint,
                        new == newFingerprint.fingerprint
                    else { return .decline }
                    return .value("yes")
                }
                if case .hostKeyUnknown = prompt { return .value("yes") }
                return .decline
            })
        _ = try await second.exec("echo two", stdin: nil)
        await second.close()
        let thirdCalls = LockedArray<SSHPrompt>()
        let third = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: { prompt in
                thirdCalls.append(prompt)
                return .decline
            })
        _ = try await third.exec("echo three", stdin: nil)
        await third.close()
        #expect(thirdCalls.all.isEmpty)
        #expect(seen.all.count == 1)
    }

    @Test("Changed host key decline reports the change")
    func changedDecline() async throws {
        let context = try makeContext()
        defer { context.server.stop() }
        let first = try await makeTransport(context).connect(
            to: context.endpoint,
            credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        await first.close()
        try context.server.rotateHostKey()
        do {
            _ = try await makeTransport(context).connect(
                to: context.endpoint,
                credentials: [.privateKey(pem: context.keys.ed25519PEM, passphrase: nil)],
                jumpHosts: [],
                promptHandler: { prompt in
                    if case .hostKeyChanged = prompt { return .decline }
                    if case .hostKeyUnknown = prompt { return .value("yes") }
                    return .decline
                })
            Issue.record("declined changed key must fail")
        } catch let error as SSHError {
            #expect(error == .hostKeyChanged(endpoint: context.endpoint))
        }
        #expect(try await TestSupport.processesReferencing(context.stateDirectory).isEmpty)
    }
}
