import SwiftUI
import TermosDesign
import TermosRoutes
import TermosStore

struct RouteEditorView: View {
    @Bindable var editor: RouteEditorModel
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    private var library: Library { window.environment.library }
    private var routing: RouteController { window.environment.routing }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel(l(.routeEditorDestination)).padding(.bottom, 8)
                    PrismSegmentedControl(selection: $editor.destinationKind, segments: [
                        PrismSegment(RouteDestinationKind.address, title: l(.routeEditorAddresses), systemImage: "number"),
                        PrismSegment(RouteDestinationKind.host, title: l(.routeEditorSavedHost), systemImage: "server.rack"),
                    ], fillsWidth: true)
                    .padding(.bottom, 8)
                    PrismGroup {
                        switch editor.destinationKind {
                        case .address:
                            FormRow(l(.routeEditorAddresses), labelWidth: 84) {
                                PrismTextField(nil, text: $editor.addressText, prompt: "192.0.2.10, 198.51.100.0/24",
                                               error: problemText, monospaced: true, labelWidth: nil)
                                    .accessibilityLabel(Text(verbatim: l(.routeEditorAddresses)))
                            }
                        case .host:
                            FormRow(l(.routeEditorHost), labelWidth: 84) { hostMenu }
                            if let problemText { errorLine(problemText).padding(.horizontal, 12).padding(.bottom, 8) }
                        }
                    }
                    note(editor.destinationKind == .address ? l(.routeEditorAddressesNote) : l(.routeEditorHostNote))

                    GroupLabel(l(.routeEditorVia)).padding(.top, 20).padding(.bottom, 8)
                    PrismGroup {
                        FormRow(l(.routeEditorVia), labelWidth: 84) { wayMenu }
                        if let error = editor.error(.via) {
                            errorLine(l(error)).padding(.horizontal, 12).padding(.bottom, 8)
                        }
                    }
                    note(wayNote)

                    if let other = editor.conflictingRoute {
                        Banner(.warning, title: l(.routeEditorDuplicateWarning, RoutePresentation.title(other))).padding(.top, 16)
                    }

                    GroupLabel(l(.routeEditorGeneral)).padding(.top, 20).padding(.bottom, 8)
                    PrismGroup {
                        FormRow(l(.routeEditorName), labelWidth: 84) {
                            PrismTextField(nil, text: $editor.name, prompt: l(.routeEditorNamePrompt), error: editor.error(.name).map { l($0) }, labelWidth: nil)
                                .accessibilityLabel(Text(verbatim: l(.routeEditorName)))
                        }
                        ToggleRow(l(.routeEditorEnabled), subtitle: l(.routeEditorEnabledNote), isOn: $editor.enabled)
                    }

                    if let error = editor.error(.general) {
                        Banner(.error, title: l(error)).padding(.top, 16)
                    }
                }
                .padding(16)
            }
            Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
            footer
        }
        .background(PrismColorToken.sheetFill)
        .id(editor.id)
    }

    private var problemText: String? {
        if let problem = editor.destinationProblem { return RoutePresentation.problem(problem, l) }
        return editor.error(.destination).map { l($0) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PrismColorToken.accent)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PrismColorToken.accentSoft))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: editor.name.isEmpty ? (editor.isNew ? l(.routeEditorNewTitle) : l(.routeEditorUntitled)) : editor.name)
                    .prismText(.sectionHead)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: editor.enabled ? l(.routeEditorIntentOn) : l(.routeEditorIntentOff))
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
            Spacer()
            PrismIconButton(systemImage: "xmark", accessibilityLabel: l(.commonClose), diameter: 26) {
                window.routeEditor = nil
            }
        }
        .padding(16)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if !editor.isNew, let route = library.route(editor.routeID) {
                Button { window.pendingDeletion = .route(route) } label: { Text(verbatim: l(.commonDelete)) }
                    .buttonStyle(.prismDestructive)
            }
            Spacer()
            Button { window.routeEditor = nil } label: { Text(verbatim: l(.commonCancel)) }
                .buttonStyle(.prismSecondary)
                .keyboardShortcut(.cancelAction)
            Button {
                Task {
                    if await editor.save() { window.routeEditor = nil }
                }
            } label: { Text(verbatim: editor.isNew ? l(.commonCreate) : l(.commonSave)) }
                .buttonStyle(.prismPrimary)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .frame(height: 60)
    }

    private var hostMenu: some View {
        PrismMenuField(accessibilityLabel: l(.routeEditorSavedHost)) {
            ForEach(library.hosts) { host in
                Button { editor.hostID = host.id } label: { Text(verbatim: "\(host.label) (\(host.hostname))") }
            }
        } label: {
            if let host = library.host(editor.hostID) {
                let summary = Presentation.summary(for: host, library: library)
                HStack(spacing: 8) {
                    HostTile(symbol: summary.symbol, color: summary.color, size: 20)
                    Text(verbatim: host.label)
                    Text(verbatim: host.hostname).foregroundStyle(PrismColorToken.inkTertiary)
                }
                .lineLimit(1)
            } else {
                Text(verbatim: l(.routeEditorChooseHost)).foregroundStyle(PrismColorToken.inkSecondary)
            }
        }
    }

    private var wayMenu: some View {
        PrismMenuField(accessibilityLabel: l(.routeEditorVia)) {
            Button { editor.way = .direct } label: {
                Label(l(.routeDirect), systemImage: "arrow.up.forward")
            }
            Divider()
            ForEach(routing.interfaces) { interface in
                Button { editor.way = .interface(interface.identity) } label: {
                    Label(RoutePresentation.describe(interface, l), systemImage: symbol(interface.kind))
                }
            }
            if case .interface(let saved) = editor.way, !isPresent(saved) {
                Divider()
                Button {} label: { Text(verbatim: l(.routeEditorNotConnected, RoutePresentation.interfaceName(saved))) }
                    .disabled(true)
            }
        } label: {
            switch editor.way {
            case .direct:
                Label(l(.routeDirect), systemImage: "arrow.up.forward").lineLimit(1)
            case .interface(let identity):
                if let current = current(identity) {
                    Label(RoutePresentation.describe(current, l), systemImage: symbol(current.kind)).lineLimit(1)
                } else {
                    Label(l(.routeEditorNotConnected, RoutePresentation.interfaceName(identity)), systemImage: symbol(identity.kind)).lineLimit(1)
                }
            case nil:
                Text(verbatim: l(.routeEditorChooseWay)).foregroundStyle(PrismColorToken.inkSecondary)
            }
        }
    }

    private var wayNote: String {
        switch editor.way {
        case .direct:
            if let physical = routing.network.physical {
                return l(.routeEditorDirectNote) + " " + l(.routeEditorDirectNow, RoutePresentation.describe(physical, l))
            }
            return l(.routeEditorDirectNote)
        case .interface, nil:
            return l(.routeEditorInterfaceNote)
        }
    }

    private func current(_ identity: InterfaceIdentity) -> NetworkInterface? {
        if case .found(let interface) = InterfaceMatcher.match(identity, in: routing.network.interfaces) { return interface }
        return nil
    }

    private func isPresent(_ identity: InterfaceIdentity) -> Bool { current(identity) != nil }

    private func symbol(_ kind: InterfaceKind) -> String {
        switch kind {
        case .vpn: "lock.shield"
        case .wifi: "wifi"
        case .ethernet: "cable.connector"
        case .other: "network"
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5))
            .foregroundStyle(PrismColorToken.inkTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
            .padding(.horizontal, 4)
    }

    private func errorLine(_ text: String) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.circle.fill") }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(PrismColorToken.statusBadText)
    }
}
