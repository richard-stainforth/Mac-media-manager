import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLiteValue: Sendable, Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

public enum SQLiteError: Error, LocalizedError, Sendable, Equatable, CustomStringConvertible {
    case openFailed(path: String, code: Int32, message: String)
    case closed
    case prepareFailed(sql: String, code: Int32, message: String)
    case bindFailed(index: Int32, code: Int32, message: String)
    case executionFailed(sql: String, code: Int32, message: String)
    case columnTypeMismatch(column: String, expected: String, actual: SQLiteValue)
    case missingColumn(column: String)
    case transactionFailed(message: String)

    public var errorDescription: String? {
        description
    }

    public var description: String {
        switch self {
        case let .openFailed(path, code, message):
            return "Failed to open SQLite database at '\(path)' (code \(code)): \(message)"
        case .closed:
            return "SQLite database connection is closed."
        case let .prepareFailed(sql, code, message):
            return "Failed to prepare SQL statement (code \(code)): \(message) [\(sql)]"
        case let .bindFailed(index, code, message):
            return "Failed to bind SQLite parameter at index \(index) (code \(code)): \(message)"
        case let .executionFailed(sql, code, message):
            return "Failed to execute SQL statement (code \(code)): \(message) [\(sql)]"
        case let .columnTypeMismatch(column, expected, actual):
            return "SQLite column '\(column)' expected \(expected) but found \(actual)."
        case let .missingColumn(column):
            return "SQLite row is missing expected column '\(column)'."
        case let .transactionFailed(message):
            return "SQLite transaction failed: \(message)"
        }
    }
}

public struct SQLiteRow: Sendable, Equatable {
    public let values: [String: SQLiteValue]

    public init(values: [String: SQLiteValue]) {
        self.values = values
    }

    public subscript(_ column: String) -> SQLiteValue? {
        values[column]
    }

    public func int64(_ column: String) -> Int64? {
        guard let value = values[column] else { return nil }
        switch value {
        case let .integer(number):
            return number
        case let .real(number):
            return Int64(exactly: number)
        default:
            return nil
        }
    }

    public func int(_ column: String) -> Int? {
        int64(column).flatMap { Int(exactly: $0) }
    }

    public func double(_ column: String) -> Double? {
        guard let value = values[column] else { return nil }
        switch value {
        case let .real(number):
            return number
        case let .integer(number):
            return Double(number)
        default:
            return nil
        }
    }

    public func string(_ column: String) -> String? {
        guard let value = values[column], case let .text(text) = value else {
            return nil
        }
        return text
    }

    public func data(_ column: String) -> Data? {
        guard let value = values[column], case let .blob(bytes) = value else {
            return nil
        }
        return bytes
    }

    public func bool(_ column: String) -> Bool? {
        guard let number = int64(column) else { return nil }
        return number != 0
    }

    func requiredInt64(_ column: String) throws -> Int64 {
        guard let raw = values[column] else {
            throw SQLiteError.missingColumn(column: column)
        }
        guard let number = int64(column) else {
            throw SQLiteError.columnTypeMismatch(column: column, expected: "INTEGER", actual: raw)
        }
        return number
    }

    func requiredInt(_ column: String) throws -> Int {
        let number = try requiredInt64(column)
        guard let value = Int(exactly: number) else {
            throw SQLiteError.columnTypeMismatch(column: column, expected: "Int", actual: .integer(number))
        }
        return value
    }

    func requiredString(_ column: String) throws -> String {
        guard let raw = values[column] else {
            throw SQLiteError.missingColumn(column: column)
        }
        guard case let .text(text) = raw else {
            throw SQLiteError.columnTypeMismatch(column: column, expected: "TEXT", actual: raw)
        }
        return text
    }

    func requiredBool(_ column: String) throws -> Bool {
        guard let raw = values[column] else {
            throw SQLiteError.missingColumn(column: column)
        }
        guard let value = bool(column) else {
            throw SQLiteError.columnTypeMismatch(column: column, expected: "INTEGER (0/1)", actual: raw)
        }
        return value
    }
}

