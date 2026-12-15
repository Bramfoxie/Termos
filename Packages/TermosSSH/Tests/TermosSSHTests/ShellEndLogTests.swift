import Testing

@testable import TermosSSH

@Suite("How a shell ended")
struct ShellEndLogTests {
    private static let exited255 = """
        debug2: mux_client_request_session: session request sent
        debug2: Received exit status from master 255
        """
    private static let killed = """
        debug2: mux_client_request_session: session request sent
        debug2: Control master terminated unexpectedly
        """

    @Test("A status other than 255 is the remote exit status")
    func ordinaryStatus() {
        #expect(ShellEndLog.classify(status: 0, log: nil) == .exited(0))
        #expect(ShellEndLog.classify(status: 3, log: Self.killed) == .exited(3))
    }

    @Test("255 reported by the master is a remote exit")
    func remoteExit255() {
        #expect(ShellEndLog.classify(status: 255, log: Self.exited255) == .exited(255))
    }

    @Test("255 without a reported status means the shell ended without one")
    func terminated() {
        #expect(ShellEndLog.classify(status: 255, log: Self.killed) == .terminated)
    }

    @Test("255 with no log or an unreadable log stays a bare status")
    func unknown() {
        #expect(ShellEndLog.classify(status: 255, log: nil) == .status(255))
        #expect(ShellEndLog.classify(status: 255, log: "debug2: nothing useful") == .status(255))
        #expect(ShellEndLog.classify(status: -1, log: Self.killed) == .status(-1))
    }

    @Test("The last reported status wins")
    func lastWins() {
        let log = "Received exit status from master 1\nReceived exit status from master 255\n"
        #expect(ShellEndLog.classify(status: 255, log: log) == .exited(255))
    }
}
