import Foundation
import TermosSSH

// Test stand-in for the app. It connects through one jump host to a target
// that wants a password after the key, prints "waiting" from the password
// prompt and never answers, so a test can kill it while the jump master is
// authenticated and the target's key is loaded.
// Arguments: state directory, askpass path, jump port, target port, key file.

let arguments = CommandLine.arguments
guard (6...7).contains(arguments.count), let jumpPort = Int(arguments[3]), let targetPort = Int(arguments[4]),
    let pem = try? String(contentsOfFile: arguments[5], encoding: .utf8)
else {
    FileHandle.standardError.write(Data("usage: state askpass jump-port target-port key\n".utf8))
    exit(2)
}
let established = arguments.count == 7
let user = ProcessInfo.processInfo.userName
let transport = OpenSSHTransport(
    configuration: OpenSSHConfiguration(stateDirectory: arguments[1], askpassPath: arguments[2]))
let handler: SSHPromptHandler = { prompt in
    switch prompt {
    case .hostKeyUnknown, .hostKeyChanged:
        return .accept
    case .passwordAttempt:
        FileHandle.standardOutput.write(Data("waiting\n".utf8))
        try? await Task.sleep(for: .seconds(3600))
        return .decline
    default:
        return .decline
    }
}
let connection = try? await transport.connect(
    to: SSHEndpoint(host: "127.0.0.1", port: targetPort, username: user),
    credentials: [
        established
            ? .privateKey(pem: pem, passphrase: nil)
            : .privateKeyWithAdditionalAuthentication(pem: pem, passphrase: nil, authentication: .password(nil))
    ],
    jumpHosts: [
        SSHJumpHost(
            endpoint: SSHEndpoint(host: "127.0.0.1", port: jumpPort, username: user),
            credentials: [.privateKey(pem: pem, passphrase: nil)])
    ],
    promptHandler: handler)
if established, let connection {
    let shell = try await connection.openShell(term: "xterm", cols: 80, rows: 24)
    let typing = Task {
        for _ in 0..<30 {
            try await shell.write(Data("echo marker-$((6*7))-shell\n".utf8))
            try await Task.sleep(for: .milliseconds(200))
        }
    }
    var transcript = Data()
    while let chunk = try await shell.read() {
        transcript.append(chunk)
        if String(decoding: transcript, as: UTF8.self).contains("marker-42-shell") { break }
    }
    typing.cancel()
    guard String(decoding: transcript, as: UTF8.self).contains("marker-42-shell") else { exit(3) }
    let stream = try await connection.execStream("printf ready; cat")
    if try await stream.readStdout() == Data("ready".utf8) {
        FileHandle.standardOutput.write(Data("waiting\n".utf8))
        _ = try await stream.exitStatus()
    }
    await shell.close()
}
FileHandle.standardOutput.write(Data("finished\n".utf8))
