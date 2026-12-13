import SwiftUI
import TermosDesign
import TermosStore

/// Name, symbol and color of a host folder or a forward folder.
struct FolderEditorSheet: View {
    @Bindable var editor: FolderEditorModel
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l
    @Environment(\.dismiss) private var dismiss

    private let columns = Array(repeating: GridItem(.fixed(40), spacing: 8), count: 6)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                FolderBadge(symbol: .system(editor.symbol), color: editor.color, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: editor.isNew ? l(.folderEditorNewTitle) : l(.folderEditorEditTitle))
                        .prismText(.sheetTitle)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: subtitle)
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                }
            }
            .padding(.bottom, 20)

            PrismTextField(
                l(.folderEditorName),
                text: $editor.name,
                prompt: editor.kind == .hosts ? l(.folderEditorNamePromptHosts) : l(.folderEditorNamePromptForwards),
                error: editor.error.map { l($0) },
                labelWidth: nil
            )

            GroupLabel(l(.folderEditorIcon)).padding(.top, 18).padding(.bottom, 6)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(Presentation.folderSymbols, id: \.self) { symbol in
                    symbolButton(symbol)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: l(.folderEditorIcon)))

            GroupLabel(l(.folderEditorColor)).padding(.top, 18).padding(.bottom, 6)
            ColorSwatchPicker(selection: $editor.color, colors: Presentation.selectableColors, colorName: l.colorName)

            Spacer(minLength: 24)

            HStack(spacing: 10) {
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
        }
        .padding(24)
        .frame(width: 400, height: 520)
        .background {
            ZStack(alignment: .top) {
                Rectangle().fill(PrismColorToken.sheetFill)
                LinearGradient(colors: [editor.color.wash(0.16), editor.color.wash(0)], startPoint: .top, endPoint: .center)
            }
            .accessibilityHidden(true)
        }
    }

    private var subtitle: String {
        if editor.isNew {
            return editor.kind == .hosts ? l(.folderEditorNewHostsNote) : l(.folderEditorNewForwardsNote)
        }
        return editor.kind == .hosts ? l(.folderHostsCount, editor.memberCount) : l(.folderForwardsCount, editor.memberCount)
    }

    private func symbolButton(_ symbol: String) -> some View {
        let isSelected = editor.symbol == symbol
        return Button { editor.symbol = symbol } label: {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isSelected ? AnyShapeStyle(editor.color.color) : AnyShapeStyle(PrismColorToken.inkSecondary))
                .frame(width: 40, height: 40)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isSelected ? AnyShapeStyle(editor.color.wash(0.16)) : AnyShapeStyle(PrismColorToken.field))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(isSelected ? AnyShapeStyle(editor.color.color) : AnyShapeStyle(PrismColorToken.hairline), lineWidth: isSelected ? 1.5 : 0.5)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: l.symbolName(symbol)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
