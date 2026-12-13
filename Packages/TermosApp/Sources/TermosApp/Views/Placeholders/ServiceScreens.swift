import SwiftUI
import TermosDesign
import TermosStore

struct ServiceScreen<Content: View>: View {
    var overline: String
    var title: String
    var colors: [HostColor]
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                ScreenHeader(overline: overline, title: title).padding(.bottom, 20)
                content
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(WindowBackdrop(colors: colors, intensity: 0.8))
    }
}

struct ServiceEmptyCard<Actions: View>: View {
    var systemImage: String
    var title: String
    var message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        GlassCard(padding: 32) {
            VStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                Text(verbatim: message)
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) { actions }
            }
            .frame(maxWidth: .infinity)
        }
    }
}
