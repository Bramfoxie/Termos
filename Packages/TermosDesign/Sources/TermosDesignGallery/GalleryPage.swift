import SwiftUI
import TermosDesign

/// One page of the gallery, rendered once per appearance.
public struct GalleryPage: Identifiable {
    public enum Kind: Sendable {
        /// A catalog of tokens or components, `width` wide and as tall as its content.
        case catalog(width: CGFloat)
        /// A composed screen at the 1600 by 1000 frame of the mockup.
        case screen
    }

    public let id: String
    public let title: String
    public let kind: Kind
    let content: @MainActor () -> AnyView

    init<Content: View>(id: String, title: String, kind: Kind, @ViewBuilder content: @escaping @MainActor () -> Content) {
        self.id = id
        self.title = title
        self.kind = kind
        self.content = { AnyView(content()) }
    }

    public var width: CGFloat {
        switch kind {
        case .catalog(let width): width
        case .screen: MockMetrics.size.width
        }
    }

    public var fixedHeight: CGFloat? {
        switch kind {
        case .catalog: nil
        case .screen: MockMetrics.size.height
        }
    }

    /// The page in one appearance, with its background, ready to render.
    @MainActor public func view(colorScheme: ColorScheme) -> some View {
        PageSurface(page: self)
            .environment(\.colorScheme, colorScheme)
    }
}

struct PageSurface: View {
    var page: GalleryPage

    var body: some View {
        Group {
            switch page.kind {
            case .catalog:
                page.content()
                    .padding(40)
                    .frame(width: page.width, alignment: .topLeading)
                    .background(PrismColorToken.background)
            case .screen:
                page.content()
                    .frame(width: MockMetrics.size.width, height: MockMetrics.size.height)
            }
        }
        .foregroundStyle(PrismColorToken.inkPrimary)
    }
}

public enum GalleryCatalog {
    @MainActor public static let pages: [GalleryPage] = [
        GalleryPage(id: "tokens-color", title: "Color tokens", kind: .catalog(width: 1200)) { ColorTokensPage() },
        GalleryPage(id: "tokens-type", title: "Type, radii, spacing, effects", kind: .catalog(width: 1200)) { MetricTokensPage() },
        GalleryPage(id: "identity", title: "Host tiles, status, light", kind: .catalog(width: 1200)) { IdentityPage() },
        GalleryPage(id: "glass", title: "Glass surfaces", kind: .catalog(width: 1200)) { GlassPage() },
        GalleryPage(id: "buttons", title: "Buttons and toolbars", kind: .catalog(width: 1200)) { ButtonsPage() },
        GalleryPage(id: "navigation", title: "Tabs and sidebar", kind: .catalog(width: 1200)) { NavigationPage() },
        GalleryPage(id: "inputs", title: "Fields and pickers", kind: .catalog(width: 1200)) { InputsPage() },
        GalleryPage(id: "feedback", title: "Feedback and progress", kind: .catalog(width: 1200)) { FeedbackPage() },
        GalleryPage(id: "confirmation", title: "Confirmations", kind: .catalog(width: 1200)) { ConfirmationPage() },
        GalleryPage(id: "agent", title: "Approval and host keys", kind: .catalog(width: 1200)) { AgentPage() },
        GalleryPage(id: "home", title: "Screen: home", kind: .screen) { HomeScreen() },
        GalleryPage(id: "terminal", title: "Screen: terminal", kind: .screen) { TerminalScreen() },
        GalleryPage(id: "editor", title: "Screen: host editor", kind: .screen) { EditorScreen() },
    ]
}
