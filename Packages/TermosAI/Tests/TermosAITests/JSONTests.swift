import Foundation
import Testing

@testable import TermosAI

private func parse(_ text: String) throws(AIJSONError) -> AIJSONValue {
    try AIJSONParser.parse(Data(text.utf8))
}

@Test func parserRejectsDuplicateKeys() {
    #expect(throws: AIJSONError.duplicateKey) { try parse("{\"a\":1,\"a\":2}") }
    #expect(throws: AIJSONError.duplicateKey) { try parse("{\"x\":{\"a\":1,\"a\":1}}") }
}

@Test func parserLimitsDepth() throws {
    let allowed = String(repeating: "[", count: AIJSONParser.maxDepth)
        + String(repeating: "]", count: AIJSONParser.maxDepth)
    _ = try parse(allowed)
    let tooDeep = String(repeating: "[", count: AIJSONParser.maxDepth + 1)
        + String(repeating: "]", count: AIJSONParser.maxDepth + 1)
    #expect(throws: AIJSONError.tooDeep) { try parse(tooDeep) }
    #expect(throws: AIJSONError.tooDeep) {
        try parse(String(repeating: "[", count: 100_000))
    }
}

@Test func parserKeepsIntegersExact() throws {
    #expect(try parse("9007199254740993") == .integer(9_007_199_254_740_993))
    #expect(try parse("-5") == .integer(-5))
    #expect(try parse("-0") == .integer(0))
    #expect(try parse("1.0") == .number("1.0"))
    #expect(try parse("1e2") == .number("1e2"))
    #expect(try parse("9223372036854775808") == .number("9223372036854775808"))
}

@Test func parserRejectsInvalidNumbers() {
    for text in ["01", "+1", ".5", "1.", "1e", "-", "0x10", "NaN", "Infinity"] {
        #expect(throws: AIJSONError.self) { try parse(text) }
    }
}

@Test func parserAcceptsScalarsAtTopLevel() throws {
    #expect(try parse("true") == .bool(true))
    #expect(try parse("null") == .null)
    #expect(try parse("\"x\"") == .string("x"))
    #expect(try parse(" 7 ") == .integer(7))
}

@Test func parserRejectsMalformedText() {
    for text in [
        "", "{", "[1,]", "{\"a\":1,}", "{'a':1}", "[1 2]", "{\"a\" 1}", "tru", "nul",
        "\"unterminated", "\"bad\\q\"", "\"\\u12\"", "\"\\ud800\"", "\"\\udc00\"",
        "\"\\ud800\\u0041\"", "\"tab\there\"", "1 2", "{} {}", "\u{FEFF}{}",
    ] {
        #expect(throws: AIJSONError.self) { try parse(text) }
    }
}

@Test func parserRejectsInvalidUTF8() {
    var bytes = Data("\"".utf8)
    bytes.append(contentsOf: [0xC3, 0x28])
    bytes.append(Data("\"".utf8))
    #expect(throws: AIJSONError.invalidUTF8) { try AIJSONParser.parse(bytes) }
    #expect(throws: AIJSONError.invalidUTF8) {
        try AIJSONParser.parse(Data([0x22, 0xC0, 0xAF, 0x22]))
    }
}

@Test func parserDecodesEscapes() throws {
    let value = try parse("\"a\\n\\t\\\"\\\\\\/\\u00e9\\ud83d\\ude00\"")
    #expect(value == .string("a\n\t\"\\/\u{E9}\u{1F600}"))
}

@Test func encoderSortsKeysAndEscapes() {
    let value: AIJSONValue = [
        "b": "line\n\"quote\" \u{1}\u{7F}",
        "a": [1, true, nil, "caf\u{E9}"],
    ]
    #expect(value.encodedString
        == "{\"a\":[1,true,null,\"caf\u{E9}\"],\"b\":\"line\\n\\\"quote\\\" \\u0001\\u007f\"}")
}

@Test func encoderOutputParsesBack() throws {
    let value: AIJSONValue = ["k": ["x": .number("1.5"), "y": "\u{1F600}/\\"], "n": .integer(-3)]
    #expect(try AIJSONParser.parse(value.encoded()) == value)
}

@Test func encodedByteLimitCountsEscapesAndDelimiters() {
    let value: AIJSONValue = ["text": .string("\n\u{0000}")]
    let encoded = value.encoded()
    #expect(value.encoded(maxBytes: encoded.count - 1) == nil)
    #expect(value.encoded(maxBytes: encoded.count) == encoded)
}
