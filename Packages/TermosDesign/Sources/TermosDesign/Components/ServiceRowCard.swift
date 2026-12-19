import SwiftUI

public struct ServiceRowCard<Details: View, Actions: View>: View {
    private let symbol: HostSymbol
    private let tint: HostColor?
    private let title: String
    private let subtitle: String
    private let isSelected: Bool
    private let details: Details
    private let actions: Actions

    public init(
        symbol: HostSymbol,
        tint: HostColor?,
        title: String,
        subtitle: String,
        isSelected: Bool = false,
        @ViewBuilder details: () -> Details,
        @ViewBuilder actions: () -> Actions
    ) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.details = details()
        self.actions = actions()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
        GlassCard(padding: PrismSpacing.s12) {
            HStack(spacing: PrismSpacing.s12) {
                HostTile(symbol: symbol, color: tint, size: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: PrismSpacing.s4) {
                    Text(verbatim: title)
                        .prismText(.cardTitle)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: subtitle)
                        .prismText(.caption)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    details
                }
                .layoutPriority(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: PrismSpacing.s8) { actions }
            }
            .frame(minHeight: 40)
        }
        .overlay {
            if isSelected {
                shape.strokeBorder(PrismColorToken.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(shape)
    }
}
