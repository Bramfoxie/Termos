import Foundation
import Observation
import TermosDesign
import TermosStore

/// The draft behind the host editor sheet, for a new host or an existing one.
@MainActor
@Observable
public final class HostEditorModel: Identifiable {
    public enum Field: Hashable, Sendable {
        case name, address, port, folder, jumpHost, identity, username, fontSize, general
    }

    /// The tabs of the editor sheet, in the order they are shown.
    public enum Tab: String, Hashable, Sendable, CaseIterable {
        case general, terminal, ai, advanced
    }

    public let id = UUID()
    /// The id the host has or will have; jump host candidates exclude it.
    public let hostID: UUID
    public let isNew: Bool

    public var label = "" { didSet { clearError(.name) } }
    public var hostname = "" { didSet { clearError(.address) } }
    public var portText = "22" { didSet { clearError(.port) } }
    public var folderID: UUID? { didSet { clearError(.folder) } }
    public var color: HostColor
    public var symbol: HostSymbol = Presentation.defaultHostSymbol
    public var jumpHostID: UUID? { didSet { clearError(.jumpHost) } }
    public var identityID: UUID? { didSet { clearError(.identity) } }
    public var usernameOverride = "" { didSet { clearError(.username) } }
    /// nil follows the default palette from settings.
    public var palette: TerminalPaletteChoice?
    /// nil follows the default font from settings.
    public var fontFamily: String?
    /// Empty follows the default size from settings.
    public var fontSizeText = "" { didSet { clearError(.fontSize) } }
    public var startupCommand = ""
    public var aiVisible = false
    public var aiConfirmation: HostCommandConfirmation = .followDefault
    public var aiTab: HostAITabVisibility = .followDefault

    public var tab = Tab.general
    public private(set) var errors: [Field: StoreError] = [:]
    public private(set) var isSaving = false
    /// Set when a save was refused because the address or login changed in the store while the
    /// user was changing them too. The draft then shows what the next save writes.
    public private(set) var endpointChangedElsewhere = false

    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private var original: HostEdit?

    /// A draft for a new host, optionally in `folder` and filled from a quick connect address.
    public init(newIn folder: UUID?, address: QuickConnectAddress? = nil, environment: AppEnvironment) {
        self.environment = environment
        hostID = UUID()
        isNew = true
        folderID = folder
        color = Presentation.defaultColor(for: hostID)
        if let address {
            hostname = address.host
            label = address.host
            portText = String(address.port ?? StoreValidation.defaultSSHPort)
            if let user = address.user {
                if let identity = environment.library.identities.first(where: { $0.username == user }) {
                    identityID = identity.id
                } else {
                    usernameOverride = user
                }
            }
        }
    }

    public init(editing host: HostSnapshot, environment: AppEnvironment) {
        self.environment = environment
        hostID = host.id
        isNew = false
        label = host.label
        hostname = host.hostname
        portText = String(host.port)
        folderID = host.folderID
        color = Presentation.color(tint: host.tint, id: host.id)
        symbol = host.symbol.map(HostSymbolCoding.decode) ?? Presentation.defaultHostSymbol
        jumpHostID = host.jumpHostID
        identityID = host.identityID
        usernameOverride = host.usernameOverride
        palette = host.paletteID.flatMap(TerminalPaletteChoice.init(identifier:))
        fontFamily = host.fontFamily
        fontSizeText = host.fontSize.map { Self.format(size: $0) } ?? ""
        startupCommand = host.startupCommand
        aiVisible = host.aiVisible
        aiConfirmation = host.aiConfirmation
        aiTab = host.aiTab
        original = HostEdit(host)
    }

    public var library: Library { environment.library }

    /// Hosts that can be the jump host without forming a cycle.
    public var jumpHostCandidates: [HostSnapshot] {
        let links = library.hosts.map { (id: $0.id, jumpHostID: $0.jumpHostID) }
        return library.hosts.filter { candidate in
            candidate.id != hostID
                && (try? StoreValidation.jumpHost(hostID: hostID, jumpHostID: candidate.id, links: links)) != nil
        }
    }

