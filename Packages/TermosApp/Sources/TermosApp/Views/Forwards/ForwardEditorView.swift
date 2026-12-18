import SwiftUI
import TermosDesign
import TermosSession
import TermosStore

struct ForwardEditorView: View {
    @Bindable var editor: ForwardEditorModel
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    private var library: Library { window.environment.library }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel(l(.forwardEditorKind)).padding(.bottom, 8)
                    ViewThatFits(in: .horizontal) {
                        kindControl(showsSymbols: true)
                        kindControl(showsSymbols: false)
                        PrismMenuField(accessibilityLabel: l(.forwardEditorKind)) {
                            ForEach(ForwardKind.allCases, id: \.self) { kind in
                                Button { editor.kind = kind } label: { Label(l.forwardKindName(kind), systemImage: forwardSymbol(kind)) }
                            }
                        } label: {
                            Label(l.forwardKindName(editor.kind), systemImage: forwardSymbol(editor.kind)).lineLimit(1)
                        }
                    }
                    Text(verbatim: kindNote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                        .padding(.horizontal, 4)

                    GroupLabel(l(.forwardEditorGeneral)).padding(.top, 20).padding(.bottom, 8)
                    PrismGroup {
                        FormRow(l(.forwardEditorName), labelWidth: 84) {
                            PrismTextField(nil, text: $editor.name, prompt: "Postgres prod", error: editor.error(.name).map { l($0) }, labelWidth: nil)
                                .accessibilityLabel(Text(verbatim: l(.forwardEditorName)))
                        }
                        FormRow(l(.forwardEditorThrough), labelWidth: 84) {
                            hostMenu
                        }
                        if let error = editor.error(.host) {
                            errorLine(l(error)).padding(.horizontal, 12).padding(.bottom, 8)
                        }
                        FormRow(l(.forwardEditorFolder), labelWidth: 84) {
                            folderMenu
                        }
                    }

                    HStack {
                        GroupLabel(l(.forwardEditorRules))
                        Spacer()
                        Button { editor.addRule() } label: {
                            Label { Text(verbatim: l(.forwardEditorAddRule)) } icon: { Image(systemName: "plus") }
                        }
                        .buttonStyle(.prismLink)
                    }
                    .padding(.top, 20)
                    .padding(.bottom, 8)
                    VStack(spacing: 10) {
                        ForEach($editor.rules) { $rule in
                            RuleEditor(rule: $rule, editor: editor, index: editor.rules.firstIndex(where: { $0.id == rule.id }) ?? 0)
                        }
                    }

                    GroupLabel(l(.forwardEditorOptions)).padding(.top, 20).padding(.bottom, 8)
                    PrismGroup {
                        ToggleRow(l(.forwardEditorEnabled), subtitle: l(.forwardEditorEnabledNote), isOn: $editor.enabled)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: l(.forwardEditorAutoStart))
                                .font(PrismTextStyle.body.font)
                                .foregroundStyle(PrismColorToken.inkSecondary)
                                .accessibilityHidden(true)
                            PrismMenuField(accessibilityLabel: l(.forwardEditorAutoStart)) {
                                ForEach(AutoStartPolicy.allCases, id: \.self) { policy in
                                    Button { editor.autoStart = policy } label: { Text(verbatim: autoStartName(policy)) }
                                }
                            } label: {
                                Text(verbatim: autoStartName(editor.autoStart)).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    GroupLabel(l(.forwardEditorColor)).padding(.top, 20).padding(.bottom, 8)
                    ColorSwatchPicker(selection: $editor.color, colors: Presentation.selectableColors, spacing: 4, colorName: l.colorName)

                    if let error = editor.error(.general) ?? editor.error(.folder) {
                        Banner(.error, title: l(error)).padding(.top, 16)
                    }
                }
                .padding(16)
            }
            PrismHairline()
            footer
        }
        .id(editor.id)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: forwardSymbol(editor.kind))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(editor.color.color)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(editor.color.wash(0.16)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: editor.name.isEmpty ? (editor.isNew ? l(.forwardEditorNewTitle) : l(.forwardEditorUntitled)) : editor.name)
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: editor.enabled ? l(.forwardIntentOn) : l(.forwardIntentOff))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
            Spacer()
            PrismIconButton(systemImage: "xmark", accessibilityLabel: l(.commonClose), diameter: 26) {
                window.forwardEditor = nil
            }
        }
        .padding(16)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if !editor.isNew, let forward = library.forwards.first(where: { $0.id == editor.forwardID }) {
                Button { window.pendingDeletion = .forward(forward) } label: { Text(verbatim: l(.commonDelete)) }
                    .buttonStyle(.prismDestructive)
            }
            Spacer()
            Button { window.forwardEditor = nil } label: { Text(verbatim: l(.commonCancel)) }
                .buttonStyle(.prismSecondary)
                .keyboardShortcut(.cancelAction)
            Button {
                Task {
                    if await editor.save() != nil { window.forwardEditor = nil }
                }
            } label: { Text(verbatim: editor.isNew ? l(.commonCreate) : l(.commonSave)) }
                .buttonStyle(.prismPrimary)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .frame(height: 60)
    }

    private var kindNote: String {
        switch editor.kind {
        case .local: l(.forwardKindLocalNote)
        case .remote: l(.forwardKindRemoteNote)
        case .dynamic: l(.forwardKindDynamicNote)
        }
    }

    private func kindControl(showsSymbols: Bool) -> some View {
        let longest = ForwardKind.allCases.map(l.forwardKindName).max { $0.count < $1.count } ?? ""
        return ZStack {
            // Segments share the width equally, so ViewThatFits must measure three copies of the longest title.
            PrismSegmentedControl(selection: .constant(0), segments: ForwardKind.allCases.indices.map { index in
                PrismSegment(index, title: longest, systemImage: showsSymbols ? forwardSymbol(.dynamic) : nil)
            })
            .hidden()
            .accessibilityHidden(true)
            PrismSegmentedControl(selection: $editor.kind, segments: ForwardKind.allCases.map { kind in
                PrismSegment(kind, title: l.forwardKindName(kind), systemImage: showsSymbols ? forwardSymbol(kind) : nil)
            }, fillsWidth: true)
        }
    }

    private func autoStartName(_ policy: AutoStartPolicy) -> String {
        switch policy {
        case .followGlobal: l(.forwardAutoStartFollow)
        case .always: l(.forwardAutoStartAlways)
        case .never: l(.forwardAutoStartNever)
        }
    }

    private var hostMenu: some View {
        PrismMenuField(accessibilityLabel: l(.forwardEditorThrough)) {
            ForEach(library.hosts) { host in
                Button { editor.hostID = host.id } label: { Text(verbatim: host.label) }
            }
        } label: {
            if let host = library.host(editor.hostID) {
                let summary = Presentation.summary(for: host, library: library)
                HStack(spacing: 8) {
                    HostTile(symbol: summary.symbol, color: summary.color, size: 20)
                    Text(verbatim: host.label)
                }
            } else {
                Text(verbatim: l(.forwardEditorChooseHost)).foregroundStyle(PrismColorToken.inkSecondary)
            }
        }
    }

    private var folderMenu: some View {
        PrismMenuField(accessibilityLabel: l(.forwardEditorFolder)) {
            Button { editor.folderID = nil } label: { Text(verbatim: l(.forwardsUnfiled)) }
            Divider()
            ForEach(library.forwardFolders) { folder in
                Button { editor.folderID = folder.id } label: { Text(verbatim: folder.name) }
            }
        } label: {
            Text(verbatim: library.folder(editor.folderID)?.name ?? l(.forwardsUnfiled))
        }
    }
}

