import Foundation
import Security

@testable import TermosStore

/// A keychain in memory. Records every query and can answer chosen calls with a chosen status.
final class FakeKeychainClient: KeychainClient, @unchecked Sendable {
    enum Operation: Hashable {
        case add, update, copyData, copyAttributes, delete, deleteByReference
    }

    struct Item {
        var data: Data
        var created: Date
        var attributes: [String: Any]
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]
    private var forced: [Operation: OSStatus] = [:]
    private(set) var queries: [[String: Any]] = []

    private func key(service: String, account: String) -> String { "\(service)\u{0}\(account)" }

    func seed(service: String, account: String, value: String) {
        lock.lock()
        items[key(service: service, account: account)] = Item(data: Data(value.utf8), created: Date(), attributes: [:])
        lock.unlock()
    }

    func answer(_ operation: Operation, with status: OSStatus?) {
        lock.lock()
        forced[operation] = status
        lock.unlock()
    }

    func storedValue(service: String, account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return items[key(service: service, account: account)].map { String(decoding: $0.data, as: UTF8.self) }
    }

    func storedAttributes(service: String, account: String) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return items[key(service: service, account: account)]?.attributes
    }

    var itemCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }

    var recordedQueries: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return queries
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        queries.append(attributes)
        if let status = forced[.add] { return status }
        let k = key(service: attributes[kSecAttrService as String] as! String, account: attributes[kSecAttrAccount as String] as! String)
        if items[k] != nil { return errSecDuplicateItem }
        items[k] = Item(data: attributes[kSecValueData as String] as! Data, created: Date(), attributes: attributes)
        return errSecSuccess
    }

    func update(_ query: [String: Any], with attributes: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        queries.append(query)
        if let status = forced[.update] { return status }
        let k = key(service: query[kSecAttrService as String] as! String, account: query[kSecAttrAccount as String] as! String)
        guard var item = items[k] else { return errSecItemNotFound }
        item.data = attributes[kSecValueData as String] as! Data
        items[k] = item
        return errSecSuccess
    }

    func copy(_ query: [String: Any]) -> (status: OSStatus, result: Any?) {
        lock.lock()
        defer { lock.unlock() }
        queries.append(query)
        let wantsData = query[kSecReturnData as String] as? Bool == true
        if let status = forced[wantsData ? .copyData : .copyAttributes] { return (status, nil) }
        let service = query[kSecAttrService as String] as! String
        if let account = query[kSecAttrAccount as String] as? String {
            guard let item = items[key(service: service, account: account)] else { return (errSecItemNotFound, nil) }
            if wantsData { return (errSecSuccess, item.data) }
            return (errSecSuccess, [kSecAttrAccount as String: account, kSecAttrCreationDate as String: item.created])
        }
        let matches = items.filter { $0.key.hasPrefix(service + "\u{0}") }
        guard !matches.isEmpty else { return (errSecItemNotFound, nil) }
        let rows: [[String: Any]] = matches.map { entry in
            [kSecAttrAccount as String: String(entry.key.dropFirst(service.count + 1)), kSecAttrCreationDate as String: entry.value.created]
        }
        return (errSecSuccess, rows)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        remove(query, as: .delete)
    }

    func deleteByReference(_ query: [String: Any]) -> OSStatus {
        remove(query, as: .deleteByReference)
    }

    private func remove(_ query: [String: Any], as operation: Operation) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        queries.append(query)
        if let status = forced[operation] { return status }
        let k = key(service: query[kSecAttrService as String] as! String, account: query[kSecAttrAccount as String] as! String)
        return items.removeValue(forKey: k) == nil ? errSecItemNotFound : errSecSuccess
    }
}