/// Thread-safe ISO-8601 UTC date codec (creates formatters per call to stay Swift 6 Sendable-safe).
enum SQLiteDateCodec {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func date(from string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        fractional.timeZone = TimeZone(secondsFromGMT: 0)
        if let parsed = fractional.date(from: string) {
            return parsed
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        standard.timeZone = TimeZone(secondsFromGMT: 0)
        return standard.date(from: string)
    }
}

public actor SQLiteConnection {
    @TaskLocal private static var currentTransactionToken: UUID?

    public let path: String

    private nonisolated(unsafe) var handle: OpaquePointer?
    private var activeTransactionToken: UUID?
    private var transactionDepth: Int = 0
    private var accessWaiters: [CheckedContinuation<Void, Never>] = []

    public init(path: String) throws {
        self.path = path
        let isInMemory = path == ":memory:"

        if !isInMemory && !path.isEmpty && !path.hasPrefix("file:") {
            let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parentURL.path) {
                try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
            }
        }

        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openCode = sqlite3_open_v2(path, &opened, flags, nil)
        guard openCode == SQLITE_OK, let db = opened else {
            let message = opened.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite open error"
            if let opened {
                sqlite3_close(opened)
            }
            throw SQLiteError.openFailed(path: path, code: openCode, message: message)
        }

        do {
            try Self.executeScript(on: db, sql: "PRAGMA busy_timeout = 5000;")
            if !isInMemory {
                try Self.executeScript(on: db, sql: "PRAGMA journal_mode = WAL;")
            }
            try Self.executeScript(on: db, sql: "PRAGMA foreign_keys = ON;")
        } catch {
            sqlite3_close(db)
            throw error
        }

        self.handle = db
    }

    deinit {
        if let handle {
            sqlite3_close(handle)
        }
    }

    public func close() {
        if let handle {
            sqlite3_close(handle)
            self.handle = nil
        }
        resumeAllWaiters()
    }

    public func execute(_ sql: String, bindings: [SQLiteValue] = []) async throws {
        await waitForTransactionAccess()
        let db = try requireHandle()
        try Self.execute(on: db, sql: sql, bindings: bindings)
    }

    public func executeScript(_ sql: String) async throws {
        await waitForTransactionAccess()
        let db = try requireHandle()
        try Self.executeScript(on: db, sql: sql)
    }

    public func query(_ sql: String, bindings: [SQLiteValue] = []) async throws -> [SQLiteRow] {
        await waitForTransactionAccess()
        let db = try requireHandle()
        return try Self.query(on: db, sql: sql, bindings: bindings)
    }

    public func lastInsertRowID() async throws -> Int64 {
        await waitForTransactionAccess()
        let db = try requireHandle()
        return sqlite3_last_insert_rowid(db)
    }

    public func changes() async throws -> Int {
        await waitForTransactionAccess()
        let db = try requireHandle()
        return Int(sqlite3_changes(db))
    }

    public func withTransaction<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        if let callerToken = Self.currentTransactionToken, callerToken == activeTransactionToken {
            let db = try requireHandle()
            let savepointName = "shelf_sp_\(transactionDepth + 1)"
            try Self.executeScript(on: db, sql: "SAVEPOINT \(savepointName);")
            transactionDepth += 1
            do {
                let result = try await operation()
                let postDB = try requireHandle()
                try Self.executeScript(on: postDB, sql: "RELEASE SAVEPOINT \(savepointName);")
                transactionDepth -= 1
                return result
            } catch {
                if let rollbackDB = handle {
                    try? Self.executeScript(on: rollbackDB, sql: "ROLLBACK TO SAVEPOINT \(savepointName);")
                    try? Self.executeScript(on: rollbackDB, sql: "RELEASE SAVEPOINT \(savepointName);")
                }
                transactionDepth -= 1
                throw error
            }
        }

        await waitForTransactionAccess()
        let db = try requireHandle()
        let token = UUID()
        activeTransactionToken = token
        transactionDepth = 0

        do {
            try Self.executeScript(on: db, sql: "BEGIN IMMEDIATE;")
        } catch {
            activeTransactionToken = nil
            resumeAllWaiters()
            throw error
        }

        defer {
            activeTransactionToken = nil
            transactionDepth = 0
            resumeAllWaiters()
        }

