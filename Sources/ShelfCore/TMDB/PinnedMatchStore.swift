import Foundation

public struct PinnedMatchStore: Sendable {
    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    public func pin(_ match: PinnedMatch) async throws -> PinnedMatch {
        let pinnedAtString = SQLiteDateCodec.string(from: match.pinnedAt)
        let updatedAtString = SQLiteDateCodec.string(from: match.updatedAt)

        return try await connection.withTransaction {
            try await connection.execute(
                """
                INSERT INTO pinned_matches (
                    media_item_id, tmdb_media_type, tmdb_id, canonical_title, release_year,
                    season_number, episode_number, episode_end, episode_title, poster_path,
                    pinned_at, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(media_item_id) DO UPDATE SET
                    tmdb_media_type = excluded.tmdb_media_type,
                    tmdb_id = excluded.tmdb_id,
                    canonical_title = excluded.canonical_title,
                    release_year = excluded.release_year,
                    season_number = excluded.season_number,
                    episode_number = excluded.episode_number,
                    episode_end = excluded.episode_end,
                    episode_title = excluded.episode_title,
                    poster_path = excluded.poster_path,
                    updated_at = excluded.updated_at;
                """,
                bindings: [
                    .integer(match.mediaItemID),
                    .text(match.tmdbMediaType.rawValue),
                    .integer(Int64(match.tmdbID)),
                    .text(match.canonicalTitle),
                    match.releaseYear.map { .integer(Int64($0)) } ?? .null,
                    match.seasonNumber.map { .integer(Int64($0)) } ?? .null,
                    match.episodeNumber.map { .integer(Int64($0)) } ?? .null,
                    match.episodeEnd.map { .integer(Int64($0)) } ?? .null,
                    match.episodeTitle.map { .text($0) } ?? .null,
                    match.posterPath.map { .text($0) } ?? .null,
                    .text(pinnedAtString),
                    .text(updatedAtString)
                ]
            )

            let rows = try await connection.query(
                """
                SELECT \(Self.columns)
                FROM pinned_matches
                WHERE media_item_id = ?;
                """,
                bindings: [.integer(match.mediaItemID)]
            )
            guard let row = rows.first else {
                throw SQLiteError.executionFailed(
                    sql: "SELECT pinned_matches after upsert",
                    code: 0,
                    message: "Pinned match for media_item_id \(match.mediaItemID) could not be read back."
                )
            }
            return try Self.decode(row)
        }
    }

    public func unpin(mediaItemID: Int64) async throws {
        try await connection.execute(
            "DELETE FROM pinned_matches WHERE media_item_id = ?;",
            bindings: [.integer(mediaItemID)]
        )
    }

    public func fetchPin(forMediaItemID mediaItemID: Int64) async throws -> PinnedMatch? {
        let rows = try await connection.query(
            """
            SELECT \(Self.columns)
            FROM pinned_matches
            WHERE media_item_id = ?;
            """,
            bindings: [.integer(mediaItemID)]
        )
        return try rows.first.map(Self.decode)
    }

    public func fetchAllPins() async throws -> [PinnedMatch] {
        let rows = try await connection.query(
            """
            SELECT \(Self.columns)
            FROM pinned_matches
            ORDER BY media_item_id ASC, id ASC;
            """
        )
        return try rows.map(Self.decode)
    }

    private static let columns = """
        id, media_item_id, tmdb_media_type, tmdb_id, canonical_title, release_year,
        season_number, episode_number, episode_end, episode_title, poster_path,
        pinned_at, updated_at
        """

    private static func decode(_ row: SQLiteRow) throws -> PinnedMatch {
        let typeRaw = try row.requiredString("tmdb_media_type")
        guard let mediaType = TMDBMediaType(rawValue: typeRaw) else {
            throw SQLiteError.columnTypeMismatch(
                column: "tmdb_media_type",
                expected: "TMDBMediaType",
                actual: .text(typeRaw)
            )
        }
        let pinnedRaw = try row.requiredString("pinned_at")
        let updatedRaw = try row.requiredString("updated_at")
        guard let pinnedAt = SQLiteDateCodec.date(from: pinnedRaw) else {
            throw SQLiteError.columnTypeMismatch(
                column: "pinned_at",
                expected: "ISO-8601 date",
                actual: .text(pinnedRaw)
            )
        }
        guard let updatedAt = SQLiteDateCodec.date(from: updatedRaw) else {
            throw SQLiteError.columnTypeMismatch(
                column: "updated_at",
                expected: "ISO-8601 date",
                actual: .text(updatedRaw)
            )
        }

        return PinnedMatch(
            id: try row.requiredInt64("id"),
            mediaItemID: try row.requiredInt64("media_item_id"),
            tmdbMediaType: mediaType,
            tmdbID: try row.requiredInt("tmdb_id"),
            canonicalTitle: try row.requiredString("canonical_title"),
            releaseYear: row.int("release_year"),
            seasonNumber: row.int("season_number"),
            episodeNumber: row.int("episode_number"),
            episodeEnd: row.int("episode_end"),
            episodeTitle: row.string("episode_title"),
            posterPath: row.string("poster_path"),
            pinnedAt: pinnedAt,
            updatedAt: updatedAt
        )
    }
}
