import CSQLite
import Foundation

enum SQLiteValue {
    case text(String)
    case integer(Int64)
}

final class SQLiteDatabase {
    private let handle: OpaquePointer

    init(url: URL) throws {
        var opened: OpaquePointer?
        let result = url.path.withCString {
            sqlite3_open_v2(
                $0,
                &opened,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                nil
            )
        }
        guard result == SQLITE_OK, let opened else {
            if let opened {
                sqlite3_close(opened)
            }
            throw SQLiteFailure(code: result)
        }
        handle = opened
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit {
        sqlite3_close(handle)
    }

    func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &message)
        defer {
            if let message {
                sqlite3_free(message)
            }
        }
        guard result == SQLITE_OK else {
            throw SQLiteFailure(code: sqlite3_extended_errcode(handle))
        }
    }

    func statement(_ sql: String, values: [SQLiteValue] = []) throws -> SQLiteStatement {
        let statement = try SQLiteStatement(database: self, sql: sql)
        for (offset, value) in values.enumerated() {
            try statement.bind(value, at: Int32(offset + 1))
        }
        return statement
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    fileprivate func check(_ result: Int32) throws {
        guard result == SQLITE_OK else {
            throw SQLiteFailure(code: sqlite3_extended_errcode(handle))
        }
    }

    fileprivate func checkStep(_ result: Int32) throws -> Bool {
        switch result {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw SQLiteFailure(code: sqlite3_extended_errcode(handle))
        }
    }
}

final class SQLiteStatement {
    private let database: SQLiteDatabase
    private let handle: OpaquePointer

    fileprivate init(database: SQLiteDatabase, sql: String) throws {
        self.database = database
        var prepared: OpaquePointer?
        let result = sql.withCString {
            sqlite3_prepare_v2(databaseHandle(database), $0, -1, &prepared, nil)
        }
        try database.check(result)
        guard let prepared else {
            throw SQLiteFailure(code: SQLITE_ERROR)
        }
        handle = prepared
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func bind(_ value: SQLiteValue, at index: Int32) throws {
        switch value {
        case .text(let string):
            let result = string.withCString {
                vault_sqlite_bind_text(handle, index, $0)
            }
            try database.check(result)
        case .integer(let integer):
            try database.check(sqlite3_bind_int64(handle, index, integer))
        }
    }

    func step() throws -> Bool {
        try database.checkStep(sqlite3_step(handle))
    }

    func text(at index: Int32) -> String? {
        guard let value = sqlite3_column_text(handle, index) else {
            return nil
        }
        return String(cString: value)
    }

    func integer(at index: Int32) -> Int64 {
        sqlite3_column_int64(handle, index)
    }
}

private func databaseHandle(_ database: SQLiteDatabase) -> OpaquePointer {
    // The statement and database share a lifetime through SQLiteStatement.database.
    database.opaqueHandle
}

extension SQLiteDatabase {
    fileprivate var opaqueHandle: OpaquePointer { handle }
}

struct SQLiteFailure: Error {
    let code: Int32

    var storageError: StorageError {
        if code == SQLITE_FULL {
            return .insufficientSpace
        }
        return .unavailable
    }
}
