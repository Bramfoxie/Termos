import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPOptionsTests {
    @Test func numbersOutOfRangeAreBroughtIntoRangeWhenTheOptionsAreCreated() {
        let low = SFTPTransferOptions(pipelineDepth: Int.min, chunkSize: Int.min, maximumDepth: Int.min)
        #expect(low.pipelineDepth == 1)
        #expect(low.chunkSize == 1)
        #expect(low.maximumDepth == 1)
        let zero = SFTPTransferOptions(pipelineDepth: 0, chunkSize: 0, maximumDepth: 0)
        #expect(zero.pipelineDepth == 1)
        #expect(zero.chunkSize == 1)
        #expect(SFTPTransferOptions(pipelineDepth: Int.max).pipelineDepth == 256)
        #expect(SFTPClientConfiguration(maximumOutstandingRequests: -4).maximumOutstandingRequests == 1)
    }

    @Test func optionTypesHaveNoPublicMutableFields() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        for (file, type) in [("SFTPTransferTypes.swift", "public struct SFTPTransferOptions"), ("SFTPClient.swift", "public struct SFTPClientConfiguration")] {
            let text = try String(contentsOf: url.appending(path: "Sources/TermosSFTP/\(file)"), encoding: .utf8)
            let start = try #require(text.range(of: type))
            let body = text[start.lowerBound...]
            let end = try #require(body.range(of: "\n}\n"))
            #expect(!body[..<end.lowerBound].contains("public var "), "\(type) has a public var")
        }
    }

    @Test func aDepthOfZeroStillUploadsEverything() async throws {
        try await withTransfer { client, server, dir in
            let bytes = patternData(count: 100_000)
            let source = dir.appendingPathComponent("source.bin")
            try writeLocalFile(at: source, bytes: bytes)
            try await client.upload(localURL: source, to: "/up.bin", options: SFTPTransferOptions(pipelineDepth: 0))
            #expect(server.fileData("/up.bin") == bytes)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SFTPSummaryTests {
    @Test func theListsAreCappedAndTheCountsAreExact() {
        let tracker = TransferTracker(progress: nil, isTreeTransfer: true)
        for index in 0..<1500 {
            tracker.record(SFTPTransferEntry(path: "f\(index)", result: .failed(.badMessage)))
            tracker.record(SFTPTransferEntry(path: "s\(index)", result: .skipped(.symbolicLink)))
        }
        let summary = tracker.result()
        #expect(summary.failedCount == 1500)
        #expect(summary.skippedCount == 1500)
        #expect(summary.failed.count == SFTPTransferSummary.retainedEntryLimit)
        #expect(summary.skipped.count == SFTPTransferSummary.retainedEntryLimit)
        #expect(summary.failed.first?.path == "f0")
        #expect(!summary.isComplete)
    }
}
