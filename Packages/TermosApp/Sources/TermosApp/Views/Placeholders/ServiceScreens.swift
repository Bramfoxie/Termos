import SwiftUI
import TermosDesign
import TermosStore

struct ServiceScreen<Header: View, Content: View>: View {
    var colors: [HostColor]
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content

    var body: some View {
        ScreenScaffold {
            header
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    StorageWarningBanner().padding(.bottom, 16)
                    content
                }
                .screenContentInsets()
            }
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
        GlassCard(padding: PrismSpacing.s32) {
            PrismEmptyState(systemImage: systemImage, title: title, message: message) { actions }
        }
    }
}
