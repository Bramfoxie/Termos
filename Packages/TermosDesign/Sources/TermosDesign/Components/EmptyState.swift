import SwiftUI

public struct PrismEmptyState<Actions: View>: View {
    private enum Artwork {
        case symbol(String)
        case brand(BrandMark.Glyph, size: CGFloat)

        var isBranded: Bool {
            if case .brand = self { return true }
            return false
        }
    }

    private let artwork: Artwork
    private let title: String
    private let message: String?
    private let actions: Actions

    public init(
        systemImage: String,
        title: String,
        message: String? = nil,
        @ViewBuilder actions: () -> Actions
    ) {
        self.artwork = .symbol(systemImage)
        self.title = title
        self.message = message
        self.actions = actions()
    }

    public init(
        title: String,
        message: String,
        mark: BrandMark.Glyph = .prompt,
        markSize: CGFloat = 104,
        @ViewBuilder actions: () -> Actions
    ) {
        self.artwork = .brand(mark, size: markSize)
        self.title = title
        self.message = message
        self.actions = actions()
    }

    public var body: some View {
        let isBranded = artwork.isBranded
        VStack(spacing: 0) {
            Group {
                switch artwork {
                case .symbol(let name):
                    Image(systemName: name)
                        .font(PrismTextStyle.title.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                case .brand(let glyph, let size):
                    BrandMark(size: size, glyph: glyph)
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: title)
                .prismText(isBranded ? .title : .sectionHead)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, isBranded ? PrismSpacing.s32 : PrismSpacing.s12)
            if let message {
                Text(verbatim: message)
                    .prismText(isBranded ? .callout : .body)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: isBranded ? 470 : 440)
                    .padding(.top, isBranded ? PrismSpacing.s12 : PrismSpacing.s4)
            }
            if Actions.self != EmptyView.self {
                HStack(spacing: PrismSpacing.s8) { actions }
                    .padding(.top, isBranded ? PrismSpacing.s32 : PrismSpacing.s12)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

public typealias EmptyState<Actions: View> = PrismEmptyState<Actions>

extension PrismEmptyState where Actions == EmptyView {
    public init(title: String, message: String, mark: BrandMark.Glyph = .prompt, markSize: CGFloat = 104) {
        self.init(title: title, message: message, mark: mark, markSize: markSize) { EmptyView() }
    }

    public init(systemImage: String, title: String, message: String? = nil) {
        self.init(systemImage: systemImage, title: title, message: message) { EmptyView() }
    }
}
