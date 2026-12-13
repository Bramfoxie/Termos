import Foundation
import Observation
import TermosDesign
import TermosStore

/// The draft behind the folder editor, for host folders and forward folders alike.
@MainActor
@Observable
public final class FolderEditorModel: Identifiable {
    public let id = UUID()
    public let folderID: UUID
    public let kind: FolderKind
    public let isNew: Bool

    public var name = "" {
        didSet { if error != nil { error = nil } }
    }
    public var symbol: String = Presentation.defaultFolderSymbol
    public var color: HostColor
    public private(set) var error: StoreError?

    @ObservationIgnored private let environment: AppEnvironment

    public init(newOf kind: FolderKind, environment: AppEnvironment) {
        self.environment = environment
        folderID = UUID()
        self.kind = kind
        isNew = true
        color = Presentation.defaultColor(for: folderID)
    }

    public init(editing folder: FolderSnapshot, environment: AppEnvironment) {
        self.environment = environment
        folderID = folder.id
        kind = folder.kind
        isNew = false
        name = folder.name
        symbol = folder.symbol
        color = Presentation.folderColor(folder, decorations: environment.decorations)
    }

    /// Hosts or forwards in the folder; they stay when the folder is deleted.
    public var memberCount: Int {
        switch kind {
        case .hosts: environment.library.hosts.filter { $0.folderID == folderID }.count
        case .forwards: environment.library.forwards.filter { $0.folderID == folderID }.count
        }
    }

    @discardableResult
    public func save() async -> FolderSnapshot? {
        do {
            try StoreValidation.label(name)
        } catch {
            self.error = .emptyLabel
            return nil
        }
        do {
            let saved: FolderSnapshot
            if isNew {
                saved = try await environment.folders.create(NewFolder(id: folderID, name: name, symbol: symbol, kind: kind))
            } else {
                saved = try await environment.folders.update(folderID, FolderEdit(name: name, symbol: symbol))
            }
            environment.decorations.setColor(color, forFolder: saved.id)
            await environment.library.reload()
            error = nil
            return saved
        } catch let error as StoreError {
            self.error = error
            return nil
        } catch {
            self.error = .saveFailed
            return nil
        }
    }
}
