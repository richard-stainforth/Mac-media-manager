import Foundation

public struct LibraryRootRepository: Sendable {
    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    public func upsert(_ root: LibraryRoot) async throws -> LibraryRoot {
        let normalizedPath = Self.normalizePath(root.path)
        let lastScanned = root.lastScannedAt.map(SQLiteDateCodec.string(from:))
        let createdAt = SQLiteDateCodec.string(from: root.createdAt)
        let updatedAt = SQLiteDateCodec.string(from: root.updatedAt)

        try await connection.execute(
            """
            INSERT INTO library_roots (
                role, display_name, path, bookmark_data, bookmark_stale,
                last_scanned_at, created_at, updated_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(role, path) DO UPDATE SET
                display_name = excluded.display_name,
                bookmark_data = excluded.bookmark_data,
                bookmark_stale = excluded.bookmark_stale,
                last_scanned_at = COALESCE(excluded.last_scanned_at, library_roots.last_scanned_at),
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(root.role.rawValue),
                .text(root.displayName),
                .text(normalizedPath),
                root.bookmarkData.map { .blob($0) } ?? .null,
                .integer(root.bookmarkStale ? 1 : 0),
                lastScanned.map { .text($0) } ?? .null,
                .text(createdAt),
                .text(updatedAt)
            ]
        )

        let rows = try await connection.query(
            """
            SELECT id, role, display_name, path, bookmark_data, bookmark_stale,
                   last_scanned_at, created_at, updated_at
            FROM library_roots
            WHERE role = ? AND path = ?;
            """,
            bindings: [.text(root.role.rawValue), .text(normalizedPath)]
        )
        guard let row = rows.first else {
            throw SQLiteError.executionFailed(
                sql: "SELECT library_roots after upsert",
                code: 0,
                message: "Upserted library root could not be read back."
            )
        }
        return try Self.decode(row)
    }

    public func fetchAll() async throws -> [LibraryRoot] {
        let rows = try await connection.query(
            """
            SELECT id, role, display_name, path, bookmark_data, bookmark_stale,
                   last_scanned_at, created_at, updated_at
            FROM library_roots
            ORDER BY role ASC, path ASC, id ASC;
            """
        )
        return try rows.map(Self.decode)
    }

    public func fetch(role: LibraryRootRole) async throws -> [LibraryRoot] {
        let rows = try await connection.query(
            """
            SELECT id, role, display_name, path, bookmark_data, bookmark_stale,
                   last_scanned_at, created_at, updated_at
            FROM library_roots
            WHERE role = ?
            ORDER BY path ASC, id ASC;
            """,
            bindings: [.text(role.rawValue)]
        )
        return try rows.map(Self.decode)
    }

    public func delete(id: Int64) async throws {
        try await connection.execute(
            "DELETE FROM library_roots WHERE id = ?;",
            bindings: [.integer(id)]
        )
    }

    /// Replaces an existing root's path and bookmark in place, preserving its primary key so
    /// historical `plan_operations.destination_root_id` foreign keys remain intact while clearing
    /// stale scanned `media_items` and `companion_files` from the previous folder.
    public func replaceRoot(id: Int64, with updated: LibraryRoot) async throws -> LibraryRoot {
        let normalizedPath = Self.normalizePath(updated.path)
        let roleRaw = updated.role.rawValue
        let displayName = updated.displayName
        let bookmarkData = updated.bookmarkData
        let bookmarkStale = updated.bookmarkStale
        let updatedAt = SQLiteDateCodec.string(from: updated.updatedAt)

        return try await connection.withTransaction {
            try await connection.execute(
                "DELETE FROM media_items WHERE root_id = ?;",
                bindings: [.integer(id)]
            )
            try await connection.execute(
                "DELETE FROM companion_files WHERE root_id = ?;",
                bindings: [.integer(id)]
            )
            try await connection.execute(
                """
                UPDATE library_roots
                SET role = ?,
                    display_name = ?,
                    path = ?,
                    bookmark_data = ?,
                    bookmark_stale = ?,
                    last_scanned_at = NULL,
                    updated_at = ?
                WHERE id = ?;
                """,
                bindings: [
                    .text(roleRaw),
                    .text(displayName),
                    .text(normalizedPath),
                    bookmarkData.map { .blob($0) } ?? .null,
                    .integer(bookmarkStale ? 1 : 0),
                    .text(updatedAt),
                    .integer(id)
                ]
            )

            let rows = try await connection.query(
                """
                SELECT id, role, display_name, path, bookmark_data, bookmark_stale,
                       last_scanned_at, created_at, updated_at
                FROM library_roots
                WHERE id = ?;
                """,
                bindings: [.integer(id)]
            )
            guard let row = rows.first else {
                throw SQLiteError.executionFailed(
                    sql: "SELECT library_roots after replace",
                    code: 0,
                    message: "Replaced library root (id \(id)) could not be read back."
                )
            }
            return try Self.decode(row)
        }
    }

    public func updateBookmark(id: Int64, data: Data?, isStale: Bool) async throws {
        let now = SQLiteDateCodec.string(from: Date())
        try await connection.execute(
            """
            UPDATE library_roots
            SET bookmark_data = ?, bookmark_stale = ?, updated_at = ?
            WHERE id = ?;
            """,
            bindings: [
                data.map { .blob($0) } ?? .null,
                .integer(isStale ? 1 : 0),
                .text(now),
                .integer(id)
            ]
        )
    }

    public func updateLastScanned(id: Int64, at date: Date) async throws {
        let timestamp = SQLiteDateCodec.string(from: date)
        try await connection.execute(
            """
            UPDATE library_roots
            SET last_scanned_at = ?, updated_at = ?
            WHERE id = ?;
            """,
            bindings: [.text(timestamp), .text(timestamp), .integer(id)]
        )
    }

    /// Resolves overlapping-root precedence per SPEC.md §2:
    /// destination roots (`movies_destination`, `tv_destination`) win over `source`,
    /// and the deepest matching path wins within the same tier.
    public static func preferredRoot(
        forAbsolutePath path: String,
        among roots: [LibraryRoot]
    ) -> (preferred: LibraryRoot, coveringRoles: Set<LibraryRootRole>)? {
        let normalizedTarget = normalizePath(path)
        let matches: [(root: LibraryRoot, path: String, depth: Int)] = roots.compactMap { root in
            let rootPath = normalizePath(root.path)
            guard contains(rootPath, absolutePath: normalizedTarget) else {
                return nil
            }
            return (root: root, path: rootPath, depth: componentCount(of: rootPath))
        }

        guard !matches.isEmpty else { return nil }
        let coveringRoles = Set(matches.map(\.root.role))

        let sorted = matches.sorted { lhs, rhs in
            if lhs.root.role.isDestination != rhs.root.role.isDestination {
                return lhs.root.role.isDestination
            }
            if lhs.depth != rhs.depth {
                return lhs.depth > rhs.depth
            }
            if lhs.path.count != rhs.path.count {
                return lhs.path.count > rhs.path.count
            }
            if lhs.root.role.rawValue != rhs.root.role.rawValue {
                return lhs.root.role.rawValue < rhs.root.role.rawValue
            }
            return (lhs.root.id ?? Int64.max) < (rhs.root.id ?? Int64.max)
        }

        return (preferred: sorted[0].root, coveringRoles: coveringRoles)
    }

    private static func normalizePath(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if standardized == "/" {
            return "/"
        }
        var result = standardized
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func contains(_ rootPath: String, absolutePath: String) -> Bool {
        if rootPath == "/" {
            return absolutePath.hasPrefix("/")
        }
        return absolutePath == rootPath || absolutePath.hasPrefix(rootPath + "/")
    }

    private static func componentCount(of normalizedPath: String) -> Int {
        if normalizedPath == "/" {
            return 0
        }
        return normalizedPath.split(separator: "/").count
    }

    private static func decode(_ row: SQLiteRow) throws -> LibraryRoot {
        let roleRaw = try row.requiredString("role")
        guard let role = LibraryRootRole(rawValue: roleRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "role", expected: "LibraryRootRole", actual: .text(roleRaw))
        }
        let createdRaw = try row.requiredString("created_at")
        let updatedRaw = try row.requiredString("updated_at")
        guard let createdAt = SQLiteDateCodec.date(from: createdRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "created_at", expected: "ISO-8601 date", actual: .text(createdRaw))
        }
        guard let updatedAt = SQLiteDateCodec.date(from: updatedRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "updated_at", expected: "ISO-8601 date", actual: .text(updatedRaw))
        }
        let lastScannedAt = row.string("last_scanned_at").flatMap(SQLiteDateCodec.date(from:))

        return LibraryRoot(
            id: try row.requiredInt64("id"),
            role: role,
            displayName: try row.requiredString("display_name"),
            path: try row.requiredString("path"),
            bookmarkData: row.data("bookmark_data"),
            bookmarkStale: try row.requiredBool("bookmark_stale"),
            lastScannedAt: lastScannedAt,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}
