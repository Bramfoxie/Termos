import SwiftUI
import TermosDesign
import TermosStore

/// Name, symbol and color of a host folder or a forward folder.
struct FolderEditorSheet: View {
    @Bindable var editor: FolderEditorModel
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        EditorLayout(
            title: editor.isNew ? l(.folderEditorNewTitle) : l(.folderEditorEditTitle),
            subtitle: subtitle
        ) {
            FolderBadge(symbol: .system(editor.symbol), color: editor.color, size: 40)
        } form: {
            ScrollView {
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
                    FormRow(l(.folderEditorIcon), labelWidth: EditorMetrics.labelWidth) {
                        SymbolPickerGrid(
                            selection: Binding(
                                get: { .system(editor.symbol) },
                                set: { if case .system(let name) = $0 { editor.symbol = name } }
                            ),
                            symbols: Presentation.folderSymbols.map { .system($0) },
                            tint: editor.color,
                            symbolName: l.symbolName
                        )
                        .accessibilityLabel(Text(verbatim: l(.folderEditorIcon)))
                    }
                    FormRow(l(.folderEditorColor), labelWidth: EditorMetrics.labelWidth) {
                        ColorSwatchPicker(selection: $editor.color, colors: Presentation.selectableColors, colorName: l.colorName)
                    }
                }
                .padding(PrismSpacing.s24)
            }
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
                Task {
                    if let saved = await editor.save() {
                        dismiss()
                        if editor.isNew, saved.kind == .hosts { window.selection = .folder(saved.id) }
                    }
                }
            } label: { Text(verbatim: editor.isNew ? l(.commonCreate) : l(.commonSave)) }
                .buttonStyle(.prismPrimary)
                .keyboardShortcut(.defaultAction)
        }
        .frame(width: 540, height: 460)
    }

    private var subtitle: String {
        if editor.isNew {
            return editor.kind == .hosts ? l(.folderEditorNewHostsNote) : l(.folderEditorNewForwardsNote)
        }
        return editor.kind == .hosts ? l(.folderHostsCount, editor.memberCount) : l(.folderForwardsCount, editor.memberCount)
    }
}