    /// The user name shown under the host name: the override, else the identity's.
    public var effectiveUsername: String {
        let trimmed = usernameOverride.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        return library.identity(identityID)?.username ?? ""
    }

    public func error(_ field: Field) -> StoreError? { errors[field] }

    /// The tab that shows the field, or nil for an error shown under the tabs.
    public static func tab(for field: Field) -> Tab? {
        switch field {
        case .name, .address, .port, .folder, .jumpHost, .identity: .general
        case .fontSize: .terminal
        case .username: .advanced
        case .general: nil
        }
    }

    /// Switches to the first tab, in tab order, that has an error. Keeps the tab when no field
    /// error is on another tab.
    public func showFirstError() {
        let tabs = Set(errors.keys.compactMap(Self.tab(for:)))
        if let first = Tab.allCases.first(where: tabs.contains) { tab = first }
    }

    private func clearError(_ field: Field) {
        if errors[field] != nil { errors[field] = nil }
    }

    /// Checks every field without saving. Returns true when the draft can be saved.
    @discardableResult
    public func validate() -> Bool {
        var found: [Field: StoreError] = [:]
        do { try StoreValidation.label(label) } catch { found[.name] = StoreError.emptyLabel }
        do { try StoreValidation.hostname(hostname) } catch { found[.address] = StoreError.invalidHostname }
        if Int(portText.trimmingCharacters(in: .whitespaces)).flatMap({ try? StoreValidation.port($0) }) == nil {
            found[.port] = StoreError.invalidPort
        }
        do { try StoreValidation.username(usernameOverride) } catch { found[.username] = StoreError.invalidUsername }
        if parsedFontSize == nil { found[.fontSize] = StoreError.invalidFontSize }
        let links = library.hosts.filter { $0.id != hostID }.map { (id: $0.id, jumpHostID: $0.jumpHostID) }
            + [(id: hostID, jumpHostID: jumpHostID)]
        do {
            _ = try StoreValidation.jumpHost(hostID: hostID, jumpHostID: jumpHostID, links: links)
        } catch {
            found[.jumpHost] = StoreError.jumpHostCycle
        }
        errors = found
        return found.isEmpty
    }

