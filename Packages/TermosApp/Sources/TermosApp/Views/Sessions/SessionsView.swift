import SwiftUI
import TermosDesign
import TermosStore

/// Every open session of the app, in every window.
struct SessionsView: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        let handles = window.environment.sessions.handles
        let live = window.environment.sessions.liveHandles.count
        ServiceScreen(overline: l(.sessionsOverline, handles.count), title: l(.sidebarSessions), colors: [.green, .teal]) {
            if handles.isEmpty {
                ServiceEmptyCard(
                    systemImage: "apple.terminal",
                    title: l(.sessionsEmptyTitle),
                    message: l(.sessionsEmptyMessage)
                ) {
                    Button { window.focusQuickConnect() } label: {
                        Label { Text(verbatim: l(.sessionsQuickConnect)) } icon: { Image(systemName: "magnifyingglass") }
                    }
                    .buttonStyle(.prismPrimary)
                    Button { window.selection = .allHosts } label: { Text(verbatim: l(.sessionsBrowseHosts)) }
                        .buttonStyle(.prismSecondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if live > 0 {
                        GroupLabel(l(.sessionsLiveCount, live))
                    }
                    LiveSessionGrid(window: window, handles: handles)
                }
            }
        }
        .toolbar {
            ToolbarSpacer(.flexible)
            ToolbarItem(placement: .automatic) {
                ToolbarGroup {
                    ToolbarTextButton(l(.toolbarNewHost), systemImage: "plus") {
                        window.newHost()
                    }
                    .help(Text(verbatim: l(.toolbarNewHostHelp)))
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }
}

/// Session cards with a picture of their output; a click shows the session in this window.
struct LiveSessionGrid: View {
    let window: WindowModel
    let handles: [SessionHandle]
    @Environment(\.localizer) private var l

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 16)], spacing: 16) {
                ForEach(handles) { handle in
                    card(handle, now: context.date)
                }
            }
        }
    }

    private func card(_ handle: SessionHandle, now: Date) -> some View {
        let summary = SessionPresentation.summary(handle, library: window.environment.library)
        let status = SessionStatusText(handle.session.state, localizer: l, now: now)
        return LiveSessionCard(
            host: summary,
            subtitle: SessionPresentation.subtitle(handle, summary: summary, now: now, localizer: l),
            status: status.status,
            statusText: status.text,
            thumbnail: SessionPresentation.thumbnail(handle)
        ) {
            window.show(handle.id)
        }
        .contextMenu {
            Button { window.show(handle.id) } label: { Text(verbatim: l(.sessionsShow)) }
            Divider()
            Button(role: .destructive) { window.requestClose(handle.id) } label: { Text(verbatim: l(.sessionsClose)) }
        }
        .accessibilityAction(named: Text(verbatim: l(.sessionsClose))) { window.requestClose(handle.id) }
    }
}
