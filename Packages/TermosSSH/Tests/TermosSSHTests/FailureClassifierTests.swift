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

    @Test("Too many failures has its own failure")
    func tooManyFailures() {
        let stderr = """
            Received disconnect from 127.0.0.1 port 22249:2: Too many authentication failures
            Disconnected from 127.0.0.1 port 22249
            """
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .tooManyAuthenticationFailures(endpoint: endpoint))
    }

    @Test("Denial of every method tried names the server's methods")
    func methodsUnsupported() {
        let stderr = "tester@127.0.0.1: Permission denied (publickey,gssapi-with-mic)."
        #expect(
            SSHFailureClassifier.classify(
                exitCode: 255, stderr: stderr, endpoint: endpoint, methods: ["password"])
                == .authenticationMethodsUnsupported(endpoint: endpoint, offered: ["publickey", "gssapi-with-mic"]))
        #expect(
            SSHFailureClassifier.classify(
                exitCode: 255, stderr: stderr, endpoint: endpoint, methods: ["publickey", "password"])
                == .authenticationFailed(endpoint: endpoint))
    }

    @Test("Unreachable networks and hosts")
    func unreachable() {
        for reason in ["Network is unreachable", "No route to host", "Host is down"] {
            let stderr = "ssh: connect to host 127.0.0.1 port 22249: " + reason
            #expect(
                SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                    == .networkUnreachable(endpoint: endpoint))
        }
        let timeout = "ssh: connect to host 127.0.0.1 port 22249: Operation timed out"
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: timeout, endpoint: endpoint)
                == .timedOut(endpoint: endpoint))
    }

    @Test("A jump host that cannot reach the next hop")
    func proxyFailure() {
        let jump = SSHEndpoint(host: "jump.example", port: 22, username: "tester")
        for stderr in [
            "Stdio forwarding request failed: Session open refused by peer",
            "channel 0: open failed: connect failed: Connection refused\nstdio forwarding failed",
        ] {
            #expect(
                SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint, jump: jump)
                    == .proxyFailed(jump: jump, target: endpoint))
        }
        #expect(
            SSHFailureClassifier.classify(
                exitCode: 255, stderr: "Stdio forwarding request failed: Session open refused by peer",
                endpoint: endpoint)
                == .unknown(text: "SSH process failed"))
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

    @Test("A connection the server closes before authentication")
    func closedConnection() {
        for stderr in [
            "Connection closed by 127.0.0.1 port 22249",
            "Connection reset by 127.0.0.1 port 22249",
            "kex_exchange_identification: Connection closed by remote host",
            "kex_exchange_identification: read: Connection reset by peer\nConnection reset by 127.0.0.1 port 22249",
        ] {
            #expect(
                SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                    == .connectionClosed(endpoint: endpoint))
        }
    }

    @Test("Unknown text is redacted")
    func unknownKeepsText() {
        let stderr = "ssh: some future OpenSSH 12.3 error wording"
        #expect(
            SSHFailureClassifier.classify(exitCode: 255, stderr: stderr, endpoint: endpoint)
                == .unknown(text: "SSH process failed"))
    }
}
