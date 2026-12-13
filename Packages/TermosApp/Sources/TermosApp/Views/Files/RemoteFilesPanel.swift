import AppKit
import SwiftUI
import TermosDesign
import TermosSession
import TermosSFTP

/// The file browser beside the terminal of a tab.
struct RemoteFilesPanel: View {
    static let width: CGFloat = 470
    @Bindable var handle: SessionHandle
    @Bindable var model: RemoteBrowserModel
    let summary: HostSummary
    let center: TransferCenter
    @Environment(\.localizer) private var l
    @State private var pathText = ""
    @State private var editingPath = false
    @State private var naming: Naming?
    @State private var nameText = ""
    @FocusState private var pathFocused: Bool

    enum Naming: Identifiable {
        case newFolder
        case rename(RemoteEntry)

        var id: String {
            switch self {
            case .newFolder: "new"
            case .rename(let entry): "rename:" + entry.path.string
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            toolbar
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            ZStack {
                RemoteFileTable(model: model, text: tableText, locale: l.locale, actions: tableActions)
                    .opacity(model.path == nil ? 0 : 1)
                stateOverlay
            }
            .frame(maxHeight: .infinity)
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            footer
        }
        .frame(width: Self.width)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous), level: .strong, shadow: .float)
        // Runs again when the tab's connection goes live, so a panel opened while the tab
        // still connected, or one whose first open failed, loads then.
        .task(id: handle.session.state == .connected) { await model.open(at: handle.terminal.currentDirectory) }
        .onChange(of: model.path, initial: true) { _, path in if !editingPath { pathText = path?.string ?? "" } }
        .onChange(of: center.settledCount) { _, _ in if let item = center.lastSettled { model.transferSettled(item) } }
        .alert(namingTitle, isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField(l(.filesNamePlaceholder), text: $nameText)
            Button(l(.commonCancel), role: .cancel) { naming = nil }
            Button(namingConfirm) { commitNaming() }
        }
        .alert(deleteTitle, isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } })) {
            Button(l(.commonCancel), role: .cancel) { model.pendingDeletion = nil }
            Button(l(.filesDelete), role: .destructive) { Task { await model.confirmDeletion() } }
        } message: {
            Text(verbatim: l(.filesDeleteMessage))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: l(.filesTitle)))
    }

    private var header: some View {
        HStack(spacing: 10) {
            HostTile(symbol: summary.symbol, color: summary.color, size: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: l(.filesTitle))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: summary.name)
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .lineLimit(1)
            }
            Spacer()
            PrismIconButton(systemImage: "xmark", accessibilityLabel: l(.commonClose), style: .toolbar, diameter: 24) {
                handle.showsFiles = false
            }
            .help(Text(verbatim: l(.commonClose)))
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var toolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                PrismIconButton(systemImage: "chevron.left", accessibilityLabel: l(.filesBack), style: .toolbar, diameter: 26) {
                    Task { await model.goBack() }
                }
                .disabled(!model.canGoBack)
                .help(Text(verbatim: l(.filesBack)))
                PrismIconButton(systemImage: "arrow.up", accessibilityLabel: l(.filesUp), style: .toolbar, diameter: 26) {
                    Task { await model.goUp() }
                }
                .disabled(!model.canGoUp)
                .help(Text(verbatim: l(.filesUp)))
                TextField(l(.filesPathPlaceholder), text: $pathText)
                    .textFieldStyle(.plain)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                        shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                    }
                    .focused($pathFocused)
                    .onChange(of: pathFocused) { _, focused in
                        editingPath = focused
                        if !focused { pathText = model.path?.string ?? "" }
                    }
                    .onSubmit {
                        let typed = pathText
                        pathFocused = false
                        Task { await model.go(to: typed) }
                    }
                    .accessibilityLabel(Text(verbatim: l(.filesPathPlaceholder)))
                PrismIconButton(systemImage: "arrow.clockwise", accessibilityLabel: l(.filesRefresh), style: .toolbar, diameter: 26) {
                    Task { await model.refresh() }
                }
                .help(Text(verbatim: l(.filesRefresh)))
            }
            HStack(spacing: 6) {
                Button { uploadWithPanel() } label: {
                    Label { Text(verbatim: l(.filesUpload)) } icon: { Image(systemName: "arrow.up.doc") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .disabled(model.path == nil)
                Button { downloadWithPanel(model.selectedEntries) } label: {
                    Label { Text(verbatim: l(.filesDownload)) } icon: { Image(systemName: "arrow.down.doc") }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .disabled(model.selectedEntries.isEmpty)
                Spacer()
                if let directory = handle.terminal.currentDirectory {
                    PrismIconButton(systemImage: "apple.terminal", accessibilityLabel: l(.filesTerminalDirectory), style: .toolbar, diameter: 26) {
                        Task { await model.navigate(to: SFTPPath(directory)) }
                    }
                    .help(Text(verbatim: l(.filesTerminalDirectoryHelp, directory)))
                }
                PrismIconButton(systemImage: "folder.badge.plus", accessibilityLabel: l(.filesNewFolder), style: .toolbar, diameter: 26) {
                    startNaming(.newFolder)
                }
                .disabled(model.path == nil)
                .help(Text(verbatim: l(.filesNewFolder)))
                PrismIconButton(systemImage: model.showsHidden ? "eye" : "eye.slash", accessibilityLabel: l(.filesShowHidden), style: .toolbar, diameter: 26) {
                    model.showsHidden.toggle()
                }
                .help(Text(verbatim: model.showsHidden ? l(.filesHideHidden) : l(.filesShowHidden)))
            }
        }
    }

    @ViewBuilder private var stateOverlay: some View {
        switch model.files.state {
        case .waitingForUser where handle.session.prompt != nil:
            PanelEmptyState(systemImage: "terminal", title: l(.filesWaitingTitle), message: l(.filesWaitingMessage))
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
        case .waitingForUser(let prompt):
            ScrollView {
                SessionPromptCard(prompt: prompt, host: summary, secretRejected: false) { model.files.answer($0, to: prompt) }
                    .scaleEffect(0.95)
                    .padding(.vertical, 12)
            }
        case .connecting where model.path == nil:
            ProgressView().controlSize(.small)
        default:
            if model.path == nil, model.isLoading {
                ProgressView().controlSize(.small)
            }
        }
        if let failure = model.failure {
            VStack {
                Banner(.error, title: failureText(failure), actionTitle: model.path == nil ? l(.transferRetry) : nil, action: model.path == nil ? {
                    model.failure = nil
                    Task { await model.open(at: handle.terminal.currentDirectory) }
                } : nil, dismissLabel: l(.securityDismiss)) {
                    model.failure = nil
                }
                Spacer()
            }
            .padding(10)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(verbatim: footerText)
                .font(PrismTextStyle.caption.font)
                .foregroundStyle(PrismColorToken.inkTertiary)
                .lineLimit(1)
            Spacer()
            if model.isLoading, model.path != nil {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
    }

    private var footerText: String {
        let count = l(.filesItemsCount, model.visible.count)
        let selected = model.selection.count
        return selected > 0 ? count + " \u{00B7} " + l(.filesSelectedCount, selected) : count
    }

    private var tableText: RemoteFileTableText {
        RemoteFileTableText(
            name: l(.filesColumnName), size: l(.filesColumnSize), modified: l(.filesColumnModified),
            permissions: l(.filesColumnPermissions), open: l(.filesOpen), rename: l(.filesRename), delete: l(.filesDelete),
            download: l(.filesDownloadEllipsis), copyPath: l(.filesCopyPath), newFolder: l(.filesNewFolder),
            refresh: l(.filesRefresh), linkTo: l(.filesSymlink))
    }

    private var tableActions: RemoteFileTableActions {
        RemoteFileTableActions(
            open: { entry in Task { await model.open(entry) } },
            rename: { entry in startNaming(.rename(entry)) },
            delete: { entries in model.pendingDeletion = entries },
            download: { entries in downloadWithPanel(entries) },
            newFolder: { startNaming(.newFolder) },
            refresh: { Task { await model.refresh() } },
            goUp: { Task { await model.goUp() } },
            drop: { urls, folder in model.upload(urls, into: folder) })
    }

    private func failureText(_ failure: RemoteBrowserModel.Failure) -> String {
        switch failure {
        case .transfer(let failure): l.message(for: failure)
        case .sftp(let error): l.message(for: error)
        }
    }

    private var namingTitle: String {
        switch naming {
        case .rename(let entry): l(.filesRenameTitle, entry.name)
        default: l(.filesNewFolder)
        }
    }

    private var namingConfirm: String {
        switch naming {
        case .rename: l(.filesRename)
        default: l(.filesCreate)
        }
    }

    private var deleteTitle: String {
        guard let entries = model.pendingDeletion else { return "" }
        if entries.count == 1, let entry = entries.first { return l(.filesDeleteOne, entry.name) }
        return l(.filesDeleteMany, entries.count)
    }

    private func startNaming(_ value: Naming) {
        switch value {
        case .newFolder: nameText = ""
        case .rename(let entry): nameText = entry.name
        }
        naming = value
    }

    private func commitNaming() {
        let value = naming
        let name = nameText
        naming = nil
        Task {
            switch value {
            case .newFolder: _ = await model.makeFolder(named: name)
            case .rename(let entry): _ = await model.rename(entry, to: name)
            case nil: break
            }
        }
    }

    private func uploadWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = l(.filesUpload)
        panel.message = l(.filesUploadMessage, model.path?.string ?? "", summary.name)
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in model.upload(urls) }
        }
    }

    /// The panel that saves one remote file. The panel hides a known extension by default,
    /// which reads as a name without one; the user should see and edit the whole name.
    static func savePanel(name: String, prompt: String) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.isExtensionHidden = false
        panel.canSelectHiddenExtension = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel
    }

    private func downloadWithPanel(_ entries: [RemoteEntry]) {
        guard !entries.isEmpty else { return }
        if entries.count == 1, let entry = entries.first, entry.kind == .file {
            let panel = Self.savePanel(name: entry.name, prompt: l(.filesDownload))
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in _ = model.download(entry, toFile: url, keepingExisting: false) }
            }
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = l(.filesDownloadHere)
        panel.message = l(.filesDownloadMessage, entries.count)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in model.download(entries, to: url) }
        }
    }
}
