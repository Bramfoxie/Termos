import AppKit
import CoreTransferable
import SwiftUI
import TermosDesign
import TermosStore
import UniformTypeIdentifiers

/// A host, folder or forward being dragged inside Termos.
///
/// It travels as plain text with a `termos-` prefix, so no custom type has to be declared
/// in Info.plist; text from other apps fails to import and is ignored.
enum LibraryItemReference: Transferable, Hashable, Sendable {
    case host(UUID)
    case folder(UUID)
    case forward(UUID)

    var payload: String {
        switch self {
        case .host(let id): "termos-host:\(id.uuidString)"
        case .folder(let id): "termos-folder:\(id.uuidString)"
        case .forward(let id): "termos-forward:\(id.uuidString)"
        }
    }

    init?(payload: String) {
        let parts = payload.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { return nil }
        switch parts[0] {
        case "termos-host": self = .host(id)
        case "termos-folder": self = .folder(id)
        case "termos-forward": self = .forward(id)
        default: return nil
        }
    }

    struct NotAReference: Error {}

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.payload) { (text: String) in
            guard let reference = LibraryItemReference(payload: text) else { throw NotAReference() }
            return reference
        }
    }
}

extension EnvironmentValues {
    /// The window light shows the colors a screen asks for under every accent.
    @Entry var backdropKeepsColors = false
}

/// The window background: Prism background with colored light across the top.
///
/// The colors show under the violet accent; other accents light the window themselves unless
/// `backdropKeepsColors` is set.
struct WindowBackdrop: View {
    var colors: [HostColor]
    var intensity: Double = 1
    @Environment(\.prismAccent) private var accent
    @Environment(\.backdropKeepsColors) private var keepsColors

    var body: some View {
        ZStack(alignment: .top) {
            Rectangle().fill(PrismColorToken.background)
            Group {
                if accent == .violet || keepsColors {
                    AmbientWash(colors: colors, intensity: intensity)
                } else {
                    AmbientWash(accentLights: colors.count, intensity: intensity)
                }
            }
            .frame(height: 520)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Rows separated by hairlines, without a background.
struct PanelRows<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                    if index > 0 {
                        PrismHairline()
                    }
                    subview
                }
            }
        }
    }
}

typealias PanelEmptyState = PrismEmptyState<EmptyView>

enum HeaderActionsPresentation: Sendable {
    case expanded
    case compactSearch
    case icons
}

struct ScreenHeader<Trailing: View>: View {
    var overline: String?
    var title: String
    var folderBadge: FolderBadge?
    @ViewBuilder var trailing: (HeaderActionsPresentation) -> Trailing

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(.expanded)
            row(.compactSearch)
            row(.icons)
            row(.icons, wrapsTitle: true)
        }
    }

    private func row(_ presentation: HeaderActionsPresentation, wrapsTitle: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if let overline {
                    Text(verbatim: overline)
                        .prismText(.overline)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                }
                HStack(alignment: .top, spacing: 8) {
                    folderBadge
                    Text(verbatim: title)
                        .prismText(.title)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(wrapsTitle ? (folderBadge == nil ? nil : 2) : 1)
                        .fixedSize(horizontal: !wrapsTitle, vertical: true)
#if DEBUG
                        .background {
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ScreenTitleBoundsKey.self,
                                    value: [ScreenTitleBounds(
                                        title: title, frame: geometry.frame(in: .global), presentation: presentation
                                    )]
                                )
                            }
                        }
#endif
                        .layoutPriority(1)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .layoutPriority(1)
            HeaderDragArea()
                .frame(height: PrismControlSize.regular.height)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            trailing(presentation)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

#if DEBUG
struct ScreenTitleBounds: Equatable, Sendable {
    var title: String
    var frame: CGRect
    var presentation: HeaderActionsPresentation
}

struct ScreenTitleBoundsKey: PreferenceKey {
    static let defaultValue: [ScreenTitleBounds] = []

    static func reduce(value: inout [ScreenTitleBounds], nextValue: () -> [ScreenTitleBounds]) {
        value.append(contentsOf: nextValue())
    }
}
#endif

private struct HeaderDragArea: NSViewRepresentable {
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

extension ScreenHeader where Trailing == EmptyView {
    init(overline: String? = nil, title: String) {
        self.init(overline: overline, title: title) { _ in EmptyView() }
    }
}

extension View {
    func pageInsets(bottom: CGFloat = 32) -> some View {
        padding([.leading, .top, .trailing], PrismRadius.windowPanelInset)
            .padding(.bottom, bottom)
    }
}

struct HeaderActionButton: View {
    var title: String
    var systemImage: String
    var presentation: HeaderActionsPresentation
    var tooltip: String?
    var action: () -> Void

