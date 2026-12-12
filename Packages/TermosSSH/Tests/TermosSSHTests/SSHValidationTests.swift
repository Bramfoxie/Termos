@testable import TermosSSH
import Testing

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
        #expect(throws: SSHValidationError.invalidHost("::1")) {
            try SSHInputValidation.validateHost("::1")
        }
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
