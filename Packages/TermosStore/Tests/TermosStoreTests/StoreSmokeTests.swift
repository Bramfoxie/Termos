import SwiftData
import Testing

@testable import TermosStore

@Test @MainActor func inMemoryContainerOpens() throws {
    let container = try makeStoreContainer(inMemory: true)
    let folders = try container.mainContext.fetch(FetchDescriptor<Folder>())
    #expect(folders.isEmpty)
}
