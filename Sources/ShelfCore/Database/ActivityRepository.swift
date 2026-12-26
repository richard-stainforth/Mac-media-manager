import Foundation

public struct ActivityRepository: Sendable {
    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    public func append(
        level: ActivityLevel,
        category: ActivityCategory,
        message: String,
        detail: String? = nil,
        at date: Date = Date()
    ) async throws -> ActivityEntry {
        let timestamp = SQLiteDateCodec.string(from: date)
        let id = try await connection.withTransaction {
            try await connection.execute(
                """
                INSERT INTO activity_log (level, category, message, detail, created_at)
                VALUES (?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(level.rawValue),
                    .text(category.rawValue),
                    .text(message),
                    detail.map { .text($0) } ?? .null,
                    .text(timestamp)
                ]
            )
            return try await connection.lastInsertRowID()
        }

        return ActivityEntry(
            id: id,
            level: level,
            category: category,
            message: message,
            detail: detail,
            createdAt: date
        )
    }

    public func fetchRecent(limit: Int = 200) async throws -> [ActivityEntry] {
        guard limit > 0 else { return [] }
        let rows = try await connection.query(
            """
            SELECT id, level, category, message, detail, created_at
            FROM activity_log
            ORDER BY created_at DESC, id DESC
            LIMIT ?;
            """,
            bindings: [.integer(Int64(limit))]
        )
        return try rows.map(Self.decode)
    }

    private static func decode(_ row: SQLiteRow) throws -> ActivityEntry {
        let levelRaw = try row.requiredString("level")
        guard let level = ActivityLevel(rawValue: levelRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "level", expected: "ActivityLevel", actual: .text(levelRaw))
        }
        let categoryRaw = try row.requiredString("category")
        guard let category = ActivityCategory(rawValue: categoryRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "category", expected: "ActivityCategory", actual: .text(categoryRaw))
        }
        let createdRaw = try row.requiredString("created_at")
        guard let createdAt = SQLiteDateCodec.date(from: createdRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "created_at", expected: "ISO-8601 date", actual: .text(createdRaw))
        }

        return ActivityEntry(
            id: try row.requiredInt64("id"),
            level: level,
            category: category,
            message: try row.requiredString("message"),
            detail: row.string("detail"),
            createdAt: createdAt
        )
    }
}
