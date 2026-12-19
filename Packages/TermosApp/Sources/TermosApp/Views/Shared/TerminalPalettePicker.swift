import SwiftUI
import TermosDesign
import TermosStore

struct TerminalPalettePicker: View {
    @Binding var selection: TerminalPaletteChoice
    @Environment(\.localizer) private var l
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: PrismSpacing.s12, verticalSpacing: PrismSpacing.s8) {
            GridRow {
                ForEach(TerminalPaletteChoice.allCases) { choice in
                    TerminalPaletteSwatch(palette: palette(for: choice), isSelected: selection == choice, accessibilityLabel: l.paletteName(choice)) {
                        selection = choice
                    }
                    .accessibilityHint(Text(verbatim: description(for: choice)))
                }
            }
            GridRow(alignment: .firstTextBaseline) {
                ForEach(TerminalPaletteChoice.allCases) { choice in
                    Text(verbatim: l.paletteName(choice))
                        .prismText(.bodyEmphasis)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .accessibilityHidden(true)
            GridRow(alignment: .top) {
                ForEach(TerminalPaletteChoice.allCases) { choice in
                    Text(verbatim: description(for: choice))
                        .prismText(.caption)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func palette(for choice: TerminalPaletteChoice) -> TerminalPalette {
        switch choice {
        case .automatic: .resolved(for: appearance)
        case .night: .night
        case .day: .day
        }
    }

    private func description(for choice: TerminalPaletteChoice) -> String {
        switch choice {
        case .automatic: l(.paletteAutomaticDescription)
        case .night: l(.paletteNightDescription)
        case .day: l(.paletteDayDescription)
        }
    }
}
