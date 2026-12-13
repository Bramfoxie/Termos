import Testing
@testable import TermosDesign

@Suite("Fingerprint layout")
struct FingerprintTests {
    @Test func aSHA256DigestSplitsIntoEvenGroups() {
        let value = "SHA256:kI+ypcEbvpRhchpoCDcRoPCPKzDxGusMm0r8MrTENxI"
        let lines = value.groupedForReading.split(separator: "\n").map(String.init)
        #expect(lines == ["SHA256:", "kI+y pcEb vpRh chpo CDcR oPCP", "KzDx GusM m0r8 MrTE NxI"])
        #expect(lines.joined().replacingOccurrences(of: " ", with: "") == value)
    }

    @Test func noGroupIsASingleCharacter() {
        let body = String(repeating: "a", count: 41)
        let groups = ("SHA256:" + body).groupedForReading.split(whereSeparator: { $0 == " " || $0 == "\n" })
        #expect(groups.dropFirst().allSatisfy { $0.count >= 2 })
        #expect(groups.last?.count == 5)
    }

    @Test func linesHoldAtMostSixGroups() {
        for count in 1...90 {
            let lines = String(repeating: "b", count: count).groupedForReading.split(separator: "\n")
            #expect(lines.allSatisfy { $0.split(separator: " ").count <= 6 })
            let sizes = lines.map { $0.split(separator: " ").count }
            #expect((sizes.max() ?? 0) - (sizes.min() ?? 0) <= 1, "count \(count): \(sizes)")
        }
    }

    @Test func groupedValuesStayAsTheyAre() {
        let md5 = "MD5:16:27:ac:a5:76:28:2d:36:63:1b:56:4d:eb:df:a6:48"
        #expect(md5.groupedForReading == md5)
        #expect("".groupedForReading == "")
    }
}
