import SwiftUI
import TermosDesign

/// The six states every interactive component is shown in.
enum DemoState: String, CaseIterable, Identifiable {
    case normal, hover, pressed, focused, selected, disabled

    var id: String { rawValue }

    var title: String { rawValue.capitalized }

    var forced: PrismForcedInteraction? {
        switch self {
        case .hover: .hover
        case .pressed: .pressed
        case .focused: .focused
        default: nil
        }
    }

    var isSelected: Bool { self == .selected }
}

/// A component rendered once per state with the state name under it.
struct StatesRow<Content: View>: View {
    var title: String
    var states: [DemoState] = DemoState.allCases
    var spacing: CGFloat = 20
    @ViewBuilder var content: (DemoState) -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PrismColorToken.inkSecondary)
            HStack(alignment: .top, spacing: spacing) {
                ForEach(states) { state in
                    VStack(spacing: 8) {
                        content(state)
                            .prismForcedInteraction(state.forced)
                            .disabled(state == .disabled)
                        Text(verbatim: state.title)
                            .font(.system(size: 11))
                            .foregroundStyle(PrismColorToken.inkTertiary)
                    }
                }
            }
        }
    }
}

/// A titled block of a catalog page.
struct CatalogSection<Content: View>: View {
    var title: String
    var note: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title)
                    .font(.system(size: 20, weight: .bold))
                    .tracking(-0.3)
                if let note {
                    Text(verbatim: note)
                        .font(.system(size: 12.5))
                        .foregroundStyle(PrismColorToken.inkSecondary)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A page column with the ambient wash behind it, so glass has light to refract.
struct CatalogPage<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 40) {
            Text(verbatim: title)
                .prismText(.title)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .top) {
            AmbientWash(colors: [.coral, .violet, .teal], intensity: 0.8)
                .frame(height: 420)
                .padding(-40)
        }
    }
}

/// A colorful backdrop for showing glass over content.
struct GlassBackdrop<Content: View>: View {
    var height: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            Wallpaper()
            VStack(spacing: 28) {
                ForEach(0..<2) { row in
                    HStack(spacing: 34) {
                        ForEach(Array(HostColor.allCases.enumerated()), id: \.offset) { index, color in
                            HostTile(symbol: HostSymbol.pickerSet[(index + row * 5) % HostSymbol.pickerSet.count], color: color, size: 58)
                        }
                    }
                    .offset(x: row == 0 ? -40 : 40)
                }
            }
            .rotationEffect(.degrees(-8))
            .opacity(0.9)
            content
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous))
    }
}