    var body: some View {
        Group {
            if presentation == .icons {
                PrismIconButton(systemImage: systemImage, accessibilityLabel: title, action: action)
            } else {
                ToolbarTextButton(title, systemImage: systemImage, action: action)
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

/// A warning shown while secrets are not stored permanently.
struct StorageWarningBanner: View {
    @Environment(\.appEnvironment) private var environment
    @Environment(\.localizer) private var l

    var body: some View {
        if let environment, let message = message(environment) {
            Banner(.warning, title: message.title, message: message.body)
        }
    }

    private func message(_ environment: AppEnvironment) -> (title: String, body: String)? {
        switch environment.secretStatus {
        case .keychain, .loginKeychain, .temporary(.isolatedRun):
            return nil
        case .temporary(.keychainUnavailable):
            return (l(.storageSecretsTemporaryTitle), l(.storageSecretsUnavailableMessage))
        case .temporary(.keychainFailed):
            return (l(.storageSecretsTemporaryTitle), l(.storageSecretsFailedMessage))
        }
    }
}

extension View {
    func failureAlert(_ failure: Binding<ActionFailure?>, localizer l: Localizer) -> some View {
        prismConfirmation(
            isPresented: Binding(get: { failure.wrappedValue != nil }, set: { if !$0 { failure.wrappedValue = nil } }),
            title: l(.errorTitle),
            message: failure.wrappedValue.map { l.message(for: $0.error) },
            actions: [.init(l(.commonOK), role: .primary) { failure.wrappedValue = nil }]
        )
    }
}

/// Localized names of colors, symbols and enum values used by pickers and VoiceOver.
extension Localizer {
    func accentName(_ accent: PrismAccent) -> String {
        switch accent {
        case .violet: self(.colorViolet)
        case .blue: self(.colorBlue)
        case .teal: self(.colorTeal)
        case .green: self(.colorGreen)
        case .orange: self(.colorOrange)
        case .pink: self(.colorPink)
        case .graphite: self(.colorGraphite)
        case .system: self(.settingsLanguageSystem)
        }
    }

    func colorName(_ color: HostColor) -> String {
        switch color {
        case .coral: self(.colorCoral)
        case .orange: self(.colorOrange)
        case .amber: self(.colorAmber)
        case .green: self(.colorGreen)
        case .teal: self(.colorTeal)
        case .blue: self(.colorBlue)
        case .indigo: self(.colorIndigo)
        case .violet: self(.colorViolet)
        case .pink: self(.colorPink)
        case .slate: self(.colorSlate)
        }
    }

    func symbolName(_ symbol: HostSymbol) -> String {
        switch symbol {
        case .os(let glyph):
            switch glyph {
            case .ubuntu: "Ubuntu"
            case .debian: "Debian"
            case .centOS: "CentOS"
            case .alma: "AlmaLinux"
            case .rocky: "Rocky Linux"
            case .fedora: "Fedora"
            case .alpine: "Alpine"
            case .arch: "Arch Linux"
            case .rhel: "Red Hat Enterprise Linux"
            case .openSUSE: "openSUSE"
            case .sles: "SUSE Linux Enterprise"
            case .oracleLinux: "Oracle Linux"
            case .manjaro: "Manjaro"
            case .gentoo: "Gentoo"
            case .nixos: "NixOS"
            case .kali: "Kali Linux"
            case .linuxMint: "Linux Mint"
            case .raspberryPi: "Raspberry Pi OS"
            case .proxmox: "Proxmox VE"
            case .openWrt: "OpenWrt"
            case .flatcar: "Flatcar"
            case .synology: "Synology DSM"
            case .trueNAS: "TrueNAS"
            case .unraid: "Unraid"
            case .vmware: "VMware ESXi"
            case .mikrotik: "MikroTik RouterOS"
            case .freeBSD: "FreeBSD"
            case .openBSD: "OpenBSD"
            case .netBSD: "NetBSD"
            case .android: "Android"
            case .macOS: "macOS"
            case .linux: "Linux"
            case .windows: "Windows"
            case .unknown: self(.osUnknown)
            }
        case .system(let name):
            symbolName(name)
        }
    }

    func symbolName(_ systemName: String) -> String {
        switch systemName {
        case "bolt": self(.symbolBolt)
        case "server.rack": self(.symbolRack)
        case "cylinder.split.1x2": self(.symbolDatabase)
        case "globe": self(.symbolGlobe)
        case "flask": self(.symbolFlask)
        case "macmini": self(.symbolMini)
        case "externaldrive": self(.symbolDrive)
        case "hammer": self(.symbolHammer)
        case "chart.line.uptrend.xyaxis": self(.symbolChart)
        case "house": self(.symbolHouse)
        case "briefcase": self(.symbolBriefcase)
        case "laptopcomputer": self(.symbolLaptop)
        case "folder.fill": self(.symbolFolder)
        case "cloud": self(.symbolCloud)
        case "cpu": self(.symbolCPU)
        case "network": self(.symbolNetwork)
        case "shippingbox": self(.symbolBox)
        case "flame": self(.symbolFlame)
        case "leaf": self(.symbolLeaf)
        case "lock": self(.symbolLock)
        case "building.2": self(.symbolBuilding)
        case "person.2": self(.symbolPeople)
        default: systemName
        }
    }

    func forwardKindName(_ kind: ForwardKind) -> String {
        switch kind {
        case .local: self(.forwardKindLocal)
        case .remote: self(.forwardKindRemote)
        case .dynamic: self(.forwardKindDynamic)
        }
    }

    func authMethodName(_ method: HostAuthMethod) -> String {
        switch method {
        case .ask: self(.hostEditorMethodAsk)
        case .password: self(.hostEditorMethodPassword)
        case .key: self(.hostEditorMethodKey)
        case .agent: self(.hostEditorMethodAgent)
        }
    }

    func paletteName(_ palette: TerminalPaletteChoice) -> String {
        switch palette {
        case .automatic: self(.paletteAutomatic)
        case .night: self(.paletteNight)
        case .day: self(.paletteDay)
        }
    }
}

func forwardSymbol(_ kind: ForwardKind) -> String {
    switch kind {
    case .local: "arrow.right"
    case .remote: "arrow.left"
    case .dynamic: "globe"
    }
}
