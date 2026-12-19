import Foundation
import Observation
import TermosDesign
import TermosStore

/// The draft behind the host editor sheet, for a new host or an existing one.
@MainActor
@Observable
public final class HostEditorModel: Identifiable {
    public enum Field: Hashable, Sendable {
        case name, address, port, folder, jumpHost, username, key, password, fontSize, general
    }

    /// The panes of the editor sheet, in the order they are shown.
    public enum Tab: String, Hashable, Sendable, CaseIterable {
        case general, login, appearance, terminal, ai, advanced
    }

    public let id = UUID()
    /// The id the host has or will have; jump host candidates exclude it.
    public let hostID: UUID
    public let isNew: Bool

    public var label = "" { didSet { clearError(.name) } }
    public var hostname = "" { didSet { clearError(.address) } }
    public var portText = "22" { didSet { clearError(.port) } }
    public var folderID: UUID? {
        didSet {
            clearError(.folder)
            if folderID != oldValue { sectionID = nil }
        }
    }
    /// A section of `folderID`, or nil. Choosing another folder clears it.
    public var sectionID: UUID? { didSet { clearError(.folder) } }
    public var color: HostColor
    public var symbol: HostSymbol = Presentation.defaultHostSymbol
    public var jumpHostID: UUID? { didSet { clearError(.jumpHost) } }
    public var username = "" { didSet { clearError(.username) } }
    public var authMethod: HostAuthMethod = .ask {
        didSet {
            clearError(.key)
            clearError(.password)
        }
    }
    public var keyID: UUID? { didSet { clearError(.key) } }
    /// A new password typed by the user. Empty keeps the saved one.
    public var newPassword = "" {
        didSet {
            clearError(.password)
            if !newPassword.isEmpty { removesSavedPassword = false }
        }
    }
    /// True while the host has a password in the Keychain that the draft keeps.
    public var hasSavedPassword: Bool { savedPassword && !removesSavedPassword }
    public var removesSavedPassword = false
    /// True for a copy of a host whose saved password was not copied, until it gets one.
    public var isCopyWithoutPassword: Bool {
        !savedPassword && environment.library.copiesWithoutPassword.contains(hostID)
    }
    /// True while the draft removes a password the host has in the Keychain; Save removes it.
    public var isRemovingSavedPassword: Bool { savedPassword && removesSavedPassword }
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
    private var savedPassword = false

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
            if let user = address.user { username = user }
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
        sectionID = host.sectionID
        color = Presentation.color(tint: host.tint, id: host.id)
        symbol = host.symbol.map(HostSymbolCoding.decode) ?? Presentation.defaultHostSymbol
        jumpHostID = host.jumpHostID
        username = host.username
        authMethod = host.authMethod
        keyID = host.keyID
        savedPassword = host.hasPassword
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

    /// The sections the draft's folder offers; empty without a folder.
    public var sections: [FolderSectionSnapshot] { library.folder(folderID)?.sections ?? [] }

    /// Hosts that can be the jump host without forming a cycle.
    public var jumpHostCandidates: [HostSnapshot] {
        let links = library.hosts.map { (id: $0.id, jumpHostID: $0.jumpHostID) }
        return library.hosts.filter { candidate in
            candidate.id != hostID
                && (try? StoreValidation.jumpHost(hostID: hostID, jumpHostID: candidate.id, links: links)) != nil
        }
    }

    public func error(_ field: Field) -> StoreError? { errors[field] }

    /// Moves to the tab `offset` places away in tab order, stopping at the first and last.
    public func moveTab(by offset: Int) {
        let tabs = Tab.allCases
        guard let index = tabs.firstIndex(of: tab) else { return }
        tab = tabs[min(max(index + offset, 0), tabs.count - 1)]
    }

    public func hasErrors(on tab: Tab) -> Bool {
        errors.keys.contains { Self.tab(for: $0) == tab }
    }

