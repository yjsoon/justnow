import Foundation
import SQLite3

enum HeldSQLiteReaderError: Error {
    case couldNotRead(String)
}

/// A second, read-only connection with a query left in flight, the way
/// another process reading a store holds its snapshot. Until `release()`,
/// JustNow's own connection cannot truncate that database's WAL.
nonisolated final class HeldSQLiteReader: @unchecked Sendable {
    private var connection: OpaquePointer?
    private var statement: OpaquePointer?

    /// `sql` must return at least one row.
    init(databaseURL: URL, sql: String) throws {
        guard sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            release()
            throw HeldSQLiteReaderError.couldNotRead(sql)
        }
    }

    deinit {
        release()
    }

    func release() {
        sqlite3_finalize(statement)
        statement = nil
        sqlite3_close(connection)
        connection = nil
    }
}

/// Looks at a SQLite store's files from outside JustNow's connection.
nonisolated enum SQLiteStoreFiles {
    /// Which of the database file and its WAL still contain `marker`.
    static func filesContaining(_ marker: String, databaseURL: URL) -> [String] {
        ["", "-wal"].compactMap { suffix in
            let url = URL(fileURLWithPath: databaseURL.path + suffix)
            guard let bytes = try? Data(contentsOf: url),
                  bytes.range(of: Data(marker.utf8)) != nil else { return nil }
            return url.lastPathComponent
        }
    }

    static func walByteCount(databaseURL: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: databaseURL.path + "-wal")
        return (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// The first column of the first row of `sql`, or nil when it returns no row.
    static func text(_ sql: String, databaseURL: URL) throws -> String? {
        var connection: OpaquePointer?
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(connection)
        }
        guard sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
            throw HeldSQLiteReaderError.couldNotRead(sql)
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return sqlite3_column_text(statement, 0).map { String(cString: $0) }
        case SQLITE_DONE:
            return nil
        default:
            throw HeldSQLiteReaderError.couldNotRead(sql)
        }
    }

    /// Copies a storage directory as a killed app leaves it: the databases
    /// and their WALs as they are on disk, with no connection closed cleanly.
    static func killedAppCopy(of directory: URL) throws -> URL {
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("KilledAppCopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: directory, to: copy)
        for name in try FileManager.default.contentsOfDirectory(atPath: copy.path) where name.hasSuffix("-shm") {
            try FileManager.default.removeItem(at: copy.appendingPathComponent(name))
        }
        return copy
    }
}
