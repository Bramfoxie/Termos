@testable import TermosSSH
import Testing

@Suite("Failure classification")
struct FailureClassifierTests {
    let endpoint = SSHEndpoint(host: "127.0.0.1", port: 22249, username: "tester")

    @Test("Exit zero is not a failure")
    func exitZero() {
        #expect(
            SSHFailureClassifier.classify(exitCode: 0, stderr: "", endpoint: endpoint) == nil)
    }

    @Test("Refused connection")
    func refused() {
        let stderr = "ssh: connect to host 127.0.0.1 port 22249: Connection refused"
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .connectionRefused(endpoint: endpoint))
    }

    @Test("Timeout during banner exchange")
    func timeout() {
        let stderr = """
            ssh: connect to host 127.0.0.1 port 22249: Connection timed out during banner exchange
            Connection to 127.0.0.1 port 22249 timed out
            """
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .timedOut(endpoint: endpoint))
    }

    @Test("DNS failure keeps the hostname")
    func dns() {
        let stderr = """
            ssh: Could not resolve hostname no-such-host.invalid: nodename nor servname \
            provided, or not known
            """
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .dnsFailure(host: endpoint.host))
    }

    @Test("Permission denied is authentication failure")
    func authDenied() {
        let stderr = "tester@127.0.0.1: Permission denied (publickey,password,keyboard-interactive)."
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .authenticationFailed(endpoint: endpoint))
    }

    @Test("Too many failures is authentication failure")
    func tooManyFailures() {
        let stderr = "Received disconnect from 127.0.0.1 port 22249:2: Too many authentication failures"
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .authenticationFailed(endpoint: endpoint))
    }

    @Test func unrelatedDenialDoesNotAdvanceCredentials() {
        for text in [
            "ssh: Permission denied opening config",
            "ssh: Too many authentication failures while loading configuration",
            "tester@127.0.0.1: Permission denied (truncated",
        ] {
            #expect(SSHFailureClassifier.classify(exitCode: 255, stderr: text, endpoint: endpoint)
                == .unknown(text: "SSH process failed"))
        }
    }

    @Test("Changed host key")
    func changedKey() {
        let stderr = """
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            Host key verification failed.
            """
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .hostKeyChanged(endpoint: endpoint))
    }

    @Test("Lone verification failure is rejection")
    func rejectedKey() {
        #expect(
            SSHFailureClassifier.classify(
                exitCode: 255, stderr: "Host key verification failed.", endpoint: endpoint)
                == .hostKeyRejected(endpoint: endpoint))
    }

    @Test("Dead control socket is connection loss")
    func deadMaster() {
        let stderr = "Control socket connect(/tmp/cm): Connection refused"
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .connectionLost)
    }

    @Test("Closed connection is connection loss")
    func closedConnection() {
        #expect(
            SSHFailureClassifier.classify(
                exitCode: 255, stderr: "Connection closed by 127.0.0.1 port 22249",
                endpoint: endpoint)
                == .connectionLost)
    }

    @Test("Unknown text is redacted")
    func unknownKeepsText() {
        let stderr = "ssh: some future OpenSSH 12.3 error wording"
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .unknown(text: "SSH process failed"))
    }
}
