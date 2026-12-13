import Foundation
import os
import TermosCore
import TermosSession
import TermosSSH

/// The SSH transport of a running app and the directory it keeps its state in.
struct SSHSetup {
    var transport: any SSHTransport
    var stateDirectory: URL?

    /// OpenSSH with the helper from the app bundle. A sample or temporary run keeps its
    /// trusted keys in a directory of its own that is removed at quit.
    static func live(launch: LaunchOptions) -> SSHSetup {
        let log = AppLog(category: .ssh).logger
        guard let askpass = askpassPath() else {
            log.error("termos-askpass is missing from the app bundle")
            return SSHSetup(transport: UnavailableTransport(), stateDirectory: nil)
        }
        let directory: URL
        do {
            directory = try stateDirectory(launch: launch)
        } catch {
            log.error("The SSH state directory could not be created")
            return SSHSetup(transport: UnavailableTransport(), stateDirectory: nil)
        }
        let configuration = OpenSSHConfiguration(
            stateDirectory: directory.path,
            askpassPath: askpass,
            systemAgentSocket: StoreRouteResolver.systemAgentSocket())
        return SSHSetup(transport: OpenSSHTransport(configuration: configuration), stateDirectory: directory)
    }

    /// `Contents/Helpers/termos-askpass` of the main bundle.
    static func askpassPath(bundle: Bundle = .main) -> String? {
        let path = bundle.bundleURL.appending(path: "Contents/Helpers/termos-askpass").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// TermosSSH creates only the last path component, with mode 0700, so the parent is
    /// created here.
    static func stateDirectory(launch: LaunchOptions) throws -> URL {
        let parent: URL
        switch launch.storeMode {
        case .persistent:
            parent = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appending(path: "Termos", directoryHint: .isDirectory)
        case .directory(let directory):
            parent = directory
        case .temporary, .sample:
            parent = isolatedParent
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return parent.appending(path: "SSH", directoryHint: .isDirectory)
    }

    /// The per-process directory of a sample or temporary run.
    static let isolatedParent = FileManager.default.temporaryDirectory
        .appending(path: "termos-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)

    /// Removes what a sample or temporary run created. Call after every connection closed.
    static func removeIsolatedState(launch: LaunchOptions) {
        guard launch.isIsolated else { return }
        try? FileManager.default.removeItem(at: isolatedParent)
    }
}

/// The transport when OpenSSH cannot run: every connection fails with a missing tool.
public struct UnavailableTransport: SSHTransport {
    public init() {}

    public func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection {
        throw SSHError.missingTool(path: "termos-askpass")
    }
}
