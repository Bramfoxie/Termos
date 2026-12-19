import TermosDesign
import Testing

@Test(arguments: [
    "\u{1F4C1}", "\u{2764}\u{FE0F}", "\u{1F44D}\u{1F3FD}",
    "\u{1F1FA}\u{1F1E6}", "1\u{FE0F}\u{20E3}",
    "\u{1F469}\u{1F3FE}\u{200D}\u{1F4BB}",
    "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}",
])
func singleEmojiArePreserved(_ input: String) {
    #expect(FolderIcon.emoji(in: input) == input)
}

@Test(arguments: [
    "", "folder.fill", "a", "1", "#", "\u{2764}\u{FE0E}", "\u{1F3FE}", "\u{1F1FA}",
    " \u{1F4C1}", "\u{1F4C1}\u{1F4C1}", "\u{1F4C1}\u{200D}", "\u{1F4C1}\u{0301}",
])
func nonEmojiFolderValuesAreRejected(_ input: String) {
    #expect(FolderIcon.emoji(in: input) == nil)
}

@MainActor
@Test func suggestedEmojiAreValidFolderIcons() {
    let suggestions = EmojiPickerGrid.suggestions
    #expect(suggestions.count == 40)
    #expect(Set(suggestions).count == suggestions.count)
    for emoji in suggestions {
        #expect(FolderIcon.emoji(in: emoji) == emoji)
    }
}
