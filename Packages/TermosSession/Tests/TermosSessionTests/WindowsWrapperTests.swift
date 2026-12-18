import Foundation
import Testing
@testable import TermosSession

/// Runs the Windows bootstrap under a local PowerShell 7, which stands in for both the
/// `powershell` that sshd's shell starts and the child shell. Set `TERMOS_PWSH` to its path.
@Suite(
    "Windows wrapper under PowerShell", .serialized, .timeLimit(.minutes(3)),
    .enabled(if: ProcessInfo.processInfo.environment["TERMOS_PWSH"] != nil, "set TERMOS_PWSH to a pwsh 7 binary"))
struct WindowsWrapperTests {
    private struct Outcome {
        var stdout: String
        var stderr: String
        var status: Int32?
    }

    private func run(_ command: String) throws -> Outcome {
        let pwsh = try #require(ProcessInfo.processInfo.environment["TERMOS_PWSH"])
        let script = try #require(WindowsCommandScript.wrapper.data(using: .utf16LittleEndian))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pwsh)
        process.arguments = ["-NoProfile", "-NonInteractive", "-EncodedCommand", script.base64EncodedString()]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let lines = WindowsCommandScript.input(command, host: WindowsHost(shell: .pwsh, shellPath: pwsh))
        try input.fileHandleForWriting.write(contentsOf: Data(lines.utf8))
        try input.fileHandleForWriting.close()
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        var trailer = WindowsExitTrailer()
        var stderr = trailer.feed(errors.fileHandleForReading.readDataToEndOfFile())
        stderr.append(trailer.finish())
        process.waitUntilExit()
        return Outcome(
            stdout: String(decoding: stdout, as: UTF8.self), stderr: String(decoding: stderr, as: UTF8.self),
            status: trailer.status)
    }

    /// Longer than the 8000 characters that fit in the child's command line.
    private static let padding = "$x = '" + String(repeating: "a", count: 9000) + "'\n"

    @Test("Error and warning text carries no terminal escape codes", arguments: ["", Self.padding])
    func plainText(prefix: String) throws {
        let outcome = try run(prefix + "Write-Warning careful; Get-ChildItem / | Select-Object -First 1 Name; Get-Item /termos-nope")
        #expect(outcome.stderr.contains("termos-nope"))
        #expect(outcome.stdout.contains("Name"))
        #expect(!outcome.stderr.contains("\u{1B}"), "\(outcome.stderr)")
        #expect(!outcome.stdout.contains("\u{1B}"), "\(outcome.stdout)")
    }
}
