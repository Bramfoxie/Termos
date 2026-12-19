import AppKit
import SwiftUI
import TermosDesign
import TermosStore

/// Name, icon and color of a host folder or a forward folder.
struct FolderEditorSheet: View {
    private enum IconMode { case symbols, emoji }

    @Bindable var editor: FolderEditorModel
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l
    @Environment(\.dismiss) private var dismiss
    @FocusState private var emojiFocused: Bool
    @State private var mode: IconMode
    @State private var symbol: HostSymbol
    @State private var emoji: String
    @State private var search = ""

    init(editor: FolderEditorModel, window: WindowModel) {
        self.editor = editor
        self.window = window
        let emoji = FolderIcon.emoji(in: editor.symbol)
        _mode = State(initialValue: emoji == nil ? .symbols : .emoji)
        _symbol = State(initialValue: .system(emoji == nil ? editor.symbol : Presentation.defaultFolderSymbol))
        _emoji = State(initialValue: emoji ?? "")
    }

    private var selectedIcon: String? {
        if mode == .emoji { return FolderIcon.emoji(in: emoji) }
        if case .system(let name) = symbol { return name }
        return nil
    }

    var body: some View {
        EditorLayout(
            title: editor.isNew ? l(.folderEditorNewTitle) : l(.folderEditorEditTitle),
            subtitle: subtitle
        ) {
            FolderBadge(symbol: .system(selectedIcon ?? Presentation.defaultFolderSymbol), color: editor.color, size: 40)
        } form: {
            VStack(alignment: .leading, spacing: PrismSpacing.s16) {
                PrismGroup {
                    FormRow(l(.folderEditorName), labelWidth: EditorMetrics.labelWidth) {
                        PrismTextField(
                            nil,
                            text: $editor.name,
                            prompt: editor.kind == .hosts ? l(.folderEditorNamePromptHosts) : l(.folderEditorNamePromptForwards),
                            error: editor.error.map { l($0) }
                        )
                        .accessibilityLabel(Text(verbatim: l(.folderEditorName)))
                    }
                    FormRow(l(.folderEditorColor), labelWidth: EditorMetrics.labelWidth) {
                        ColorSwatchPicker(selection: $editor.color, colors: Presentation.selectableColors, colorName: l.colorName)
                    }
                }
                iconPicker
            }
            .padding(PrismSpacing.s24)
        } footer: {
            if !editor.isNew, let folder = window.environment.library.folder(editor.folderID) {
                Button {
                    dismiss()
                    window.pendingDeletion = .folder(folder)
                } label: { Text(verbatim: l(.commonDelete)) }
                    .buttonStyle(.prismDestructive)
            }
            Spacer()
            Button { dismiss() } label: { Text(verbatim: l(.commonCancel)) }
                .buttonStyle(.prismSecondary)
                .keyboardShortcut(.cancelAction)
            Button {
                guard let selectedIcon else { return }
                editor.symbol = selectedIcon
                Task {
                    if let saved = await editor.save() {
                        dismiss()
                        if editor.isNew, saved.kind == .hosts { window.selection = .folder(saved.id) }
                    }
                }
            } label: { Text(verbatim: editor.isNew ? l(.commonCreate) : l(.commonSave)) }
                .buttonStyle(.prismPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedIcon == nil)
        }
        .frame(width: 540, height: 550)
    }

    private var iconPicker: some View {
        VStack(alignment: .leading, spacing: PrismSpacing.s8) {
            HStack {
                GroupLabel(l(.folderEditorIcon))
                Spacer()
                PrismSegmentedControl(selection: $mode, segments: [
                    PrismSegment(.symbols, title: l(.folderEditorSymbols)),
                    PrismSegment(.emoji, title: l(.folderEditorEmoji)),
                ])
                .accessibilityLabel(l(.folderEditorIcon))
            }
            if mode == .symbols {
                symbolPicker
            } else {
                emojiPicker
            }
        }
    }

    private var symbolPicker: some View {
        let groups = FolderSymbolGroup.matching(search, localizer: l)
        return VStack(alignment: .leading, spacing: PrismSpacing.s8) {
            PrismSearchField(text: $search, prompt: l(.folderEditorSearchIcons), clearLabel: l(.commonClear))
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: PrismSpacing.s12) {
                        Color.clear.frame(height: 0).id("top")
                        if groups.isEmpty {
                            PrismEmptyState(systemImage: "magnifyingglass", title: l(.folderEditorNoIcons))
                        }
                        ForEach(groups) { group in
                            symbolGroup(group)
                        }
                    }
                    .padding(.bottom, PrismSpacing.s4)
                }
                .onChange(of: search) { reader.scrollTo("top", anchor: .top) }
            }
        }
    }

    private func symbolGroup(_ group: FolderSymbolGroup) -> some View {
        VStack(alignment: .leading, spacing: PrismSpacing.s4) {
            GroupLabel(l(group.title))
                .accessibilityAddTraits(.isHeader)
            SymbolPickerGrid(
                selection: $symbol,
                symbols: group.symbols.map { .system($0.name) },
                tint: editor.color,
                columns: 8
            ) { icon in
                if case .system(let name) = icon, let item = group.symbols.first(where: { $0.name == name }) {
                    return l(item.label)
                }
                return l.symbolName(icon)
            }
            .accessibilityLabel(l(group.title))
        }
    }

    private var emojiPicker: some View {
        VStack(alignment: .leading, spacing: PrismSpacing.s8) {
            EmojiPickerGrid(selection: $emoji)
                .accessibilityLabel(l(.folderEditorEmoji))
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: PrismSpacing.s8) {
                    emojiField
                    emojiPaletteButton
                }
                VStack(alignment: .leading, spacing: PrismSpacing.s8) {
                    emojiField
                    emojiPaletteButton
                }
            }
            Spacer()
        }
    }

    private var emojiField: some View {
        PrismTextField(
            nil, text: $emoji, prompt: l(.folderEditorEmojiPrompt),
            error: !emoji.isEmpty && selectedIcon == nil ? l(.folderEditorEmojiInvalid) : nil,
            focus: $emojiFocused
        )
        .accessibilityLabel(l(.folderEditorEmoji))
    }

    private var emojiPaletteButton: some View {
        Button {
            emojiFocused = true
            Task { @MainActor in
                await Task.yield()
                // The pick is inserted at the selection, so it replaces the current emoji.
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                NSApp.orderFrontCharacterPalette(nil)
            }
        } label: {
            Text(verbatim: l(.folderEditorEmojiPalette))
        }
        .buttonStyle(.prismSecondary)
    }

    private var subtitle: String {
        if editor.isNew {
            return editor.kind == .hosts ? l(.folderEditorNewHostsNote) : l(.folderEditorNewForwardsNote)
        }
        return editor.kind == .hosts ? l(.folderHostsCount, editor.memberCount) : l(.folderForwardsCount, editor.memberCount)
    }
}
