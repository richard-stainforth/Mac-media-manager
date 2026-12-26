import Foundation

public enum SettingsRepositoryError: Error, Sendable, Equatable, CustomStringConvertible {
    case secretKeyDisallowed(key: String)

    public var description: String {
        switch self {
        case let .secretKeyDisallowed(key):
            return "Setting key '\(key)' is disallowed in SQLite; store secrets exclusively in macOS Keychain."
        }
    }
}

public struct SettingsRepository: Sendable {
    private static let disallowedKeySubstrings = ["api_key", "secret", "token", "password"]

    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    public func load() async throws -> AppSettings {
        let rows = try await connection.query("SELECT key, value FROM settings;")
        var map: [String: String] = [:]
        map.reserveCapacity(rows.count)
        for row in rows {
            if let key = row.string("key"), let value = row.string("value") {
                map[key] = value
            }
        }

        var settings = AppSettings()

        if let rawSize = map[AppSettings.minimumFeatureSizeKey],
           let parsedSize = Int64(rawSize),
           parsedSize >= 0 {
            settings.minimumFeatureSizeBytes = parsedSize
        }
        if let rawWriteTMDB = map[AppSettings.writeTMDBIDKey],
           let parsed = Self.parseBool(rawWriteTMDB) {
            settings.writeTMDBID = parsed
        }
        if let rawDownloadPosters = map[AppSettings.downloadPostersKey],
           let parsed = Self.parseBool(rawDownloadPosters) {
            settings.downloadPosters = parsed
        }
        if let rawMode = map[AppSettings.defaultApplyModeKey],
           rawMode == "move" || rawMode == "copy" {
            settings.defaultApplyMode = rawMode
        }

        return settings
    }

    public func save(_ settings: AppSettings) async throws {
        let sanitizedSize = max(0, settings.minimumFeatureSizeBytes)
        let sanitizedMode = settings.defaultApplyMode == "copy" ? "copy" : "move"
        let now = SQLiteDateCodec.string(from: Date())

        let pairs: [(String, String)] = [
            (AppSettings.minimumFeatureSizeKey, String(sanitizedSize)),
            (AppSettings.writeTMDBIDKey, settings.writeTMDBID ? "true" : "false"),
            (AppSettings.downloadPostersKey, settings.downloadPosters ? "true" : "false"),
            (AppSettings.defaultApplyModeKey, sanitizedMode)
        ]

        try await connection.withTransaction {
            for (key, value) in pairs {
                try Self.validateKey(key)
                try await connection.execute(
                    """
                    INSERT INTO settings (key, value, updated_at)
                    VALUES (?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET
                        value = excluded.value,
                        updated_at = excluded.updated_at;
                    """,
                    bindings: [.text(key), .text(value), .text(now)]
                )
            }
        }
    }

    public func getValue(forKey key: String) async throws -> String? {
        try Self.validateKey(key)
        let rows = try await connection.query(
            "SELECT value FROM settings WHERE key = ?;",
            bindings: [.text(key)]
        )
        return rows.first?.string("value")
    }

    public func setValue(_ value: String, forKey key: String) async throws {
        try Self.validateKey(key)
        let now = SQLiteDateCodec.string(from: Date())
        try await connection.execute(
            """
            INSERT INTO settings (key, value, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET
                value = excluded.value,
                updated_at = excluded.updated_at;
            """,
            bindings: [.text(key), .text(value), .text(now)]
        )
    }

    private static func validateKey(_ key: String) throws {
        let lower = key.lowercased()
        for substring in disallowedKeySubstrings where lower.contains(substring) {
            throw SettingsRepositoryError.secretKeyDisallowed(key: key)
        }
    }

    private static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1":
            return true
        case "false", "0":
            return false
        default:
            return nil
        }
    }
}
