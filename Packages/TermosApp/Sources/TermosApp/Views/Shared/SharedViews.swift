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

/// The window background: Prism background with host colored light across the top.
struct WindowBackdrop: View {
    var colors: [HostColor]
    var intensity: Double = 1

    var body: some View {
        ZStack(alignment: .top) {
            Rectangle().fill(PrismColorToken.background)
            AmbientWash(colors: colors, intensity: intensity)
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
                        Rectangle().fill(PrismColorToken.hairline).frame(height: 0.5)
                    }
                    subview
                }
            }
        }
    }
}

struct PanelEmptyState: View {
    var systemImage: String
    var title: String
    var message: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PrismColorToken.hairline))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                if let message {
                    Text(verbatim: message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ScreenHeader<Trailing: View>: View {
    var overline: String?
    var title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                if let overline {
                    Text(verbatim: overline)
                        .prismText(.overline)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                }
                Text(verbatim: title)
                    .prismText(.title)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            trailing
        }
    }
}

extension ScreenHeader where Trailing == EmptyView {
    init(overline: String? = nil, title: String) {
        self.init(overline: overline, title: title) { EmptyView() }
    }
}

/// A warning shown while secrets or records are not stored permanently.
struct StorageWarningBanner: View {
    @Environment(\.appEnvironment) private var environment
    @Environment(\.localizer) private var l

    var body: some View {
        if let environment, let message = message(environment) {
            Banner(.warning, title: message.title, message: message.body)
        }
    }

    private func message(_ environment: AppEnvironment) -> (title: String, body: String)? {
        if environment.recordStatus == .openFailed {
            return (l(.storageRecordsFailedTitle), l(.storageRecordsFailedMessage))
        }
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
        alert(
            Text(verbatim: l(.errorTitle)),
            isPresented: Binding(get: { failure.wrappedValue != nil }, set: { if !$0 { failure.wrappedValue = nil } }),
            presenting: failure.wrappedValue
        ) { _ in
            Button(role: .cancel) {} label: { Text(verbatim: l(.commonOK)) }
        } message: { failure in
            Text(verbatim: l.message(for: failure.error))
        }
    }
}

/// Localized names of colors, symbols and enum values used by pickers and VoiceOver.
extension Localizer {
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
            case .alpine: "Alpine"
            case .macOS: "macOS"
            case .linux: "Linux"
            case .windows: "Windows"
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

    func identityKindName(_ kind: IdentityKind) -> String {
        switch kind {
        case .password: self(.identityKindPassword)
        case .key: self(.identityKindKey)
        case .agent: self(.identityKindAgent)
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
