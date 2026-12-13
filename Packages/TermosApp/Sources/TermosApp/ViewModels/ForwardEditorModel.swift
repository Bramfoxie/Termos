import Foundation
import Observation
import TermosDesign
import TermosStore

/// The draft behind the forward editor: a named set of local, remote or dynamic rules
/// through one host.
@MainActor
@Observable
public final class ForwardEditorModel: Identifiable {
    public enum Field: Hashable, Sendable {
        case name, host, folder, general
    }

    public enum RuleField: Hashable, Sendable {
        case bindAddress, listenPort, destinationHost, destinationPort
    }

    public struct RuleDraft: Identifiable, Equatable, Sendable {
        public var id = UUID()
        public var bindAddress = "127.0.0.1"
        public var listenPort = ""
        public var destinationHost = "localhost"
        public var destinationPort = ""
    }

    public let id = UUID()
    public let forwardID: UUID
    public let isNew: Bool

    public var name = "" { didSet { clearError(.name) } }
    public var kind: ForwardKind = .local {
        didSet { if kind != oldValue { ruleErrors = [:] } }
    }
    public var hostID: UUID? { didSet { clearError(.host) } }
    public var folderID: UUID? { didSet { clearError(.folder) } }
    public var rules: [RuleDraft] = [RuleDraft()] {
        didSet { clearChangedRuleErrors(from: oldValue) }
    }
    public var enabled = false
    public var autoStart: AutoStartPolicy = .followGlobal
    public var color: HostColor

    public private(set) var errors: [Field: StoreError] = [:]
    public private(set) var ruleErrors: [UUID: [RuleField: StoreError]] = [:]

    @ObservationIgnored private let environment: AppEnvironment

    public init(newIn folder: UUID?, environment: AppEnvironment) {
        self.environment = environment
        forwardID = UUID()
        isNew = true
        folderID = folder
        hostID = environment.library.hosts.first?.id
        color = Presentation.defaultColor(for: forwardID)
    }

    public init(editing forward: ForwardSnapshot, environment: AppEnvironment) {
        self.environment = environment
        forwardID = forward.id
        isNew = false
        name = forward.name
        kind = forward.kind
        hostID = forward.hostID
        folderID = forward.folderID
        rules = forward.rules.map {
            RuleDraft(
                id: $0.id,
                bindAddress: $0.bindAddress,
                listenPort: String($0.listenPort),
                destinationHost: $0.destinationHost ?? "",
                destinationPort: $0.destinationPort.map(String.init) ?? ""
            )
        }
        enabled = forward.enabled
        autoStart = forward.autoStart
        color = Presentation.color(tint: forward.tint, id: forward.id)
        if rules.isEmpty { rules = [RuleDraft()] }
    }

    public var usesDestination: Bool { kind != .dynamic }

    public func error(_ field: Field) -> StoreError? { errors[field] }

    private func clearError(_ field: Field) {
        if errors[field] != nil { errors[field] = nil }
    }

    private func clearChangedRuleErrors(from old: [RuleDraft]) {
        guard !ruleErrors.isEmpty else { return }
        let previous = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for rule in rules {
            guard let before = previous[rule.id], var fieldErrors = ruleErrors[rule.id] else { continue }
            if before.bindAddress != rule.bindAddress { fieldErrors[.bindAddress] = nil }
            if before.listenPort != rule.listenPort { fieldErrors[.listenPort] = nil }
            if before.destinationHost != rule.destinationHost { fieldErrors[.destinationHost] = nil }
            if before.destinationPort != rule.destinationPort { fieldErrors[.destinationPort] = nil }
            if fieldErrors != ruleErrors[rule.id] { ruleErrors[rule.id] = fieldErrors.isEmpty ? nil : fieldErrors }
        }
    }

    public func ruleError(_ rule: UUID, _ field: RuleField) -> StoreError? { ruleErrors[rule]?[field] }

