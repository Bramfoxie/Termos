import Foundation
import Testing

@testable import TermosAI

private func collect(
    _ chunks: [String], limit: Int = 1024, secrets: [String] = []
) -> AICollectedOutput {
    let collector = AIOutputCollector(limit: limit, secrets: secrets)
    for chunk in chunks { collector.write(Data(chunk.utf8)) }
    return collector.finish()
}

@Test func collectorPassesPlainOutputThrough() {
    let result = collect(["hello ", "world\n"])
    #expect(result == AICollectedOutput(text: "hello world\n", truncated: false, omittedBytes: 0))
}

@Test func collectorRedactsSecretSplitAcrossChunks() {
    let result = collect(["pw: hun", "te", "r2 done"], secrets: ["hunter2"])
    #expect(result.text == "pw: [redacted] done")
}

@Test func collectorRedactsSecretAtTheEnd() {
    #expect(collect(["x hunter2"], secrets: ["hunter2"]).text == "x [redacted]")
}

@Test func collectorRedactsEveryOccurrenceAndPrefersTheLongestSecret() {
    let result = collect(["abcd ab abcd"], secrets: ["ab", "abcd"])
    #expect(result.text == "[redacted] [redacted] [redacted]")
}

@Test func collectorDoesNotLeakTheTailOfALongerSecret() {
    let result = collect(["ab", "cd"], secrets: ["ab", "abcd"])
    #expect(result.text == "[redacted]")
}

@Test func collectorFlushesAnUnfinishedPrefixAtTheEnd() {
    #expect(collect(["a hunt"], secrets: ["hunter2"]).text == "a hunt")
}

@Test func collectorIgnoresEmptySecrets() {
    #expect(collect(["abc"], secrets: [""]).text == "abc")
}

@Test func collectorLimitIncludesTheMarker() {
    let result = collect([String(repeating: "y", count: 500)], limit: 100)
    #expect(result.truncated)
    #expect(result.text.utf8.count == 100)
    #expect(result.text.hasSuffix(AIOutputCollector.marker))
    #expect(result.omittedBytes == 500 - (100 - AIOutputCollector.marker.utf8.count))
}

@Test func collectorKeepsOutputThatFitsExactly() {
    let result = collect([String(repeating: "y", count: 100)], limit: 100)
    #expect(!result.truncated)
    #expect(result.text.utf8.count == 100)
}

@Test func collectorCutsOnAScalarBoundary() {
    let result = collect([String(repeating: "\u{1F600}", count: 50)], limit: 100)
    #expect(result.truncated)
    #expect(result.text.utf8.count <= 100)
    #expect(!result.text.contains("\u{FFFD}"))
}

@Test func collectorCountsInvalidBytesAgainstTheLimit() {
    let collector = AIOutputCollector(limit: 64, secrets: [])
    collector.write(Data(repeating: 0xFF, count: 60))
    let result = collector.finish()
    #expect(result.text.utf8.count <= 64)
    #expect(result.truncated)
}

@Test func collectorNeverRevealsASecretAtTheCutPoint() {
    let secret = "s3cr3t-value"
    for padding in 0..<80 {
        let text = String(repeating: "p", count: padding) + secret + "tail"
        let result = collect([text], limit: 64 + 10, secrets: [secret])
        #expect(!result.text.contains("s3cr3t"))
        #expect(result.text.utf8.count <= 74)
    }
}

@Test func collectorStopsBufferingAfterTheLimit() {
    let collector = AIOutputCollector(limit: 64, secrets: ["x"])
    for _ in 0..<1000 { collector.write(Data(repeating: 0x61, count: 4096)) }
    let result = collector.finish()
    let shown = 64 - AIOutputCollector.marker.utf8.count
    #expect(result.text.utf8.count == 64)
    #expect(result.omittedBytes == 1000 * 4096 - shown)
}

@Test func truncationCountsTheRemainderAfterARedactedMatch() {
    let output = collect([String(repeating: "a", count: 62) + "secret" + "tail"], limit: 64, secrets: ["secret"])
    let payloadBytes = output.text.utf8.count - AIOutputCollector.marker.utf8.count
    #expect(output.omittedBytes == 62 + "[redacted]".utf8.count + 4 - payloadBytes)
}
