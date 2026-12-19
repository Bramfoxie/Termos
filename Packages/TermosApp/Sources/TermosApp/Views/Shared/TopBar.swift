import AppKit
import SwiftUI
import TermosDesign

/// A screen of the main window: its top bar at the height of the sidebar header row, then
/// its content. The content starts one gap below the bar and keeps one gap to the sidebar
/// and the window edge.
struct ScreenScaffold<Bar: View, Content: View>: View {
    @ViewBuilder var bar: Bar
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            bar
                .frame(height: PrismWindowLayout.barHeight)
                .padding([.top, .horizontal], PrismWindowLayout.gap)
                // Menus and suggestion lists that open below the bar draw over the content.
                .zIndex(1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

extension View {
    /// The insets of scrolling content under a top bar: one gap at the top and the sides, so
    /// that cards keep their shadow, and room at the bottom.
    func screenContentInsets(bottom: CGFloat = 32) -> some View {
        padding(.horizontal, PrismWindowLayout.gap)
            .padding(.top, PrismWindowLayout.gap)
            .padding(.bottom, bottom)
    }
}

/// The top bar of a screen: filters and search at the leading end, actions at the trailing
/// end, and empty space between them that moves the window.
///
/// When the controls do not fit, the bar tries the presentations in order: the search
/// becomes an icon first, then labeled actions become icons with tooltips.
struct TopBar<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: (HeaderActionsPresentation) -> Leading
    @ViewBuilder var trailing: (HeaderActionsPresentation) -> Trailing

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(.expanded)
            row(.compactSearch)
            row(.icons)
            row(.overflow)
        }
        .frame(maxWidth: .infinity)
        .background(BarDragArea())
    }

    private func row(_ presentation: HeaderActionsPresentation) -> some View {
        HStack(spacing: PrismSpacing.s8) {
            leading(presentation)
                .reportsTopBarPart(.leading, presentation: presentation)
            Spacer(minLength: PrismSpacing.s24)
            trailing(presentation)
                .fixedSize(horizontal: true, vertical: false)
                .reportsTopBarPart(.trailing, presentation: presentation)
        }
    }
}

extension TopBar where Trailing == EmptyView {
    init(@ViewBuilder leading: @escaping (HeaderActionsPresentation) -> Leading) {
        self.init(leading: leading) { _ in EmptyView() }
    }
}

enum HeaderActionsPresentation: Sendable {
    case expanded
    case compactSearch
    case icons
    /// Nothing fit; the controls are compressed. Tests fail on this presentation.
    case overflow
}

/// Empty space in a top bar or the sidebar header: drags the window, and a double click zooms
/// it, as a title bar does. Full screen windows do not move.
struct BarDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            if event.clickCount == 2 {
                window.performZoom(nil)
            } else {
                window.performDrag(with: event)
            }
        }
    }
}

/// A labeled top bar action that becomes an icon with a tooltip when space runs out.
struct HeaderActionButton: View {
    var title: String
    var systemImage: String
    var presentation: HeaderActionsPresentation
    var tooltip: String?
    var action: () -> Void

    var body: some View {
        Group {
            if presentation == .icons || presentation == .overflow {
                PrismIconButton(systemImage: systemImage, accessibilityLabel: title, diameter: PrismWindowLayout.barHeight, action: action)
            } else {
                ToolbarTextButton(title, systemImage: systemImage, size: PrismWindowLayout.barControl, action: action)
            }
        }
        .fixedSize()
        .help(Text(verbatim: tooltip ?? title))
    }
}

struct NewHostButton: View {
    let window: WindowModel
    var presentation: HeaderActionsPresentation
    @Environment(\.localizer) private var l

    var body: some View {
        HeaderActionButton(
            title: l(.toolbarNewHost), systemImage: "plus", presentation: presentation, tooltip: l(.toolbarNewHostHelp)
        ) {
            window.newHost()
        }
    }
}

/// An icon action of a top bar, such as the sort menu or a panel toggle.
struct TopBarIconButton: View {
    var systemImage: String
    var title: String
    var isActive = false
    var action: () -> Void

    var body: some View {
        PrismIconButton(
            systemImage: systemImage, accessibilityLabel: title, isActive: isActive,
            diameter: PrismWindowLayout.barHeight, action: action
        )
    }
}

enum TopBarPart: Sendable {
    case leading
    case trailing
}

#if DEBUG
/// Where the parts of the shown top bar row ended up, in window coordinates.
struct TopBarPartFrame: Equatable, Sendable {
    var part: TopBarPart
    var presentation: HeaderActionsPresentation
    var frame: CGRect
}

struct TopBarPartsKey: PreferenceKey {
    static let defaultValue: [TopBarPartFrame] = []

    static func reduce(value: inout [TopBarPartFrame], nextValue: () -> [TopBarPartFrame]) {
        value.append(contentsOf: nextValue())
    }
}
#endif

extension View {
    @ViewBuilder
    func reportsTopBarPart(_ part: TopBarPart, presentation: HeaderActionsPresentation) -> some View {
#if DEBUG
        background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: TopBarPartsKey.self,
                    value: [TopBarPartFrame(part: part, presentation: presentation, frame: geometry.frame(in: .global))]
                )
            }
        }
#else
        self
#endif
    }
}
