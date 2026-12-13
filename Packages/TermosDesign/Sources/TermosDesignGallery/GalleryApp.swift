import AppKit
import SwiftUI
import TermosDesign

/// The gallery window: a page list and the selected page in light and dark side by side.
public struct GalleryApp: App {
    public init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    public var body: some Scene {
        WindowGroup("TermosDesign gallery") {
            GalleryRootView()
                .frame(minWidth: 1100, minHeight: 700)
                .onAppear { NSApplication.shared.activate() }
        }
    }
}

struct GalleryRootView: View {
    @State private var selection: String? = GalleryCatalog.pages.first?.id
    @State private var zoom: Double = 0.5
    @State private var backing: GlassBacking = .frosted

    var body: some View {
        NavigationSplitView {
            List(GalleryCatalog.pages, selection: $selection) { page in
                Text(verbatim: page.title).tag(page.id)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            if let page = GalleryCatalog.pages.first(where: { $0.id == selection }) {
                ScrollView([.horizontal, .vertical]) {
                    HStack(alignment: .top, spacing: 24) {
                        page.view(colorScheme: .light)
                        page.view(colorScheme: .dark)
                    }
                    .environment(\.prismGlassBacking, backing)
                    .scaleEffect(zoom, anchor: .topLeading)
                    .frame(
                        width: (page.width * 2 + 24) * zoom,
                        height: (page.fixedHeight ?? 2400) * zoom,
                        alignment: .topLeading
                    )
                    .padding(24)
                }
                .toolbar {
                    ToolbarItem {
                        Picker(selection: $backing) {
                            Text(verbatim: "Frosted").tag(GlassBacking.frosted)
                            Text(verbatim: "Liquid Glass").tag(GlassBacking.liquid)
                        } label: {
                            Text(verbatim: "Glass")
                        }
                        .pickerStyle(.segmented)
                    }
                    ToolbarItem {
                        Slider(value: $zoom, in: 0.25...1) { Text(verbatim: "Zoom") }
                            .frame(width: 140)
                    }
                }
            }
        }
    }
}