    /// Saves the draft and returns the saved host, or nil with `errors` filled.
    @discardableResult
    public func save() async -> HostSnapshot? {
        guard validate(), let port = Int(portText.trimmingCharacters(in: .whitespaces)), let fontSize = parsedFontSize else {
            return nil
        }
        isSaving = true
        defer { isSaving = false }
        endpointChangedElsewhere = false
        let tint = Presentation.tint(for: color)
        let storedSymbol = symbol == Presentation.defaultHostSymbol ? nil : HostSymbolCoding.encode(symbol)
        do {
            let saved: HostSnapshot
            if isNew {
                saved = try await environment.hosts.create(NewHost(
                    id: hostID, label: label, hostname: hostname, port: port, folderID: folderID,
                    identityID: identityID, usernameOverride: usernameOverride, jumpHostID: jumpHostID,
                    symbol: storedSymbol, tint: tint, paletteID: palette?.identifier, fontFamily: fontFamily,
                    fontSize: fontSize, startupCommand: startupCommand, aiVisible: aiVisible,
                    aiConfirmation: aiConfirmation, aiTab: aiTab
                ))
            } else {
                let draft = HostEdit(
                    label: label, hostname: hostname, port: port, folderID: folderID,
                    identityID: identityID, usernameOverride: usernameOverride, jumpHostID: jumpHostID,
                    symbol: storedSymbol, tint: tint, paletteID: palette?.identifier, fontFamily: fontFamily,
                    fontSize: fontSize, startupCommand: startupCommand, aiVisible: aiVisible,
                    aiConfirmation: aiConfirmation, aiTab: aiTab
                )
                let original = self.original ?? draft
                saved = try await HostEdit.modify(hostID, in: environment.hosts) { current in
                    // Merged field by field, a login picked for one address could be sent to another.
                    let stored = Endpoint(current), loaded = Endpoint(original), drafted = Endpoint(draft)
                    if stored != loaded, drafted != loaded, drafted != stored { throw EndpointConflict(stored: stored) }
                    current.label = draft.label != original.label ? draft.label : current.label
                    current.hostname = draft.hostname != original.hostname ? draft.hostname : current.hostname
                    current.port = draft.port != original.port ? draft.port : current.port
                    current.folderID = draft.folderID != original.folderID ? draft.folderID : current.folderID
                    current.identityID = draft.identityID != original.identityID ? draft.identityID : current.identityID
                    current.usernameOverride = draft.usernameOverride != original.usernameOverride ? draft.usernameOverride : current.usernameOverride
                    current.jumpHostID = draft.jumpHostID != original.jumpHostID ? draft.jumpHostID : current.jumpHostID
                    current.symbol = draft.symbol != original.symbol ? draft.symbol : current.symbol
                    current.tint = draft.tint != original.tint ? draft.tint : current.tint
                    current.paletteID = draft.paletteID != original.paletteID ? draft.paletteID : current.paletteID
                    current.fontFamily = draft.fontFamily != original.fontFamily ? draft.fontFamily : current.fontFamily
                    current.fontSize = draft.fontSize != original.fontSize ? draft.fontSize : current.fontSize
                    current.startupCommand = draft.startupCommand != original.startupCommand ? draft.startupCommand : current.startupCommand
                    current.aiVisible = draft.aiVisible != original.aiVisible ? draft.aiVisible : current.aiVisible
                    current.aiConfirmation = draft.aiConfirmation != original.aiConfirmation ? draft.aiConfirmation : current.aiConfirmation
                    current.aiTab = draft.aiTab != original.aiTab ? draft.aiTab : current.aiTab
                }
                self.original = draft
            }
            await library.reload()
            return saved
        } catch let conflict as EndpointConflict {
            await library.reload()
            adopt(conflict.stored)
            return nil
        } catch let error as StoreError {
            errors = [Self.field(for: error): error]
            return nil
        } catch {
            errors = [.general: StoreError.saveFailed]
            return nil
        }
    }

    /// Takes the stored value of every endpoint field the user has not changed.
    private func adopt(_ stored: Endpoint) {
        guard var loaded = original else { return }
        if hostname == loaded.hostname { hostname = stored.hostname }
        if Int(portText.trimmingCharacters(in: .whitespaces)) == loaded.port { portText = String(stored.port) }
        if usernameOverride == loaded.usernameOverride { usernameOverride = stored.usernameOverride }
        if identityID == loaded.identityID { identityID = stored.identityID }
        loaded.hostname = stored.hostname
        loaded.port = stored.port
        loaded.usernameOverride = stored.usernameOverride
        loaded.identityID = stored.identityID
        original = loaded
        endpointChangedElsewhere = true
        tab = .general
    }

    /// The font size, `.some(nil)` to follow settings, or nil when the text is not a size.
    var parsedFontSize: Double?? {
        let text = fontSizeText.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "pt", with: "")
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return .some(nil) }
        guard let value = Double(text), AppSettings.fontSizeRange.contains(value) else { return nil }
        return .some(value)
    }

    static func format(size: Double) -> String {
        size.rounded() == size ? String(Int(size)) : String(size)
    }

    static func field(for error: StoreError) -> Field {
        switch error {
        case .emptyLabel: .name
        case .invalidHostname: .address
        case .invalidPort: .port
        case .invalidUsername: .username
        case .jumpHostCycle, .unknownHost: .jumpHost
        case .unknownFolder, .folderKindMismatch: .folder
        case .unknownIdentity: .identity
        case .invalidFontSize: .fontSize
        default: .general
        }
    }
}

/// The fields that decide where a host connects and which login it sends there.
private struct Endpoint: Equatable, Sendable {
    let hostname: String
    let port: Int
    let usernameOverride: String
    let identityID: UUID?

    init(_ edit: HostEdit) {
        hostname = edit.hostname
        port = edit.port
        usernameOverride = edit.usernameOverride
        identityID = edit.identityID
    }
}

private struct EndpointConflict: Error {
    let stored: Endpoint
}
