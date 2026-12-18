import SwiftUI
import TermosDesign

/// Where the forward and route editor sits: beside the list while the list keeps a usable
/// width, else over it.
enum EditorPlacement: Equatable {
    case beside
    case over

    static let panelWidth: CGFloat = 400
    static let inset = PrismRadius.windowPanelInset
    /// The narrowest list whose title and rows still read.
    static let listWidth: CGFloat = 560

    static func of(windowWidth: CGFloat, sidebarWidth: CGFloat) -> EditorPlacement {
        windowWidth - sidebarWidth - panelWidth - inset >= listWidth ? .beside : .over
    }
}

/// The glass panel that holds an editor at the trailing edge of the window.
struct EditorPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous)
        content
            .clipShape(shape)
            .prismGlass(in: shape, level: .sheet, shadow: .float)
            .frame(width: EditorPlacement.panelWidth)
            .padding([.trailing, .bottom], EditorPlacement.inset)
    }
}
