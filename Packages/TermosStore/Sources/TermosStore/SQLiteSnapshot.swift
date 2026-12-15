import Foundation
import SQLite3

/// A consistent copy of an SQLite database, taken while other connections may write.
enum SQLiteSnapshot {
    struct Failure: Error {}

    /// Writes a single-file copy of `source` to `destination`, which must not exist, and checks it.
    static func copy(from source: URL, to destination: URL) throws {
        try write(from: source, to: destination)
        // Left by the WAL-mode header of the copy before it was switched to a rollback journal.
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: destination.path + suffix)
        }
    }

    private static func write(from source: URL, to destination: URL) throws {
        let input = try open(source, flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close_v2(input) }
        let output = try open(destination, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { sqlite3_close_v2(output) }
        guard let backup = sqlite3_backup_init(output, "main", input, "main") else { throw Failure() }
        let step = sqlite3_backup_step(backup, -1)
        guard sqlite3_backup_finish(backup) == SQLITE_OK, step == SQLITE_DONE else { throw Failure() }
        // The copied header keeps WAL mode; the copy must stand alone without a -wal file.
        guard try strings(output, "PRAGMA journal_mode=DELETE") == ["delete"],
              try strings(output, "PRAGMA integrity_check") == ["ok"]
        else { throw Failure() }
        let tables = try strings(input, "SELECT name FROM sqlite_master WHERE type = 'table'")
        for table in tables {
            let count = "SELECT count(*) FROM \"\(table.replacingOccurrences(of: "\"", with: "\"\""))\""
            guard try strings(input, count) == strings(output, count) else { throw Failure() }
        }
    }

    private static func open(_ url: URL, flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw Failure()
        }
        sqlite3_busy_timeout(handle, 5000)
        return handle
    }

    /// The first column of every row of `sql`.
    private static func strings(_ handle: OpaquePointer, _ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure() }
        defer { sqlite3_finalize(statement) }
        var rows: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            case SQLITE_DONE:
                return rows
            default:
                throw Failure()
            }
        }
    }
}
