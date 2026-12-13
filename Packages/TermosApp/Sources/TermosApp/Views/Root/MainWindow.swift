import SwiftUI
import TermosDesign
import TermosStore

struct MainWindow: View {
    @State private var model: WindowModel
    @SceneStorage("termos.window.selection") private var storedSelection: Data?
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var didApplyLaunchScreen = false
    @Environment(\.localizer) private var l
    @Environment(\.openSettings) private var openSettings

    init(environment: AppEnvironment) {
        _model = State(initialValue: WindowModel(environment: environment))
    }

    private var environment: AppEnvironment { model.environment }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(model: model)
        } detail: {
            DetailView(model: model)
        }
        .navigationTitle(Text(verbatim: title))
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .inspector(isPresented: Binding(
            get: { model.forwardEditor != nil },
            set: { if !$0 { model.forwardEditor = nil } }
        )) {
            if let editor = model.forwardEditor {
                ForwardEditorView(editor: editor, window: model)
                    .inspectorColumnWidth(min: 360, ideal: 400, max: 480)
            }
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .host(let editor): HostEditorSheet(editor: editor, window: model)
            case .folder(let editor): FolderEditorSheet(editor: editor, window: model)
            case .identity(let editor): IdentityEditorSheet(editor: editor, onDone: { _ in model.sheet = nil })
            }
        }
        .deletionConfirmation(model: model)
        .failureAlert(Binding(get: { model.actions.failure }, set: { model.actions.failure = $0 }), localizer: l)
        .focusedSceneValue(\.windowActions, WindowActions(model: model))
        .frame(minWidth: 900, minHeight: 600)
        .background(LaunchWindowSize(size: environment.launch.windowSize))
        .onAppear(perform: restoreSelection)
        .onChange(of: model.selection) { _, selection in
            storedSelection = try? JSONEncoder().encode(selection)
            if selection != .forwards { model.forwardEditor = nil }
        }
        .onChange(of: environment.library.hostFolders) { _, _ in model.validateSelection() }
        .task { await applyLaunchScreen() }
    }

    private var title: String {
        switch model.selection {
        case .home: l(.sidebarHome)
        case .sessions: l(.sidebarSessions)
        case .forwards: l(.sidebarForwards)
        case .transfers: l(.sidebarTransfers)
        case .aiAccess: l(.sidebarAIAccess)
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
        guard !didApplyLaunchScreen, let screen = environment.launch.screen else { return }
        didApplyLaunchScreen = true
        await environment.start()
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
        case .hostEditor:
            model.selection = library.hostFolders.first.map { .folder($0.id) } ?? .home
            if let sample { model.editHost(sample.id) }
        case .newHost: model.newHost()
        case .folderEditor:
            if let folder = library.hostFolders.first { model.editFolder(folder.id) } else { model.newFolder() }
        case .identityEditor:
            if let identity = library.identities.first {
                model.sheet = .identity(IdentityEditorModel(editing: identity, environment: environment))
            } else {
                model.newIdentity()
            }
        case .forwardEditor:
            model.selection = .forwards
            if let forward = library.forwards.first { model.editForward(forward.id) } else { model.newForward() }
        case .quickConnect:
            model.selection = .home
            model.quickConnect.text = environment.launch.quickConnectText ?? "deploy@10.0.4"
            model.focusQuickConnect()
        case .deleteHost:
            if let sample { model.pendingDeletion = .host(sample) }
        case .settingsGeneral, .settingsTerminal, .settingsForwarding, .settingsAI, .settingsSecurity, .settingsAbout:
            openSettings()
        }
    }
}

struct DetailView: View {
    @Bindable var model: WindowModel

    var body: some View {
        switch model.selection {
        case .home: HomeView(window: model)
        case .sessions: SessionsView(window: model)
        case .forwards: ForwardsView(window: model)
        case .transfers: TransfersView(window: model)
        case .aiAccess: AIAccessView(window: model)
        case .allHosts: HostsView(window: model, folder: nil)
        case .folder(let id): HostsView(window: model, folder: id).id(id)
        }
    }
}

extension View {
    /// Asks before a host, folder, forward or identity is deleted.
    func deletionConfirmation(model: WindowModel) -> some View {
        modifier(DeletionConfirmation(model: model))
    }
}

private struct DeletionConfirmation: ViewModifier {
    @Bindable var model: WindowModel
    @Environment(\.localizer) private var l

    func body(content: Content) -> some View {
        content.alert(
            Text(verbatim: title),
            isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } })
        ) {
            Button(role: .destructive) {
                Task { await model.confirmDeletion() }
            } label: { Text(verbatim: l(.commonDelete)) }
            Button(role: .cancel) { model.pendingDeletion = nil } label: { Text(verbatim: l(.commonCancel)) }
        } message: {
            Text(verbatim: message)
        }
    }

    private var title: String {
        switch model.pendingDeletion {
        case .host(let host): l(.deleteHostTitle, host.label)
        case .folder(let folder): l(.deleteFolderTitle, folder.name)
        case .forward(let forward): l(.deleteForwardTitle, forward.name)
        case .identity(let identity): l(.deleteIdentityTitle, identity.name)
        case nil: ""
        }
    }

    private var message: String {
        let library = model.environment.library
        switch model.pendingDeletion {
        case .host(let host):
            let forwards = library.forwards.filter { $0.hostID == host.id }.count
            return forwards == 0 ? l(.deleteHostMessage) : l(.deleteHostMessageForwards, forwards)
        case .folder(let folder):
            let members = folder.kind == .hosts
                ? library.hosts.filter { $0.folderID == folder.id }.count
                : library.forwards.filter { $0.folderID == folder.id }.count
            if members == 0 { return l(.deleteFolderMessageEmpty) }
            return folder.kind == .hosts ? l(.deleteFolderMessageHosts, members) : l(.deleteFolderMessageForwards, members)
        case .forward:
            return l(.deleteForwardMessage)
        case .identity(let identity):
            let hosts = library.hosts(using: identity.id)
            if hosts.isEmpty { return l(.deleteIdentityMessage) }
            let names = hosts.map(\.label).formatted(.list(type: .and).locale(l.locale))
            return l(.deleteIdentityMessageHosts, hosts.count) + "\n" + names
        case nil:
            return ""
        }
    }
}
