@testable import TermosSSH
import Foundation
import Testing

@Suite("Askpass framing")
struct AskPassFramingTests {
    @Test("Request round-trips multiline prompts")
    func requestRoundTrip() {
        let text = "line one\n.\nline three\nAre you sure?"
        let data = AskPassFraming.formatRequest(token: "tok", kind: "", text: text)
        let parsed = AskPassFraming.parseRequest(data)
        #expect(parsed?.request.kind == "")
        #expect(parsed?.request.text == text)
        #expect(parsed?.token == "tok")
        #expect(parsed?.rest.isEmpty == true)
    }

    @Test("Wrong token fails parsing only at verification, not parse")
    func tokenCarried() {
        let data = AskPassFraming.formatRequest(token: "a", kind: "k", text: "t")
        #expect(AskPassFraming.parseRequest(data)?.token == "a")
    }

    @Test("Truncated frame is incomplete")
    func truncatedFrame() {
        let data = AskPassFraming.formatRequest(token: "a", kind: "k", text: "hello")
        let partial = Data(data.dropLast(2))
        if AskPassFraming.parseRequest(partial) != nil {
            Issue.record("truncated frame parsed")
        }
        var wrongVersion = data
        wrongVersion[0] = UInt8(ascii: "X")
        if AskPassFraming.parseRequest(wrongVersion) != nil {
            Issue.record("wrong version parsed")
        }
    }

    @Test("Answers round-trip and decline is explicit")
    func answerRoundTrip() {
        let yes = AskPassFraming.formatAnswer("yes")
        if case .some(.some(let bytes)) = AskPassFraming.parseAnswer(yes) {
            #expect(String(data: bytes, encoding: .utf8) == "yes")
        } else {
            Issue.record("yes answer did not parse")
        }
        if case .some(nil) = AskPassFraming.parseAnswer(AskPassFraming.formatAnswer(nil)) {
        } else {
            Issue.record("decline did not parse as explicit empty")
        }
    }

    @Test("Oversized length is rejected")
    func oversizedRejected() {
        if AskPassFraming.parseRequest(Data("v1\nt\nk\n2000000\n".utf8)) != nil {
            Issue.record("oversized request parsed")
        }
        if case .some = AskPassFraming.parseAnswer(Data("2000000\n".utf8)) {
            Issue.record("oversized answer parsed")
        }
    }
}

@Suite("Input validation")
struct SSHValidationTests {
    @Test("Valid hosts pass")
    func validHosts() throws {
        try SSHInputValidation.validateHost("example.com")
        try SSHInputValidation.validateHost("host-1.example.com")
        try SSHInputValidation.validateHost("127.0.0.1")
        try SSHInputValidation.validateHost("10.0.0.1")
        try SSHInputValidation.validateHost("[::1]")
        try SSHInputValidation.validateHost("[fe80::1]")
        try SSHInputValidation.validateHost("localhost")
        try SSHInputValidation.validateHost("a")
    }