    /// The tab that shows the field, or nil for an error shown under the tabs.
    public static func tab(for field: Field) -> Tab? {
        switch field {
        case .name, .address, .port, .folder, .jumpHost: .general
        case .username, .key, .password: .login
        case .fontSize: .terminal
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
        do { try StoreValidation.username(username) } catch { found[.username] = StoreError.invalidUsername }
        if authMethod == .key, library.key(keyID) == nil { found[.key] = StoreError.unknownKey }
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
        let draft = draft(port: port, fontSize: fontSize, tint: tint, symbol: storedSymbol)
        do {
            let saved: HostSnapshot
            if isNew {
                saved = try await environment.hosts.create(NewHost(id: hostID, draft))
            } else {
                let original = self.original ?? draft
                saved = try await HostEdit.modify(hostID, in: environment.hosts) { current in
                    // Merged field by field, a login picked for one address could be sent to another.
                    let stored = Endpoint(current), loaded = Endpoint(original), drafted = Endpoint(draft)
                    let changesLogin = drafted != loaded || draft.password != .keep
                    if stored != loaded, changesLogin, drafted != stored { throw EndpointConflict(stored: stored) }
                    current.apply(draft, changedSince: original)
                }
                self.original = draft
                self.original?.password = .keep
            }
            savedPassword = saved.hasPassword
            removesSavedPassword = false
            newPassword = ""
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

    /// The loaded host with the form written over it, so a field without a control keeps its value.
    private func draft(port: Int, fontSize: Double?, tint: TintName?, symbol: String?) -> HostEdit {
        var draft = original ?? HostEdit(label: label, hostname: hostname)
        draft.label = label
        draft.hostname = hostname
        draft.port = port
        draft.folderID = folderID
        draft.sectionID = sectionID
        draft.username = username
        draft.authMethod = authMethod
        draft.keyID = authMethod == .key ? keyID : nil
        draft.password = passwordChange
        draft.jumpHostID = jumpHostID
        draft.symbol = symbol
        draft.tint = tint
        draft.paletteID = palette?.identifier
        draft.fontFamily = fontFamily
        draft.fontSize = fontSize
        draft.startupCommand = startupCommand
        draft.aiVisible = aiVisible
        draft.aiConfirmation = aiConfirmation
        draft.aiTab = aiTab
        return draft
    }

    private var passwordChange: HostPasswordChange {
        guard authMethod == .password else { return .keep }
        if !newPassword.isEmpty { return .set(newPassword) }
        return removesSavedPassword ? .remove : .keep
    }

    /// Takes the stored value of every endpoint field the user has not changed.
    private func adopt(_ stored: Endpoint) {
        guard var loaded = original else { return }
        if hostname == loaded.hostname { hostname = stored.hostname }
        if Int(portText.trimmingCharacters(in: .whitespaces)) == loaded.port { portText = String(stored.port) }
        if username == loaded.username { username = stored.username }
        if authMethod == loaded.authMethod { authMethod = stored.authMethod }
        if keyID == loaded.keyID { keyID = stored.keyID }
        loaded.hostname = stored.hostname
        loaded.port = stored.port
        loaded.username = stored.username
        loaded.authMethod = stored.authMethod
        loaded.keyID = stored.keyID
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
        case .unknownFolder, .folderKindMismatch, .unknownSection: .folder
        case .unknownKey: .key
        case .secretRequired, .secretNotAllowed: .password
        case .invalidFontSize: .fontSize
        default: .general
        }
    }
}

/// The fields that decide where a host connects and which login it sends there.
private struct Endpoint: Equatable, Sendable {
    let hostname: String
    let port: Int
    let username: String
    let authMethod: HostAuthMethod
    let keyID: UUID?

    init(_ edit: HostEdit) {
        hostname = edit.hostname
        port = edit.port
        username = edit.username
        authMethod = edit.authMethod
        keyID = edit.keyID
    }
}

private struct EndpointConflict: Error {
    let stored: Endpoint
}
