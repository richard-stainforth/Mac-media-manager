import Foundation

public struct TMDBCache: Sendable {
    public static let searchAndDetailsTTL: TimeInterval = 7 * 24 * 3600
    public static let tvSeasonTTL: TimeInterval = 30 * 24 * 3600

    private let connection: SQLiteConnection
    private let now: @Sendable () -> Date

    public init(connection: SQLiteConnection, now: @escaping @Sendable () -> Date = { Date() }) {
        self.connection = connection
        self.now = now
    }

    /// Produces a deterministic cache key with `api_key` stripped and remaining query parameters sorted.
    public static func sanitisedCacheKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return NetworkPolicy.redact(url.absoluteString)
        }

        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.user = nil
        components.password = nil
        components.fragment = nil

        if let queryItems = components.queryItems {
            let filtered = queryItems
                .filter { $0.name.lowercased() != "api_key" }
                .sorted { lhs, rhs in
                    if lhs.name != rhs.name {
                        return lhs.name < rhs.name
                    }
                    return (lhs.value ?? "") < (rhs.value ?? "")
                }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }

        let key = components.url?.absoluteString ?? components.string ?? url.absoluteString
        return NetworkPolicy.redact(key)
    }

    public func get(cacheKey: String) async throws -> HTTPResponse? {
        let safeKey = NetworkPolicy.redact(cacheKey)
        let rows = try await connection.query(
            """
            SELECT status_code, response_body, expires_at
            FROM tmdb_cache
            WHERE cache_key = ?;
            """,
            bindings: [.text(safeKey)]
        )

        guard let row = rows.first,
              let statusCode = row.int("status_code"),
              let expiresRaw = row.string("expires_at"),
              let expiresAt = SQLiteDateCodec.date(from: expiresRaw),
              expiresAt > now() else {
            return nil
        }

        let body = row.data("response_body") ?? Data()
        return HTTPResponse(statusCode: statusCode, headers: [:], body: body)
    }

    public func put(cacheKey: String, endpoint: String, response: HTTPResponse, ttl: TimeInterval) async throws {
        let safeKey = NetworkPolicy.redact(cacheKey)
        let safeEndpoint = Self.sanitiseEndpoint(endpoint)
        let fetchedAt = now()
        let expiresAt = fetchedAt.addingTimeInterval(max(0, ttl))

        try await connection.execute(
            """
            INSERT INTO tmdb_cache (cache_key, endpoint, status_code, response_body, fetched_at, expires_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(cache_key) DO UPDATE SET
                endpoint = excluded.endpoint,
                status_code = excluded.status_code,
                response_body = excluded.response_body,
                fetched_at = excluded.fetched_at,
                expires_at = excluded.expires_at;
            """,
            bindings: [
                .text(safeKey),
                .text(safeEndpoint),
                .integer(Int64(response.statusCode)),
                .blob(response.body),
                .text(SQLiteDateCodec.string(from: fetchedAt)),
                .text(SQLiteDateCodec.string(from: expiresAt))
            ]
        )
    }

    public func purgeExpired() async throws {
        let cutoff = now()
        let rows = try await connection.query("SELECT cache_key, expires_at FROM tmdb_cache;")
        let expiredKeys: [String] = rows.compactMap { row in
            guard let key = row.string("cache_key") else { return nil }
            guard let expiresRaw = row.string("expires_at"),
                  let expiresAt = SQLiteDateCodec.date(from: expiresRaw) else {
                return key
            }
            return expiresAt <= cutoff ? key : nil
        }

        guard !expiredKeys.isEmpty else { return }

        try await connection.withTransaction {
            for key in expiredKeys {
                try await connection.execute(
                    "DELETE FROM tmdb_cache WHERE cache_key = ?;",
                    bindings: [.text(key)]
                )
            }
        }
    }

    private static func sanitiseEndpoint(_ endpoint: String) -> String {
        if let url = URL(string: endpoint),
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           components.scheme != nil || components.queryItems != nil {
            return sanitisedCacheKey(for: url)
        }
        return NetworkPolicy.redact(endpoint)
    }
}