/// One rule: where to listen and, except for dynamic forwards, where to connect.
private struct RuleEditor: View {
    @Binding var rule: ForwardEditorModel.RuleDraft
    let editor: ForwardEditorModel
    let index: Int
    @Environment(\.localizer) private var l

    var body: some View {
        PrismGroup {
            HStack {
                Text(verbatim: l(.forwardEditorRuleNumber, index + 1))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PrismColorToken.inkTertiary)
                Spacer()
                if editor.rules.count > 1 {
                    Button { editor.removeRule(rule.id) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .accessibilityLabel(Text(verbatim: l(.forwardEditorRemoveRule, index + 1)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            FormRow(listenLabel, labelWidth: 84) {
                PrismTextField(nil, text: $rule.bindAddress, prompt: "127.0.0.1", error: message(.bindAddress), monospaced: true, labelWidth: nil)
                    .accessibilityLabel(Text(verbatim: l(.forwardEditorBindAddress)))
                PrismTextField(nil, text: $rule.listenPort, prompt: "15432", error: message(.listenPort), monospaced: true, labelWidth: nil, showsErrorText: false)
                    .frame(width: 76)
                    .accessibilityLabel(Text(verbatim: l(.forwardEditorListenPort)))
            }
            if let error = message(.listenPort) {
                errorLine(error).padding(.horizontal, 12).padding(.bottom, 8)
            }
            if editor.kind == .remote, rule.listenPort.trimmingCharacters(in: .whitespaces) == "0" {
                ruleNote(l(.forwardEditorServerPicksPort), systemImage: "info.circle", warning: false)
            }
            if editor.kind == .remote, !ForwardEngine.isLoopback(rule.bindAddress) {
                ruleNote(l(.forwardEditorGatewayPorts), systemImage: "exclamationmark.triangle.fill", warning: true)
            }
            if editor.usesDestination {
                FormRow(l(.forwardEditorDestination), labelWidth: 84) {
                    PrismTextField(nil, text: $rule.destinationHost, prompt: "localhost", error: message(.destinationHost), monospaced: true, labelWidth: nil)
                        .accessibilityLabel(Text(verbatim: l(.forwardEditorDestinationHost)))
                    PrismTextField(nil, text: $rule.destinationPort, prompt: "5432", error: message(.destinationPort), monospaced: true, labelWidth: nil, showsErrorText: false)
                        .frame(width: 76)
                        .accessibilityLabel(Text(verbatim: l(.forwardEditorDestinationPort)))
                }
                if let error = message(.destinationPort) {
                    errorLine(error).padding(.horizontal, 12).padding(.bottom, 8)
                }
            }
        }
    }

    private func ruleNote(_ text: String, systemImage: String, warning: Bool) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: systemImage) }
            .font(.system(size: 11.5))
            .foregroundStyle(warning ? PrismColorToken.statusWarnText : PrismColorToken.inkTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
    }

    private var listenLabel: String {
        editor.kind == .remote ? l(.forwardEditorListenRemote) : l(.forwardEditorListenOn)
    }

    private func message(_ field: ForwardEditorModel.RuleField) -> String? {
        editor.ruleError(rule.id, field).map { l($0) }
    }
}

private func errorLine(_ text: String) -> some View {
    Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.circle.fill") }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(PrismColorToken.statusBadText)
}
