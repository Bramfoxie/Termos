import AppKit
import Testing

@testable import TermosApp

@MainActor
struct FolderSymbolTests {
    @Test func groupsOfferDistinctSystemSymbols() {
        let names = FolderSymbolGroup.all.flatMap { $0.symbols.map(\.name) }
        #expect(FolderSymbolGroup.all.count == 7)
        #expect(Set(names).count == names.count)
        #expect(names.count >= 48)
        for name in names {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }

    @Test func searchMatchesLocalizedNamesAndSystemNames() {
        let russian = Localizer(language: .russian)
        let rack = FolderSymbolGroup.matching("  СЕРВЕР  ", localizer: russian)
        #expect(rack.flatMap { $0.symbols.map(\.name) } == ["server.rack"])
        #expect(FolderSymbolGroup.matching("Инфраструктура", localizer: russian).first?.symbols.count == 8)
        #expect(FolderSymbolGroup.matching("archivebox", localizer: russian).first?.symbols.first?.name == "archivebox")
    }
}
