import SwiftUI
import TermosDesign
import TermosSession
import TermosSFTP
import TermosStore

struct MainWindow: View {
    @State private var model: WindowModel
    @SceneStorage("termos.window.selection") private var storedSelection: Data?
    @State private var didApplyLaunchScreen = false
    @State private var libraryWidth: CGFloat = 0
    @State private var isFullScreen = false
    @State private var hostWindow = HostWindow()
    @State private var windowButtons = WindowButtonsVisibility()
    @State private var buttonsBox: WindowButtonsBox
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.localizer) private var l
    @Environment(\.openSettings) private var openSettings
    @Environment(\.controlActiveState) private var controlActiveState

    init(environment: AppEnvironment) {
        self.init(model: WindowModel(environment: environment))
    }

    init(model: WindowModel, buttonsBox: WindowButtonsBox = WindowButtonsBox()) {
        _model = State(initialValue: model)
        _buttonsBox = State(initialValue: buttonsBox)
    }

    private var environment: AppEnvironment { model.environment }

    var body: some View {
        if environment.recordStatus.isUnavailable {
            StoreUnavailableView(model: StoreUnavailableModel(status: environment.recordStatus))
                .frame(minWidth: 900, minHeight: 600)
                .background(LaunchWindowSize(size: environment.launch.windowSize))
        } else {
            window
        }
    }

    private var window: some View {
        library
        .overlay {
            if showsTransferQuestions {
                TransferAttentionOverlay(center: environment.transfers, shownPrompt: tabPrompt)
            }
        }
        .overlay {
            if environment.quit.askingWindow == model.id {
                ZStack {
                    Scrim()
                    QuitCard(environment: environment)
                }
            }
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .host(let editor): HostEditorSheet(editor: editor, window: model)
            case .folder(let editor): FolderEditorSheet(editor: editor, window: model)
            case .key(let editor): KeyEditorSheet(editor: editor, onDone: { _ in model.sheet = nil })
            }
        }
        .deletionConfirmation(model: model)
        .failureAlert(Binding(get: { model.actions.failure }, set: { model.actions.failure = $0 }), localizer: l)
        .tabCloseConfirmation(model: model)
        .focusedSceneValue(\.windowActions, WindowActions(model: model))
        .frame(minWidth: 900, minHeight: 600)
        .background(LaunchWindowSize(size: environment.launch.windowSize))
        .background(HostWindowReader(host: hostWindow))
        .background(WindowButtonsReader(visibility: windowButtons))
        .onChange(of: windowButtonsLayout, initial: true) { _, layout in
            windowButtons.update(shown: layout.shown, placement: layout.placement, animated: true)
        }
        .onChange(of: isFullScreen) { _, _ in buttonsBox.send(.reset) }
        .onAppear {
            buttonsBox.pointerInBox = { [hostWindow, windowButtons] in
                guard let window = hostWindow.window else { return false }
                let point = window.mouseLocationOutsideOfEventStream
                let frame = WindowButtonsBoxView.frame(for: windowButtons.groupSize)
                return frame.contains(CGPoint(x: point.x, y: window.frame.height - point.y))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { notification in
            if notification.object as? NSWindow === hostWindow.window { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
            if notification.object as? NSWindow === hostWindow.window { isFullScreen = false }
        }
        .onChange(of: environment.hostEdits.host, initial: true) { _, _ in
            if model.takeHostEditRequest() { hostWindow.window?.makeKeyAndOrderFront(nil) }
        }
        .onChange(of: controlActiveState, initial: true) { _, state in
            if state == .key { environment.quit.lastKeyWindow = model.id }
        }
        .onAppear { environment.sessions.registerWindow(model.id) }
        .onDisappear {
            environment.sessions.unregisterWindow(model.id)
            environment.aiAccess.sessions.windowClosed(model.id, heir: environment.sessions.windowIDs.last)
        }
        .onChange(of: environment.sessions.handles.map(\.id)) { _, _ in model.validateTabs() }
        .onChange(of: environment.aiAccess.sessions.sessions.map(\.id)) { _, _ in model.validateTabs() }
        .task { await applyLaunchScreen() }
    }

    /// The connection of the shown tab while it asks the user something.
    private var tabPrompt: SessionPrompt? {
        guard model.showsTerminal, let handle = model.activeHandle else { return nil }
        return handle.session.prompt
    }

    /// Transfer questions belong to no window; the one that was key last asks them.
    private var showsTransferQuestions: Bool {
        guard !environment.transfers.attention.isEmpty else { return false }
        let windows = environment.sessions.windowIDs
        guard let last = environment.quit.lastKeyWindow, windows.contains(last) else { return windows.first == model.id || windows.isEmpty }
        return last == model.id
    }

    /// Shown with the sidebar or the box over the rail logo. The rail keeps the buttons in the
    /// box even while hidden, so they never show in the AppKit place over the rail.
    private var windowButtonsLayout: WindowButtonsLayout {
        let showsBox = !model.showsSidebar && buttonsBox.isShown && !isFullScreen
        let placement = model.showsSidebar ? nil : WindowButtonsBoxView.frame(for: windowButtons.groupSize)
        return WindowButtonsLayout(shown: model.showsSidebar || showsBox, placement: placement)
    }

    /// The width the sidebar or the rail takes from the left of the window, with its gap.
    private var sidebarFootprint: CGFloat {
        (model.showsSidebar ? SidebarPanel.width : SidebarRail.width) + PrismWindowLayout.gap
    }

    private var library: some View {
        let showsEditor = !model.showsTerminal && (model.forwardEditor != nil || model.routeEditor != nil)
        let placement = EditorPlacement.of(windowWidth: libraryWidth, sidebarWidth: sidebarFootprint + PrismWindowLayout.gap)
        let isCovered = showsEditor && placement == .over
        return ZStack(alignment: .topLeading) {
            DetailView(model: model)
                .ignoresSafeArea(.container, edges: isFullScreen ? [] : .top)
                .safeAreaPadding(.leading, sidebarFootprint)
                .safeAreaPadding(.trailing, showsEditor && placement == .beside ? EditorPlacement.panelWidth + EditorPlacement.inset : 0)
                .accessibilityHidden(isCovered)
            if isCovered {
                Rectangle()
                    .fill(PrismColorToken.scrim)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
            if showsEditor {
                editorPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            Group {
                if model.showsSidebar {
                    SidebarPanel(model: model, preservesTopSafeArea: isFullScreen)
                } else {
                    SidebarRail(model: model, isFullScreen: isFullScreen, buttonsBox: buttonsBox)
                }
            }
            .transition(.opacity)
            if !model.showsSidebar && buttonsBox.isShown && !isFullScreen {
                let frame = WindowButtonsBoxView.frame(for: windowButtons.groupSize)
                WindowButtonsBoxView(box: buttonsBox, size: frame.size)
                    .padding(.leading, frame.minX)
                    .padding(.top, frame.minY)
                    .ignoresSafeArea(.container, edges: .top)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
            }
        }
        .animation(.easeOut(duration: WindowButtonsVisibility.fadeDuration), value: buttonsBox.isShown)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { libraryWidth = $0 }
        .animation(.smooth(duration: 0.2), value: showsEditor)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: model.showsSidebar)
        // The toolbar has no items; it gives the title bar the height of a unified toolbar,
        // which centers the window buttons on the sidebar header row.
        .toolbar { ToolbarSpacer(.flexible) }
        .navigationTitle(Text(verbatim: title))
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .windowToolbarFullScreenVisibility(.visible)
        .onAppear(perform: restoreSelection)
        .onChange(of: model.selection) { _, selection in
            storedSelection = try? JSONEncoder().encode(selection)
            if selection != .forwards { model.forwardEditor = nil }
            if selection != .routes { model.routeEditor = nil }
        }
        .onChange(of: environment.library.hostFolders) { _, _ in model.validateSelection() }
    }

    private var editorPanel: some View {
        EditorPanel {
            if let editor = model.forwardEditor {
                ForwardEditorView(editor: editor, window: model)
            } else if let editor = model.routeEditor {
                RouteEditorView(editor: editor, window: model)
            }
        }
    }

    private var title: String {
        if model.showsTerminal { return l(.sidebarSessions) }
        return switch model.selection {
        case .home: l(.sidebarHome)
        case .sessions: l(.sidebarSessions)
        case .forwards: l(.sidebarForwards)
        case .routes: l(.sidebarRoutes)
        case .transfers: l(.sidebarTransfers)
        case .aiAccess: l(.sidebarAgents)
        case .allHosts: l(.sidebarAllHosts)
        case .folder(let id): environment.library.folder(id)?.name ?? l(.sidebarAllHosts)
        }
    }

    private func restoreSelection() {
        guard environment.launch.screen == nil, let storedSelection,
              let selection = try? JSONDecoder().decode(SidebarItem.self, from: storedSelection) else { return }
        model.selection = selection
    }

    /// Opens the screen named by `--termos-screen` once the store has loaded.
    private func applyLaunchScreen() async {
        guard !didApplyLaunchScreen else { return }
        didApplyLaunchScreen = true
        await environment.start()
        if !environment.openedLaunchHosts {
            environment.openedLaunchHosts = true
            if environment.launch.hidesSidebar { model.showsSidebar = false }
            for label in environment.launch.openHosts {
                if let host = environment.library.hosts.first(where: { $0.label == label }) {
                    model.openSession(.host(host.id)).showsFiles = environment.launch.showsFiles
                }
            }
            for transfer in environment.launch.transfers {
                guard let host = environment.library.hosts.first(where: { $0.label == transfer.host }) else { continue }
                if transfer.isUpload {
                    environment.transfers.upload([URL(fileURLWithPath: transfer.source)], to: SFTPPath(transfer.destination), on: .host(host.id))
                } else {
                    let isDirectory = transfer.source.hasSuffix("/") && transfer.source.count > 1
                    let path = SFTPPath(isDirectory ? String(transfer.source.dropLast()) : transfer.source)
                    environment.transfers.download(
                        [RemoteSource(path: path, isDirectory: isDirectory)],
                        from: .host(host.id), to: URL(fileURLWithPath: transfer.destination, isDirectory: true))
                }
            }
        }
        guard let screen = environment.launch.screen else { return }
        let library = environment.library
        let sample = library.hosts.first { $0.label == "api-eu-1" } ?? library.hosts.first
        switch screen {
        case .home: model.selection = .home
        case .allHosts: model.selection = .allHosts
        case .folder: model.selection = library.hostFolders.first.map { .folder($0.id) } ?? .allHosts
        case .sessions: model.selection = .sessions
        case .forwards: model.selection = .forwards
        case .transfers: model.selection = .transfers
        case .aiAccess: model.selection = .aiAccess
        case .hostEditor, .hostEditorLogin, .hostEditorAppearance, .hostEditorTerminal, .hostEditorAI, .hostEditorAdvanced:
            model.selection = library.hostFolders.first.map { .folder($0.id) } ?? .home
            if let sample { model.editHost(sample.id) }
            if case .host(let editor) = model.sheet, let tab = screen.hostEditorTab { editor.tab = tab }
        case .newHost: model.newHost()
        case .folderEditor:
            if let folder = library.hostFolders.first { model.editFolder(folder.id) } else { model.newFolder() }
        case .keyEditor:
            if let key = library.keys.first {
                model.sheet = .key(KeyEditorModel(editing: key, environment: environment))
            } else {
                model.newKey()
            }
        case .forwardEditor:
            model.selection = .forwards
            if let forward = library.forwards.first { model.editForward(forward.id) } else { model.newForward() }
        case .routes: model.selection = .routes
        case .routeEditor:
            model.selection = .routes
            if let route = library.routes.first { model.editRoute(route.id) } else { model.newRoute() }
        case .quickConnect:
            model.selection = .home
            model.quickConnect.text = environment.launch.quickConnectText ?? "deploy@10.0.4"
            model.focusQuickConnect()
        case .deleteHost:
            if let sample { model.pendingDeletion = .host(sample) }
        case .settingsGeneral, .settingsTerminal, .settingsForwarding, .settingsAI, .settingsSecurity, .settingsBackup, .settingsAbout:
            if let pane = screen.settingsPane {
                environment.settingsNavigation.open(pane) { openSettings() }
            }
        }
    }
}

struct DetailView: View {
    @Bindable var model: WindowModel

    var body: some View {
        if model.showsTerminal {
            TerminalScreen(window: model)
        } else {
            library
        }
    }

    @ViewBuilder private var library: some View {
        switch model.selection {
        case .home: HomeView(window: model)
        case .sessions: SessionsView(window: model)
        case .forwards: ForwardsView(window: model)
        case .routes: RoutesView(window: model)
        case .transfers: TransfersView(window: model)
        case .aiAccess: AgentsScreen(window: model)
        case .allHosts: HostsView(window: model, folder: nil)
        case .folder(let id):
            // A folder screen is lit by the folder color, which tells one folder from another.
            HostsView(window: model, folder: id)
                .environment(\.backdropKeepsColors, true)
                .id(id)
        }
    }
}

extension View {
    /// Asks before a tab with a live session closes.
    func tabCloseConfirmation(model: WindowModel) -> some View {
        modifier(TabCloseConfirmation(model: model))
    }

    /// Asks before a host, folder, forward, route or key is deleted.
    func deletionConfirmation(model: WindowModel) -> some View {
        modifier(DeletionConfirmation(model: model))
    }
}

private struct TabCloseConfirmation: ViewModifier {
    @Bindable var model: WindowModel
    @Environment(\.localizer) private var l

    func body(content: Content) -> some View {
        let name = model.pendingTabClose.flatMap { model.environment.sessions.handle($0) }
            .map { SessionPresentation.summary($0, library: model.environment.library).name } ?? ""
        content
            .prismConfirmation(
                isPresented: Binding(get: { model.pendingTabClose != nil }, set: { if !$0 { model.pendingTabClose = nil } }),
                title: l(.tabCloseConfirmTitle, name),
                message: l(.tabCloseConfirmMessage),
                actions: [.init(l(.commonClose), role: .destructive) { model.confirmTabClose() }],
                cancelTitle: l(.commonCancel)
            ) { model.pendingTabClose = nil }
            .prismConfirmation(
                isPresented: Binding(get: { model.pendingWatchClose != nil }, set: { if !$0 { model.pendingWatchClose = nil } }),
                title: l(.agentCloseTitle, watchName),
                message: l(.agentCloseMessage),
                actions: [
                    .init(l(.aiCloseKeep), role: .primary) { if let id = model.pendingWatchClose { model.closeWatch(id, endingSession: false) } },
                    .init(l(.aiCloseDisconnect), role: .destructive) { if let id = model.pendingWatchClose { model.closeWatch(id, endingSession: true) } },
                ],
                cancelTitle: l(.commonCancel)
            ) { model.pendingWatchClose = nil }
    }

    private var watchName: String {
        guard let id = model.pendingWatchClose, let watch = model.environment.aiAccess.sessions.session(id) else { return "" }
        return AIPresentation.summary(watch, library: model.environment.library).name
    }
}

private struct DeletionConfirmation: ViewModifier {
    @Bindable var model: WindowModel
    @Environment(\.localizer) private var l

    func body(content: Content) -> some View {
        content.prismConfirmation(
            isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } }),
            title: title,
            message: message,
            details: details,
            actions: [.init(l(.commonDelete), role: .destructive) { model.confirmDeletion() }],
            cancelTitle: l(.commonCancel)
        ) { model.pendingDeletion = nil }
    }

    private var details: [String] {
        guard case .key(let key) = model.pendingDeletion else { return [] }
        return model.environment.library.hosts(using: key.id).map(\.label)
    }

    private var title: String {
        switch model.pendingDeletion {
        case .host(let host): l(.deleteHostTitle, host.label)
        case .folder(let folder): l(.deleteFolderTitle, folder.name)
        case .forward(let forward): l(.deleteForwardTitle, forward.name)
        case .route(let route): l(.deleteRouteTitle, RoutePresentation.title(route))
        case .key(let key): l(.deleteKeyTitle, key.name)
        case nil: ""
        }
    }

    private var message: String {
        let library = model.environment.library
        switch model.pendingDeletion {
        case .host(let host):
            let forwards = library.forwards.filter { $0.hostID == host.id }.count
            let routes = library.routes(through: host.id).count
            let message = forwards == 0 ? l(.deleteHostMessage) : l(.deleteHostMessageForwards, forwards)
            return routes == 0 ? message : message + " " + l(.deleteHostRoutes, routes)
        case .folder(let folder):
            let members = folder.kind == .hosts
                ? library.hosts.filter { $0.folderID == folder.id }.count
                : library.forwards.filter { $0.folderID == folder.id }.count
            if members == 0 { return l(.deleteFolderMessageEmpty) }
            return folder.kind == .hosts ? l(.deleteFolderMessageHosts, members) : l(.deleteFolderMessageForwards, members)
        case .forward:
            return l(.deleteForwardMessage)
        case .route:
            return l(.deleteRouteMessage)
        case .key(let key):
            let hosts = library.hosts(using: key.id)
            if hosts.isEmpty { return l(.deleteKeyMessage) }
            return l(.deleteKeyMessageHosts, hosts.count)
        case nil:
            return ""
        }
    }
}

private struct WindowButtonsLayout: Equatable {
    var shown: Bool
    var placement: CGRect?
}
