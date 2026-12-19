import AppKit
import SwiftUI
import TermosBackup
import TermosDesign
import UniformTypeIdentifiers

struct BackupSettingsPane: View {
    let environment: AppEnvironment
    @State private var flow: BackupFlow
    @State private var host = HostWindow()
    @State private var confirmsReplacement = false
    @Environment(\.localizer) private var l
    @FocusState private var passwordFocused: Bool
    @FocusState private var confirmationFocused: Bool

    private enum PasswordField: Hashable { case password, confirmation }

    init(operations: BackupOperations, environment: AppEnvironment) {
        self.environment = environment
        _flow = State(initialValue: BackupFlow(
            operations: operations, settings: environment.settings, authenticator: environment.authenticator
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.backupTitle))
                .padding(.horizontal, 32)
                .padding(.top, 20)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.bottom, 14)
            }
            .defaultScrollAnchor(.top)
            .id(flow.stage)
            if let failure = flow.failure {
                Banner(.error, title: l(.errorTitle), message: failure.text(l))
                    .padding(.horizontal, PrismSpacing.s32)
                    .padding(.bottom, PrismSpacing.s12)
            }
            if flow.stage != .idle && flow.stage != .openPanel {
                PrismHairline()
                HStack(spacing: 10) {
                    Spacer()
                    footer
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(HostWindowReader(host: host))
        .onChange(of: flow.stage) { _, stage in
            switch stage {
            case .openPanel: chooseFile()
            case .savePanel: saveFile()
            default:
                passwordFocused = false
                confirmationFocused = false
            }
        }
        .onDisappear { flow.close() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let window = notification.object as? NSWindow, window === host.window { flow.close() }
        }
        .prismConfirmation(
            isPresented: $confirmsReplacement,
            title: l(.backupReplaceConfirmTitle),
            message: l(.backupReplaceConfirmMessage),
            actions: [.init(l(.backupReplaceRestore), role: .destructive) { flow.apply() }],
            cancelTitle: l(.commonCancel)
        )
    }

    @ViewBuilder
    private var content: some View {
        switch flow.stage {
        case .idle, .openPanel:
            SettingsHero(
                systemImage: "externaldrive.badge.timemachine", colors: [.violet, .blue],
                title: l(.backupHeroTitle), message: l(.backupHeroMessage), figures: []
            )
            PrismGroup {
                SettingsRow(title: l(.backupExport), subtitle: l(.backupExportDescription), systemImage: "square.and.arrow.up") {
                    Button(l(.backupExport), action: flow.beginExport).buttonStyle(.prismSecondary)
                }
                SettingsRow(title: l(.backupImport), subtitle: l(.backupImportDescription), systemImage: "square.and.arrow.down") {
                    Button(l(.backupChooseFile), action: flow.beginImport).buttonStyle(.prismSecondary)
                }
            }
        case .exportForm:
            exportForm
        case .exporting, .savePanel, .saving:
            progress(l(flow.stage == .saving ? .backupSaving : .backupEncrypting))
        case .exported:
            SettingsHero(
                systemImage: "checkmark.shield", colors: [.green, .teal],
                title: l(.backupExportedTitle), message: l(.backupExported, flow.fileName ?? ""), figures: []
            )
        case .reading:
            progress(l(.backupReading))
        case .unlock:
            unlockForm
        case .inspecting:
            progress(l(.backupInspecting))
        case .preview:
            if let preview = flow.preview { previewContent(preview) }
        case .applying:
            progress(l(.backupApplying))
        case .restored:
            if let result = flow.result { restoredContent(result) }
        }
    }

    private var exportForm: some View {
        @Bindable var flow = flow
        return VStack(alignment: .leading, spacing: 18) {
            SettingsHero(
                systemImage: "lock.shield", colors: [.violet, .blue],
                title: l(.backupExport), message: l(.backupPasswordLoss), figures: []
            )
            PrismGroup {
                passwordRow(.backupPassword, text: $flow.password, field: .password)
                passwordRow(.backupRepeatPassword, text: $flow.confirmation, field: .confirmation)
            }
            PrismGroup {
                SettingsRow(
                    title: l(.backupIncludeSecrets), subtitle: l(.backupWithoutSecrets), systemImage: "key"
                ) {
                    Toggle(l(.backupIncludeSecrets), isOn: $flow.includeSecrets)
                        .labelsHidden()
                        .toggleStyle(PrismSwitchToggleStyle())
                        .fixedSize()
                }
            }
        }
    }

    private var unlockForm: some View {
        @Bindable var flow = flow
        return VStack(alignment: .leading, spacing: 18) {
            SettingsHero(
                systemImage: "lock.open", colors: [.blue, .teal],
                title: l(.backupUnlock), message: flow.fileName ?? "", figures: []
            )
            PrismGroup { passwordRow(.backupPassword, text: $flow.password, field: .password) }
        }
    }

    private func passwordRow(_ label: L10n, text: Binding<String>, field: PasswordField) -> some View {
        SettingsRow(title: l(label), systemImage: "lock") {
            PrismTextField(
                nil, text: text, isSecure: true,
                focus: field == .password ? $passwordFocused : $confirmationFocused
            )
                .accessibilityLabel(Text(verbatim: l(label)))
                .frame(width: 252)
                .onSubmit {
                    if flow.stage == .unlock { flow.unlock() }
                    else if field == .password { confirmationFocused = true }
                    else { submitExport() }
                }
        }
    }

    private func previewContent(_ preview: BackupPreview) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .accessibilityHidden(true)
                Text(verbatim: flow.fileName ?? l(.backupPreview))
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
            }
            VStack(alignment: .leading, spacing: 8) {
                GroupLabel(l(.backupRestoreMode))
                PrismGroup {
                    modeRow(.addMissing, title: .backupAddMissing, message: .backupAddMissingDetail)
                    modeRow(.replaceMatching, title: .backupReplaceMatching, message: .backupReplaceMatchingDetail)
                }
            }
            if !preview.problems.isEmpty {
                let records = preview.newRecords + preview.existingRecords
                VStack(alignment: .leading, spacing: 6) {
                    GroupLabel(l(.backupProblemsCount, Int64(preview.problems.count)))
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(preview.problems.enumerated()), id: \.offset) { _, problem in
                            message(problem.text(l, records: records), icon: "exclamationmark.circle", color: .statusBadText)
                        }
                    }
                }
            }
            HStack(alignment: .top, spacing: 12) {
                recordList(
                    preview.newRecords, title: l(.backupNewCount, Int64(preview.newRecords.count)), icon: "plus.circle"
                )
                recordList(
                    preview.existingRecords, title: l(.backupExistingCount, Int64(preview.existingRecords.count)),
                    icon: flow.mode == .replaceMatching ? "arrow.trianglehead.clockwise" : "checkmark.circle"
                )
            }
            if !preview.recordsWithoutSecrets.isEmpty {
                recordList(preview.recordsWithoutSecrets, title: l(.backupMissingSecrets), icon: "key.slash")
            }
        }
    }

    private func modeRow(_ mode: BackupApplyMode, title: L10n, message: L10n) -> some View {
        let selected = flow.mode == mode
        return Button {
            flow.mode = mode
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? (mode == .replaceMatching ? PrismColorToken.statusBadText : .accent) : .inkTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: l(title))
                        .font(PrismTextStyle.body.font.weight(.semibold))
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: l(message))
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func recordList(_ records: [BackupRecord], title: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .accessibilityHidden(true)
                GroupLabel(title)
            }
            GlassCard(padding: 12) {
                if records.isEmpty {
                    PrismEmptyState(systemImage: icon, title: l(.backupEmptyList))
                } else {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(sortedRecords(records).enumerated()), id: \.offset) { _, record in
                            HStack(spacing: 8) {
                                if record.kind == .folder, let symbol = record.folderSymbol, FolderIcon.emoji(in: symbol) != nil {
                                    FolderBadge(symbol: .system(symbol), color: Presentation.defaultColor(for: record.id), size: 18)
                                } else {
                                    Image(systemName: record.kind.symbol)
                                        .foregroundStyle(PrismColorToken.inkTertiary)
                                        .frame(width: 18)
                                        .accessibilityHidden(true)
                                }
                                Text(verbatim: record.name.isEmpty ? l(record.kind.label) : record.name)
                                    .foregroundStyle(PrismColorToken.inkPrimary)
                                Spacer(minLength: 4)
                                Text(verbatim: l(record.kind.label))
                                    .font(PrismTextStyle.caption.font)
                                    .foregroundStyle(PrismColorToken.inkTertiary)
                            }
                            .font(PrismTextStyle.body.font)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func sortedRecords(_ records: [BackupRecord]) -> [BackupRecord] {
        records.sorted { left, right in
            if left.kind != right.kind { return left.kind.rawValue < right.kind.rawValue }
            let comparison = left.name.compare(right.name, options: [.caseInsensitive, .numeric], locale: l.locale)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            return left.id.uuidString < right.id.uuidString
        }
    }

    private func restoredContent(_ result: BackupApplyResult) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsHero(
                systemImage: "checkmark.shield", colors: [.green, .teal], title: l(.backupRestored),
                message: l(.backupRestoredCount, Int64(result.restored.count)), figures: []
            )
            if result.restored.contains(where: { $0.kind == .route }) {
                message(l(.backupRoutesOff), icon: "point.topleft.down.to.point.bottomright.curvepath", color: .inkSecondary)
            }
            if environment.library.loadFailed {
                message(l(.backupReloadFailed), icon: "exclamationmark.circle", color: .statusWarnText)
            }
            if !result.recordsWithoutSecrets.isEmpty {
                recordList(result.recordsWithoutSecrets, title: l(.backupMissingSecrets), icon: "key.slash")
            }
        }
    }

    private func progress(_ title: String) -> some View {
        GlassCard(padding: 20) {
            HStack(spacing: 14) {
                ProgressView().controlSize(.small)
                Text(verbatim: title).prismText(.sectionHead)
                Spacer()
            }
        }
    }

    private func message(_ text: String, icon: String, color: PrismColorToken) -> some View {
        GlassCard(padding: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
                Text(verbatim: text)
                    .font(PrismTextStyle.body.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch flow.stage {
        case .exported, .restored:
            Button(l(.commonDone), action: flow.close).buttonStyle(.prismPrimary)
        case .applying, .saving, .savePanel:
            EmptyView()
        default:
            Button(l(.commonCancel), action: flow.close).buttonStyle(.prismSecondary)
            if flow.stage == .exportForm {
                Button(l(.backupExport), action: submitExport)
                    .buttonStyle(.prismPrimary)
                    .disabled(!flow.canExport)
            } else if flow.stage == .unlock {
                Button(l(.backupPreview), action: flow.unlock)
                    .buttonStyle(.prismPrimary)
                    .disabled(!flow.canUnlock)
            } else if flow.stage == .preview {
                if flow.mode == .replaceMatching {
                    Button(l(.backupReplaceRestore)) { confirmsReplacement = true }
                        .buttonStyle(.prismDestructive)
                        .disabled(!flow.canApply)
                } else {
                    Button(l(.backupImport), action: flow.apply)
                        .buttonStyle(.prismPrimary)
                        .disabled(!flow.canApply)
                }
            }
        }
    }

    private func submitExport() { flow.export(authenticationReason: l(.backupAuthenticationReason)) }

    private func chooseFile() {
        guard host.window != nil else { flow.finishOpenPanel(nil); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = l(.backupChooseFile)
        panel.allowedContentTypes = [Self.fileType]
        host.present(panel) { response in flow.finishOpenPanel(response == .OK ? panel.url : nil) }
    }

    private func saveFile() {
        guard host.window != nil else { flow.finishSavePanel(nil); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.fileType]
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Termos-\(Self.dateStamp()).\(BackupService.fileExtension)"
        panel.prompt = l(.backupSave)
        host.present(panel) { response in flow.finishSavePanel(response == .OK ? panel.url : nil) }
    }

    private static var fileType: UTType { UTType(filenameExtension: BackupService.fileExtension, conformingTo: .data) ?? .data }

    private static func dateStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: .now)
    }
}