    @Test("Invalid hosts fail")
    func invalidHosts() {
        #expect(throws: SSHValidationError.invalidHost("")) {
            try SSHInputValidation.validateHost("")
        }
        #expect(throws: SSHValidationError.invalidHost("-evil.com")) {
            try SSHInputValidation.validateHost("-evil.com")
        }
        #expect(throws: SSHValidationError.invalidHost("a b.com")) {
            try SSHInputValidation.validateHost("a b.com")
        }
        #expect(throws: SSHValidationError.invalidHost("a\nb")) {
            try SSHInputValidation.validateHost("a\nb")
        }
        #expect(throws: SSHValidationError.invalidHost("a\tb")) {
            try SSHInputValidation.validateHost("a\tb")
        }
        #expect(throws: SSHValidationError.invalidHost("a\0b")) {
            try SSHInputValidation.validateHost("a\0b")
        }
        #expect(throws: SSHValidationError.invalidHost("h%sh")) {
            try SSHInputValidation.validateHost("h%sh")
        }
        #expect(KnownHostsStore.canonicalHost(host: "[::1]", port: 222) == "[::1]:222")
        #expect(KnownHostsStore.canonicalHost(host: "::1", port: 22) == "::1")
        #expect(throws: SSHValidationError.invalidHost("[999.1.1.1]")) {
            try SSHInputValidation.validateHost("[999.1.1.1]")
        }
        #expect(throws: SSHValidationError.invalidHost("[]")) {
            try SSHInputValidation.validateHost("[]")
        }
        #expect(throws: SSHValidationError.invalidHost("a/b")) {
            try SSHInputValidation.validateHost("a/b")
        }
        #expect(throws: SSHValidationError.invalidHost("a;b")) {
            try SSHInputValidation.validateHost("a;b")
        }
    }

    @Test("Usernames pass and fail")
    func usernames() throws {
        try SSHInputValidation.validateUsername("bramfoxie")
        try SSHInputValidation.validateUsername("user_name-1.2")
        #expect(throws: SSHValidationError.invalidUser("")) {
            try SSHInputValidation.validateUsername("")
        }
        #expect(throws: SSHValidationError.invalidUser("-root")) {
            try SSHInputValidation.validateUsername("-root")
        }
        #expect(throws: SSHValidationError.invalidUser("a b")) {
            try SSHInputValidation.validateUsername("a b")
        }
        #expect(throws: SSHValidationError.invalidUser("a$b")) {
            try SSHInputValidation.validateUsername("a$b")
        }
        #expect(throws: SSHValidationError.invalidUser("a\nb")) {
            try SSHInputValidation.validateUsername("a\nb")
        }
    }

    @Test("Ports are bounded")
    func ports() throws {
        try SSHInputValidation.validate(
            SSHEndpoint(host: "example.com", port: 1, username: "u"))
        try SSHInputValidation.validate(
            SSHEndpoint(host: "example.com", port: 65535, username: "u"))
        #expect(throws: SSHValidationError.invalidPort(0)) {
            try SSHInputValidation.validate(
                SSHEndpoint(host: "example.com", port: 0, username: "u"))
        }
        #expect(throws: SSHValidationError.invalidPort(65536)) {
            try SSHInputValidation.validate(
                SSHEndpoint(host: "example.com", port: 65536, username: "u"))
        }
        #expect(throws: SSHValidationError.invalidPort(-1)) {
            try SSHInputValidation.validate(
                SSHEndpoint(host: "example.com", port: -1, username: "u"))
        }
    }

    @Test("Connect maps an invalid setting to a failure naming it")
    func connectMapsValidationErrors() async {
        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(
                stateDirectory: "/tmp/termos-validation-test", askpassPath: "/bin/true"))
        let handler: SSHPromptHandler = { _ in .decline }
        await #expect(throws: SSHError.invalidHost) {
            _ = try await transport.connect(
                to: SSHEndpoint(host: "-bad", username: "user"),
                credentials: [], jumpHosts: [], promptHandler: handler)
        }
        await #expect(throws: SSHError.invalidUsername) {
            _ = try await transport.connect(
                to: SSHEndpoint(host: "example.com", username: "a b"),
                credentials: [], jumpHosts: [], promptHandler: handler)
        }
        await #expect(throws: SSHError.invalidPort) {
            _ = try await transport.connect(
                to: SSHEndpoint(host: "example.com", port: 0, username: "user"),
                credentials: [], jumpHosts: [], promptHandler: handler)
        }
    }

    @Test("Config values are quoted and escaped")
    func configQuoting() {
        #expect(SSHInputValidation.configValue("plain") == "\"plain\"")
        #expect(
            SSHInputValidation.configValue("/tmp/my dir/kh") == "\"/tmp/my dir/kh\"")
        #expect(
            SSHInputValidation.configValue("a\"b\\c") == "\"a\\\"b\\\\c\"")
        #expect(SSHInputValidation.configValue("/tmp/x", escapePercent: true) == "\"/tmp/x\"")
        #expect(
            SSHInputValidation.configValue("/tmp/%d", escapePercent: true) == "\"/tmp/%%d\"")
    }

    @Test("Remote arguments are single-quoted")
    func remoteQuoting() {
        #expect(SSHRemoteCommand.quote("simple") == "'simple'")
        #expect(SSHRemoteCommand.quote("a b") == "'a b'")
        #expect(SSHRemoteCommand.quote("it's") == "'it'\\''s'")
        #expect(SSHRemoteCommand.quote("") == "''")
    }
}
