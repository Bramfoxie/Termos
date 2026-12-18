import SwiftUI
import TermosDesign

enum EditorMetrics {
    static let labelWidth: CGFloat = 112
}

struct EditorLayout<Icon: View, Form: View, Footer: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var icon: Icon
    @ViewBuilder var form: Form
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: PrismSpacing.s12) {
                icon.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: PrismSpacing.s4) {
                    Text(verbatim: title)
                        .prismText(.sheetTitle)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: subtitle)
                        .prismText(.caption)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, PrismSpacing.s24)
            .frame(height: 76)
            PrismHairline()
            form
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            PrismHairline()
            HStack(spacing: PrismSpacing.s8) { footer }
                .padding(.horizontal, PrismSpacing.s24)
                .frame(height: 64)
        }
        .background(PrismColorToken.sheetFill)
    }
}
