import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct SFTPLocalDirectoryTests {
    @Test func linksWithTheNameOfAnEntryAreNotFollowed() async throws {
        try await withTransfer { client, server, dir in
            let files = FileManager.default
            let tree = dir.appendingPathComponent("tree")
            let outside = dir.appendingPathComponent("outside")
            try files.createDirectory(at: tree, withIntermediateDirectories: false)
            try files.createDirectory(at: outside, withIntermediateDirectories: false)
            try Data("secret".utf8).write(to: outside.appendingPathComponent("a"))
            try files.createSymbolicLink(at: tree.appendingPathComponent("folder"), withDestinationURL: outside)
            try files.createSymbolicLink(
                at: tree.appendingPathComponent("file"), withDestinationURL: outside.appendingPathComponent("a"))

            let directory = try SFTPLocalDirectory(path: tree.path)
            #expect(try directory.entry("folder")?.kind == .symbolicLink)
            #expect(throws: SFTPError.self) { try directory.directory("folder") }
            await #expect(throws: SFTPError.unsupportedFileType(path: "file")) {
                try await client.upload("file", in: directory, to: "/file")
            }
            #expect(server.entry("/file") == nil)
        }
    }

    @Test func aDirectoryHeldOpenKeepsItsContentWhenItsPathBecomesALink() async throws {
        try await withTransfer { client, server, dir in
            let files = FileManager.default
            let tree = dir.appendingPathComponent("tree")
            let outside = dir.appendingPathComponent("outside")
            try files.createDirectory(at: tree, withIntermediateDirectories: false)
            try files.createDirectory(at: outside, withIntermediateDirectories: false)
            try Data("own".utf8).write(to: tree.appendingPathComponent("a"))
            try Data("secret".utf8).write(to: outside.appendingPathComponent("a"))
            let directory = try SFTPLocalDirectory(path: tree.path)
            let identity = try directory.identity()

            try files.moveItem(at: tree, to: dir.appendingPathComponent("aside"))
            try files.createSymbolicLink(at: tree, withDestinationURL: outside)

            try await client.upload("a", in: directory, to: "/a")
            #expect(server.fileData("/a") == Data("own".utf8))
            #expect(try directory.names() == ["a"])
            #expect(try SFTPLocalDirectory(path: tree.path).identity() != identity)
        }
    }
}
