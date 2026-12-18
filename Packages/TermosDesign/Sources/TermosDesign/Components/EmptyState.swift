import SwiftUI

public struct PrismEmptyState<Actions: View>: View {
    private let systemImage: String
    private let title: String
    private let message: String?
    private let actions: Actions

    public init(
        systemImage: String,
        title: String,
        message: String? = nil,
        @ViewBuilder actions: () -> Actions
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.actions = actions()
    }

    public var body: some View {
        VStack(spacing: PrismSpacing.s12) {
            Image(systemName: systemImage)
                .font(PrismTextStyle.title.font)
                .foregroundStyle(PrismColorToken.inkTertiary)
                .accessibilityHidden(true)
            VStack(spacing: PrismSpacing.s4) {
                Text(verbatim: title)
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                if let message {
                    Text(verbatim: message)
                        .prismText(.body)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 440)
            HStack(spacing: PrismSpacing.s8) { actions }
        }
        .frame(maxWidth: .infinity)
    }
}

extension PrismEmptyState where Actions == EmptyView {
    public init(systemImage: String, title: String, message: String? = nil) {
        self.init(systemImage: systemImage, title: title, message: message) { EmptyView() }
    }
}