    public func addRule() {
        var rule = RuleDraft()
        if let last = rules.last {
            rule.bindAddress = last.bindAddress
            if let port = Int(last.listenPort), port < 65_535 { rule.listenPort = String(port + 1) }
        }
        rules.append(rule)
    }

    public func removeRule(_ id: UUID) {
        guard rules.count > 1 else { return }
        rules.removeAll { $0.id == id }
        ruleErrors[id] = nil
    }

    /// Checks the draft; fills `errors` and `ruleErrors` and returns the rules to save.
    @discardableResult
    public func validate() -> [ForwardRule]? {
        var fieldErrors: [Field: StoreError] = [:]
        var perRule: [UUID: [RuleField: StoreError]] = [:]
        do { try StoreValidation.label(name) } catch { fieldErrors[.name] = .emptyLabel }
        if hostID == nil || environment.library.host(hostID) == nil { fieldErrors[.host] = .unknownHost }

        var built: [ForwardRule] = []
        for draft in rules {
            var problems: [RuleField: StoreError] = [:]
            let listen = Int(draft.listenPort.trimmingCharacters(in: .whitespaces))
            let serverPicksPort = kind == .remote && listen == 0
            if !serverPicksPort, listen.flatMap({ try? StoreValidation.port($0) }) == nil { problems[.listenPort] = .invalidPort }
            if (try? StoreValidation.bindAddress(draft.bindAddress)) == nil { problems[.bindAddress] = .invalidBindAddress }
            var destinationPort: Int?
            if usesDestination {
                if draft.destinationHost.trimmingCharacters(in: .whitespaces).isEmpty {
                    problems[.destinationHost] = .incompleteRule
                } else if (try? StoreValidation.hostname(draft.destinationHost)) == nil {
                    problems[.destinationHost] = .invalidHostname
                }
                destinationPort = Int(draft.destinationPort.trimmingCharacters(in: .whitespaces))
                if destinationPort.flatMap({ try? StoreValidation.port($0) }) == nil { problems[.destinationPort] = .invalidPort }
            }
            if problems.isEmpty, let listen {
                let rule = ForwardRule(
                    id: draft.id,
                    bindAddress: draft.bindAddress,
                    listenPort: listen,
                    destinationHost: usesDestination ? draft.destinationHost : nil,
                    destinationPort: usesDestination ? destinationPort : nil
                )
                if let normalized = try? StoreValidation.rule(rule, kind: kind) {
                    if built.contains(where: { (try? StoreValidation.rules([$0, normalized], kind: kind)) == nil }) {
                        problems[.listenPort] = .duplicateListenPort
                    } else {
                        built.append(normalized)
                    }
                }
            }
            if !problems.isEmpty { perRule[draft.id] = problems }
        }
        errors = fieldErrors
        ruleErrors = perRule
        guard fieldErrors.isEmpty, perRule.isEmpty else { return nil }
        return built
    }

    @discardableResult
    public func save() async -> ForwardSnapshot? {
        guard let rules = validate(), let hostID else { return nil }
        let tint = Presentation.tint(for: color)
        do {
            let saved: ForwardSnapshot
            if isNew {
                saved = try await environment.forwards.create(NewForward(
                    id: forwardID, name: name, hostID: hostID, folderID: folderID, kind: kind,
                    rules: rules, enabled: enabled, autoStart: autoStart, tint: tint
                ))
            } else {
                saved = try await environment.forwards.update(forwardID, ForwardEdit(
                    name: name, hostID: hostID, folderID: folderID, kind: kind,
                    rules: rules, enabled: enabled, autoStart: autoStart, tint: tint
                ))
            }
            environment.sessions.forwards.intentChanged(saved)
            await environment.library.reload()
            return saved
        } catch let error as StoreError {
            switch error {
            case .emptyLabel: errors = [.name: error]
            case .unknownHost: errors = [.host: error]
            case .unknownFolder, .folderKindMismatch: errors = [.folder: error]
            default: errors = [.general: error]
            }
            return nil
        } catch {
            errors = [.general: .saveFailed]
            return nil
        }
    }
}