        do {
            let result = try await Self.$currentTransactionToken.withValue(token) {
                try await operation()
            }
            let commitDB = try requireHandle()
            try Self.executeScript(on: commitDB, sql: "COMMIT;")
            return result
        } catch {
            if let rollbackDB = handle, sqlite3_get_autocommit(rollbackDB) == 0 {
                try? Self.executeScript(on: rollbackDB, sql: "ROLLBACK;")
            }
            throw error
        }
    }

    private func waitForTransactionAccess() async {
        while let owner = activeTransactionToken, owner != Self.currentTransactionToken {
            await withCheckedContinuation { continuation in
                accessWaiters.append(continuation)
            }
        }
    }

    private func resumeAllWaiters() {
        guard !accessWaiters.isEmpty else { return }
        let waiters = accessWaiters
        accessWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func requireHandle() throws -> OpaquePointer {
        guard let handle else {
            throw SQLiteError.closed
        }
        return handle
    }

    private static func lastErrorMessage(on db: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(db))
    }

    private static func executeScript(on db: OpaquePointer, sql: String) throws {
        var errorMessagePointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorMessagePointer)
        if rc != SQLITE_OK {
            let message: String
            if let ptr = errorMessagePointer {
                message = String(cString: ptr)
                sqlite3_free(ptr)
            } else {
                message = lastErrorMessage(on: db)
            }
            throw SQLiteError.executionFailed(sql: sql, code: rc, message: message)
        }
    }

    private static func prepare(on db: OpaquePointer, sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard rc == SQLITE_OK, let prepared = statement else {
            if let statement {
                sqlite3_finalize(statement)
            }
            throw SQLiteError.prepareFailed(sql: sql, code: rc, message: lastErrorMessage(on: db))
        }
        return prepared
    }

    private static func bind(_ value: SQLiteValue, at index: Int32, on db: OpaquePointer, to statement: OpaquePointer) throws {
        let rc: Int32
        switch value {
        case .null:
            rc = sqlite3_bind_null(statement, index)
        case let .integer(number):
            rc = sqlite3_bind_int64(statement, index, number)
        case let .real(number):
            rc = sqlite3_bind_double(statement, index, number)
        case let .text(text):
            let bytes = Array(text.utf8)
            rc = bytes.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress, !buffer.isEmpty {
                    let cBytes = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
                    return sqlite3_bind_text(statement, index, cBytes, Int32(buffer.count), sqliteTransient)
                }
                return sqlite3_bind_text(statement, index, "", 0, sqliteTransient)
            }
        case let .blob(data):
            rc = data.withUnsafeBytes { rawBuffer in
                if let base = rawBuffer.baseAddress, !rawBuffer.isEmpty {
                    return sqlite3_bind_blob(statement, index, base, Int32(rawBuffer.count), sqliteTransient)
                }
                return sqlite3_bind_zeroblob(statement, index, 0)
            }
        }
        guard rc == SQLITE_OK else {
            throw SQLiteError.bindFailed(index: index, code: rc, message: lastErrorMessage(on: db))
        }
    }

    private static func execute(on db: OpaquePointer, sql: String, bindings: [SQLiteValue]) throws {
        let statement = try prepare(on: db, sql: sql)
        defer { sqlite3_finalize(statement) }

        for (offset, value) in bindings.enumerated() {
            try bind(value, at: Int32(offset + 1), on: db, to: statement)
        }

        let rc = sqlite3_step(statement)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw SQLiteError.executionFailed(sql: sql, code: rc, message: lastErrorMessage(on: db))
        }
    }

    private static func query(on db: OpaquePointer, sql: String, bindings: [SQLiteValue]) throws -> [SQLiteRow] {
        let statement = try prepare(on: db, sql: sql)
        defer { sqlite3_finalize(statement) }

        for (offset, value) in bindings.enumerated() {
            try bind(value, at: Int32(offset + 1), on: db, to: statement)
        }

        let columnCount = sqlite3_column_count(statement)
        let columnNames: [String] = (0..<columnCount).map { col in
            if let namePtr = sqlite3_column_name(statement, col) {
                return String(cString: namePtr)
            }
            return "column_\(col)"
        }

        var rows: [SQLiteRow] = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_ROW {
                var rowValues: [String: SQLiteValue] = [:]
                rowValues.reserveCapacity(Int(columnCount))
                for col in 0..<columnCount {
                    rowValues[columnNames[Int(col)]] = readValue(from: statement, column: col)
                }
                rows.append(SQLiteRow(values: rowValues))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw SQLiteError.executionFailed(sql: sql, code: rc, message: lastErrorMessage(on: db))
            }
        }
        return rows
    }

    private static func readValue(from statement: OpaquePointer, column: Int32) -> SQLiteValue {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL:
            return .null
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT:
            let byteCount = Int(sqlite3_column_bytes(statement, column))
            if byteCount > 0, let textPtr = sqlite3_column_text(statement, column) {
                let buffer = UnsafeBufferPointer(start: textPtr, count: byteCount)
                return .text(String(decoding: buffer, as: UTF8.self))
            }
            return .text("")
        case SQLITE_BLOB:
            let byteCount = Int(sqlite3_column_bytes(statement, column))
            if byteCount > 0, let blobPtr = sqlite3_column_blob(statement, column) {
                return .blob(Data(bytes: blobPtr, count: byteCount))
            }
            return .blob(Data())
        default:
            return .null
        }
    }
}
