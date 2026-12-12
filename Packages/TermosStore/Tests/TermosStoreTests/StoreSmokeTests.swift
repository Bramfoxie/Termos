import SwiftData
import Testing

@testable import TermosStore

@Test func inMemoryContainerOpens() async throws {
    let container = try makeStoreContainer(inMemory: true)
    let folders = try ModelContext(container).fetch(FetchDescriptor<Folder>())
    #expect(folders.isEmpty)
}
