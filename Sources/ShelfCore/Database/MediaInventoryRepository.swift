import Foundation

public enum MediaInventoryRepositoryError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidMediaCategory(FileCategory)

    public var description: String {
        switch self {
        case let .invalidMediaCategory(category):
            return "File category '\(category.rawValue)' cannot be stored in media_items."
        }
    }
}

/// Minimal persistence record for `item_matches` rows (TMDB matching workflows land in Phase 2).
public struct ItemMatchRecord: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var mediaItemID: Int64
    public var tmdbMediaType: String
    public var tmdbID: Int
    public var canonicalTitle: String
    public var releaseYear: Int?
    public var overview: String?
    public var posterPath: String?
    public var seasonNumber: Int?
    public var episodeNumber: Int?
    public var episodeEnd: Int?
    public var episodeTitle: String?
    public var matchStatus: String
    public var confidence: Double
    public var rankOrder: Int
    public var matchedAt: Date

    public init(
        id: Int64? = nil,
        mediaItemID: Int64,
        tmdbMediaType: String,
        tmdbID: Int,
        canonicalTitle: String,
        releaseYear: Int? = nil,
        overview: String? = nil,
        posterPath: String? = nil,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        episodeEnd: Int? = nil,
        episodeTitle: String? = nil,
        matchStatus: String,
        confidence: Double,
        rankOrder: Int = 0,
        matchedAt: Date = Date()
    ) {
        self.id = id
        self.mediaItemID = mediaItemID
        self.tmdbMediaType = tmdbMediaType
        self.tmdbID = tmdbID
        self.canonicalTitle = canonicalTitle
        self.releaseYear = releaseYear
        self.overview = overview
        self.posterPath = posterPath
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.episodeEnd = episodeEnd
        self.episodeTitle = episodeTitle
        self.matchStatus = matchStatus
        self.confidence = confidence
        self.rankOrder = rankOrder
        self.matchedAt = matchedAt
    }
}

public struct MediaInventoryRepository: Sendable {
    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    public func upsertMediaItems(_ items: [MediaItem]) async throws -> [MediaItem] {
        guard !items.isEmpty else { return [] }

        for item in items where !item.category.isInventoryMediaItem {
            throw MediaInventoryRepositoryError.invalidMediaCategory(item.category)
        }

        return try await connection.withTransaction {
            var persisted: [MediaItem] = []
            persisted.reserveCapacity(items.count)

            for item in items {
                let bindings = Self.mediaItemBindings(item)
                try await connection.execute(Self.upsertMediaItemSQL, bindings: bindings)

                let rows = try await connection.query(
                    """
                    SELECT \(Self.mediaItemColumns)
                    FROM media_items
                    WHERE absolute_path = ?;
                    """,
                    bindings: [.text(item.absolutePath)]
                )
                guard let row = rows.first else {
                    throw SQLiteError.executionFailed(
                        sql: "SELECT media_items after upsert",
                        code: 0,
                        message: "Upserted media item '\(item.absolutePath)' could not be read back."
                    )
                }
                var stored = try Self.decodeMediaItem(row)
                stored.coveringRoles = item.coveringRoles
                persisted.append(stored)
            }

            return persisted
        }
    }

    public func upsertCompanionFiles(_ companions: [CompanionFile]) async throws -> [CompanionFile] {
        guard !companions.isEmpty else { return [] }

        return try await connection.withTransaction {
            var persisted: [CompanionFile] = []
            persisted.reserveCapacity(companions.count)

            for companion in companions {
                try await connection.execute(
                    """
                    INSERT INTO companion_files (
                        root_id, media_item_id, absolute_path, filename, extension, kind,
                        language_code, pair_key, file_size, mtime_ns, proposed_path,
                        needs_review, is_present, last_seen_at, created_at, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(absolute_path) DO UPDATE SET
                        root_id = excluded.root_id,
                        media_item_id = excluded.media_item_id,
                        filename = excluded.filename,
                        extension = excluded.extension,
                        kind = excluded.kind,
                        language_code = excluded.language_code,
                        pair_key = excluded.pair_key,
                        file_size = excluded.file_size,
                        mtime_ns = excluded.mtime_ns,
                        proposed_path = excluded.proposed_path,
                        needs_review = excluded.needs_review,
                        is_present = excluded.is_present,
                        last_seen_at = excluded.last_seen_at,
                        updated_at = excluded.updated_at;
                    """,
                    bindings: [
                        .integer(companion.rootID),
                        companion.mediaItemID.map { .integer($0) } ?? .null,
                        .text(companion.absolutePath),
                        .text(companion.filename),
                        .text(companion.fileExtension),
                        .text(companion.kind.rawValue),
                        companion.languageCode.map { .text($0) } ?? .null,
                        companion.pairKey.map { .text($0) } ?? .null,
                        .integer(companion.fileSize),
                        .integer(companion.mtimeNs),
                        companion.proposedPath.map { .text($0) } ?? .null,
                        .integer(companion.needsReview ? 1 : 0),
                        .integer(companion.isPresent ? 1 : 0),
                        .text(SQLiteDateCodec.string(from: companion.lastSeenAt)),
                        .text(SQLiteDateCodec.string(from: companion.createdAt)),
                        .text(SQLiteDateCodec.string(from: companion.updatedAt))
                    ]
                )

                let rows = try await connection.query(
                    """
                    SELECT \(Self.companionFileColumns)
                    FROM companion_files
                    WHERE absolute_path = ?;
                    """,
                    bindings: [.text(companion.absolutePath)]
                )
                guard let row = rows.first else {
                    throw SQLiteError.executionFailed(
                        sql: "SELECT companion_files after upsert",
                        code: 0,
                        message: "Upserted companion file '\(companion.absolutePath)' could not be read back."
                    )
                }
                persisted.append(try Self.decodeCompanionFile(row))
            }

            return persisted
        }
    }

    public func markMissingNotSeen(inRootIDs rootIDs: [Int64], since: Date) async throws {
        guard !rootIDs.isEmpty else { return }
        let placeholders = Array(repeating: "?", count: rootIDs.count).joined(separator: ", ")
        let cutoff = SQLiteDateCodec.string(from: since)
        let now = SQLiteDateCodec.string(from: Date())

        let bindings: [SQLiteValue] = [.text(now)] + rootIDs.map { .integer($0) } + [.text(cutoff)]

        try await connection.withTransaction {
            try await connection.execute(
                """
                UPDATE media_items
                SET is_present = 0, updated_at = ?
                WHERE root_id IN (\(placeholders)) AND last_seen_at < ? AND is_present = 1;
                """,
                bindings: bindings
            )
            try await connection.execute(
                """
                UPDATE companion_files
                SET is_present = 0, updated_at = ?
                WHERE root_id IN (\(placeholders)) AND last_seen_at < ? AND is_present = 1;
                """,
                bindings: bindings
            )
        }
    }

    public func fetchMediaItems(
        presentOnly: Bool = true,
        classification: VideoClassification? = nil,
        reviewStatus: ReviewStatus? = nil,
        category: FileCategory? = nil
    ) async throws -> [MediaItem] {
        var clauses: [String] = []
        var bindings: [SQLiteValue] = []

        if presentOnly {
            clauses.append("is_present = 1")
        }
        if let classification {
            clauses.append("classification = ?")
            bindings.append(.text(classification.rawValue))
        }
        if let reviewStatus {
            clauses.append("review_status = ?")
            bindings.append(.text(reviewStatus.rawValue))
        }
        if let category {
            clauses.append("category = ?")
            bindings.append(.text(category.rawValue))
        }

        let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let rows = try await connection.query(
            """
            SELECT \(Self.mediaItemColumns)
            FROM media_items
            \(whereClause)
            ORDER BY relative_path ASC, absolute_path ASC, id ASC;
            """,
            bindings: bindings
        )
        return try rows.map(Self.decodeMediaItem)
    }

    public func fetchCompanionFiles(forMediaItemID mediaItemID: Int64, presentOnly: Bool = true) async throws -> [CompanionFile] {
        let presentClause = presentOnly ? " AND is_present = 1" : ""
        let rows = try await connection.query(
            """
            SELECT \(Self.companionFileColumns)
            FROM companion_files
            WHERE media_item_id = ?\(presentClause)
            ORDER BY absolute_path ASC, id ASC;
            """,
            bindings: [.integer(mediaItemID)]
        )
        return try rows.map(Self.decodeCompanionFile)
    }

    public func fetchAllCompanionFiles(presentOnly: Bool = true) async throws -> [CompanionFile] {
        let whereClause = presentOnly ? "WHERE is_present = 1" : ""
        let rows = try await connection.query(
            """
            SELECT \(Self.companionFileColumns)
            FROM companion_files
            \(whereClause)
            ORDER BY absolute_path ASC, id ASC;
            """
        )
        return try rows.map(Self.decodeCompanionFile)
    }

    public func updateParentItemID(itemID: Int64, parentItemID: Int64?) async throws {
        let now = SQLiteDateCodec.string(from: Date())
        try await connection.execute(
            """
            UPDATE media_items
            SET parent_item_id = ?, updated_at = ?
            WHERE id = ?;
            """,
            bindings: [
                parentItemID.map { .integer($0) } ?? .null,
                .text(now),
                .integer(itemID)
            ]
        )
    }

    public func upsertItemMatches(_ matches: [ItemMatchRecord]) async throws -> [ItemMatchRecord] {
        guard !matches.isEmpty else { return [] }

        return try await connection.withTransaction {
            var persisted: [ItemMatchRecord] = []
            persisted.reserveCapacity(matches.count)

            for match in matches {
                try await connection.execute(
                    """
                    INSERT INTO item_matches (
                        media_item_id, tmdb_media_type, tmdb_id, canonical_title, release_year,
                        overview, poster_path, season_number, episode_number, episode_end,
                        episode_title, match_status, confidence, rank_order, matched_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(media_item_id, tmdb_media_type, tmdb_id) DO UPDATE SET
                        canonical_title = excluded.canonical_title,
                        release_year = excluded.release_year,
                        overview = excluded.overview,
                        poster_path = excluded.poster_path,
                        season_number = excluded.season_number,
                        episode_number = excluded.episode_number,
                        episode_end = excluded.episode_end,
                        episode_title = excluded.episode_title,
                        match_status = excluded.match_status,
                        confidence = excluded.confidence,
                        rank_order = excluded.rank_order,
                        matched_at = excluded.matched_at;
                    """,
                    bindings: [
                        .integer(match.mediaItemID),
                        .text(match.tmdbMediaType),
                        .integer(Int64(match.tmdbID)),
                        .text(match.canonicalTitle),
                        match.releaseYear.map { .integer(Int64($0)) } ?? .null,
                        match.overview.map { .text($0) } ?? .null,
                        match.posterPath.map { .text($0) } ?? .null,
                        match.seasonNumber.map { .integer(Int64($0)) } ?? .null,
                        match.episodeNumber.map { .integer(Int64($0)) } ?? .null,
                        match.episodeEnd.map { .integer(Int64($0)) } ?? .null,
                        match.episodeTitle.map { .text($0) } ?? .null,
                        .text(match.matchStatus),
                        .real(match.confidence),
                        .integer(Int64(match.rankOrder)),
                        .text(SQLiteDateCodec.string(from: match.matchedAt))
                    ]
                )

                let rows = try await connection.query(
                    """
                    SELECT id, media_item_id, tmdb_media_type, tmdb_id, canonical_title, release_year,
                           overview, poster_path, season_number, episode_number, episode_end,
                           episode_title, match_status, confidence, rank_order, matched_at
                    FROM item_matches
                    WHERE media_item_id = ? AND tmdb_media_type = ? AND tmdb_id = ?;
                    """,
                    bindings: [
                        .integer(match.mediaItemID),
                        .text(match.tmdbMediaType),
                        .integer(Int64(match.tmdbID))
                    ]
                )
                guard let row = rows.first else {
                    throw SQLiteError.executionFailed(
                        sql: "SELECT item_matches after upsert",
                        code: 0,
                        message: "Upserted item_match row could not be read back."
                    )
                }
                persisted.append(try Self.decodeItemMatch(row))
            }

            return persisted
        }
    }

    public func fetchItemMatches(forMediaItemID mediaItemID: Int64) async throws -> [ItemMatchRecord] {
        let rows = try await connection.query(
            """
            SELECT id, media_item_id, tmdb_media_type, tmdb_id, canonical_title, release_year,
                   overview, poster_path, season_number, episode_number, episode_end,
                   episode_title, match_status, confidence, rank_order, matched_at
            FROM item_matches
            WHERE media_item_id = ?
            ORDER BY rank_order ASC, confidence DESC, id ASC;
            """,
            bindings: [.integer(mediaItemID)]
        )
        return try rows.map(Self.decodeItemMatch)
    }

    public func fetchMediaItem(byID id: Int64) async throws -> MediaItem? {
        let rows = try await connection.query(
            """
            SELECT \(Self.mediaItemColumns)
            FROM media_items
            WHERE id = ?;
            """,
            bindings: [.integer(id)]
        )
        return try rows.first.map(Self.decodeMediaItem)
    }

    public func fetchMediaItem(byAbsolutePath path: String) async throws -> MediaItem? {
        let rows = try await connection.query(
            """
            SELECT \(Self.mediaItemColumns)
            FROM media_items
            WHERE absolute_path = ?;
            """,
            bindings: [.text(path)]
        )
        return try rows.first.map(Self.decodeMediaItem)
    }

    public func deleteItemMatches(forMediaItemID mediaItemID: Int64, matchStatus: String? = nil) async throws {
        if let matchStatus {
            try await connection.execute(
                "DELETE FROM item_matches WHERE media_item_id = ? AND match_status = ?;",
                bindings: [.integer(mediaItemID), .text(matchStatus)]
            )
        } else {
            try await connection.execute(
                "DELETE FROM item_matches WHERE media_item_id = ?;",
                bindings: [.integer(mediaItemID)]
            )
        }
    }

    public func updateMediaItemMatchState(
        id: Int64,
        reviewStatus: ReviewStatus,
        reviewReason: String?,
        proposedPath: String?
    ) async throws {
        let now = SQLiteDateCodec.string(from: Date())
        try await connection.execute(
            """
            UPDATE media_items
            SET review_status = ?, review_reason = ?, proposed_path = ?, updated_at = ?
            WHERE id = ?;
            """,
            bindings: [
                .text(reviewStatus.rawValue),
                reviewReason.map { .text($0) } ?? .null,
                proposedPath.map { .text($0) } ?? .null,
                .text(now),
                .integer(id)
            ]
        )
    }

    public func updateCompanionProposedPath(id: Int64, proposedPath: String?, needsReview: Bool) async throws {
        let now = SQLiteDateCodec.string(from: Date())
        try await connection.execute(
            """
            UPDATE companion_files
            SET proposed_path = ?, needs_review = ?, updated_at = ?
            WHERE id = ?;
            """,
            bindings: [
                proposedPath.map { .text($0) } ?? .null,
                .integer(needsReview ? 1 : 0),
                .text(now),
                .integer(id)
            ]
        )
    }

    public func updateMediaItemHashes(
        id: Int64,
        fastHash: String?,
        fullHash: String?,
        status: HashStatus,
        sourceSize: Int64?,
        sourceMtimeNs: Int64?
    ) async throws {
        let now = SQLiteDateCodec.string(from: Date())
        try await connection.execute(
            """
            UPDATE media_items
            SET fast_hash_sha256 = ?, full_hash_sha256 = ?, hash_status = ?,
                hash_source_size = ?, hash_source_mtime_ns = ?, updated_at = ?
            WHERE id = ?;
            """,
            bindings: [
                fastHash.map { .text($0) } ?? .null,
                fullHash.map { .text($0) } ?? .null,
                .text(status.rawValue),
                sourceSize.map { .integer($0) } ?? .null,
                sourceMtimeNs.map { .integer($0) } ?? .null,
                .text(now),
                .integer(id)
            ]
        )
    }

    public func relocateMediaItem(
        fromPath: String,
        toPath: String,
        newRootID: Int64? = nil,
        newRelativePath: String? = nil,
        newFilename: String? = nil,
        newMtimeNs: Int64? = nil
    ) async throws {
        let now = SQLiteDateCodec.string(from: Date())
        let filename = newFilename ?? URL(fileURLWithPath: toPath).lastPathComponent
        var sets = ["absolute_path = ?", "filename = ?", "updated_at = ?"]
        var bindings: [SQLiteValue] = [.text(toPath), .text(filename), .text(now)]

        if let newRootID {
            sets.append("root_id = ?")
            bindings.append(.integer(newRootID))
        }
        if let newRelativePath {
            sets.append("relative_path = ?")
            bindings.append(.text(newRelativePath))
        }
        if let newMtimeNs {
            sets.append("mtime_ns = ?")
            bindings.append(.integer(newMtimeNs))
        }
        bindings.append(.text(fromPath))

        try await connection.execute(
            "UPDATE media_items SET \(sets.joined(separator: ", ")) WHERE absolute_path = ?;",
            bindings: bindings
        )
    }

    public func relocateCompanionFile(
        fromPath: String,
        toPath: String,
        newRootID: Int64? = nil,
        newFilename: String? = nil,
        newMtimeNs: Int64? = nil
    ) async throws {
        let now = SQLiteDateCodec.string(from: Date())
        let filename = newFilename ?? URL(fileURLWithPath: toPath).lastPathComponent
        var sets = ["absolute_path = ?", "filename = ?", "updated_at = ?"]
        var bindings: [SQLiteValue] = [.text(toPath), .text(filename), .text(now)]

        if let newRootID {
            sets.append("root_id = ?")
            bindings.append(.integer(newRootID))
        }
        if let newMtimeNs {
            sets.append("mtime_ns = ?")
            bindings.append(.integer(newMtimeNs))
        }
        bindings.append(.text(fromPath))

        try await connection.execute(
            "UPDATE companion_files SET \(sets.joined(separator: ", ")) WHERE absolute_path = ?;",
            bindings: bindings
        )
    }

    public func markMediaItemsNotPresent(ids: [Int64]) async throws {
        guard !ids.isEmpty else { return }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        let now = SQLiteDateCodec.string(from: Date())
        let bindings: [SQLiteValue] = [.text(now)] + ids.map { .integer($0) }
        try await connection.execute(
            "UPDATE media_items SET is_present = 0, updated_at = ? WHERE id IN (\(placeholders));",
            bindings: bindings
        )
    }

    private static let mediaItemColumns = """
        id, root_id, absolute_path, relative_path, filename, extension, category,
        classification, review_status, review_reason, file_size, mtime_ns, volume_id,
        file_identifier, duration_seconds, width, height, resolution_tier, video_codec,
        audio_codec, probe_error, parsed_title, parsed_year, parsed_season,
        parsed_episode_start, parsed_episode_end, parsed_absolute_ep, parsed_air_date,
        parsed_ep_title_hint, parsed_part_index, parsed_edition, parsed_tmdb_id,
        parsed_extra_type, parsed_extra_title, parsed_resolution, parsed_source,
        parsed_video_codec, parsed_audio_codec, parsed_hdr, parsed_release_group,
        parent_item_id, proposed_path, fast_hash_sha256, full_hash_sha256, hash_status,
        hash_source_size, hash_source_mtime_ns, is_present, last_seen_at, created_at,
        updated_at
        """

    private static let companionFileColumns = """
        id, root_id, media_item_id, absolute_path, filename, extension, kind,
        language_code, pair_key, file_size, mtime_ns, proposed_path, needs_review,
        is_present, last_seen_at, created_at, updated_at
        """

    // Preserve cached hashes across rescans when file_size and mtime_ns are unchanged,
    // and automatically invalidate stale hashes when the file changes on disk.
    private static let upsertMediaItemSQL = """
        INSERT INTO media_items (
            root_id, absolute_path, relative_path, filename, extension, category,
            classification, review_status, review_reason, file_size, mtime_ns, volume_id,
            file_identifier, duration_seconds, width, height, resolution_tier, video_codec,
            audio_codec, probe_error, parsed_title, parsed_year, parsed_season,
            parsed_episode_start, parsed_episode_end, parsed_absolute_ep, parsed_air_date,
            parsed_ep_title_hint, parsed_part_index, parsed_edition, parsed_tmdb_id,
            parsed_extra_type, parsed_extra_title, parsed_resolution, parsed_source,
            parsed_video_codec, parsed_audio_codec, parsed_hdr, parsed_release_group,
            parent_item_id, proposed_path, fast_hash_sha256, full_hash_sha256, hash_status,
            hash_source_size, hash_source_mtime_ns, is_present, last_seen_at, created_at,
            updated_at
        )
        VALUES (
            ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
            ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
            ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
            ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
            ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
        )
        ON CONFLICT(absolute_path) DO UPDATE SET
            root_id = excluded.root_id,
            relative_path = excluded.relative_path,
            filename = excluded.filename,
            extension = excluded.extension,
            category = excluded.category,
            classification = excluded.classification,
            review_status = excluded.review_status,
            review_reason = excluded.review_reason,
            file_size = excluded.file_size,
            mtime_ns = excluded.mtime_ns,
            volume_id = excluded.volume_id,
            file_identifier = excluded.file_identifier,
            duration_seconds = excluded.duration_seconds,
            width = excluded.width,
            height = excluded.height,
            resolution_tier = excluded.resolution_tier,
            video_codec = excluded.video_codec,
            audio_codec = excluded.audio_codec,
            probe_error = excluded.probe_error,
            parsed_title = excluded.parsed_title,
            parsed_year = excluded.parsed_year,
            parsed_season = excluded.parsed_season,
            parsed_episode_start = excluded.parsed_episode_start,
            parsed_episode_end = excluded.parsed_episode_end,
            parsed_absolute_ep = excluded.parsed_absolute_ep,
            parsed_air_date = excluded.parsed_air_date,
            parsed_ep_title_hint = excluded.parsed_ep_title_hint,
            parsed_part_index = excluded.parsed_part_index,
            parsed_edition = excluded.parsed_edition,
            parsed_tmdb_id = excluded.parsed_tmdb_id,
            parsed_extra_type = excluded.parsed_extra_type,
            parsed_extra_title = excluded.parsed_extra_title,
            parsed_resolution = excluded.parsed_resolution,
            parsed_source = excluded.parsed_source,
            parsed_video_codec = excluded.parsed_video_codec,
            parsed_audio_codec = excluded.parsed_audio_codec,
            parsed_hdr = excluded.parsed_hdr,
            parsed_release_group = excluded.parsed_release_group,
            parent_item_id = COALESCE(excluded.parent_item_id, media_items.parent_item_id),
            proposed_path = excluded.proposed_path,
            fast_hash_sha256 = CASE
                WHEN excluded.hash_status != 'unhashed' THEN excluded.fast_hash_sha256
                WHEN media_items.hash_source_size = excluded.file_size AND media_items.hash_source_mtime_ns = excluded.mtime_ns THEN media_items.fast_hash_sha256
                ELSE NULL
            END,
            full_hash_sha256 = CASE
                WHEN excluded.hash_status != 'unhashed' THEN excluded.full_hash_sha256
                WHEN media_items.hash_source_size = excluded.file_size AND media_items.hash_source_mtime_ns = excluded.mtime_ns THEN media_items.full_hash_sha256
                ELSE NULL
            END,
            hash_status = CASE
                WHEN excluded.hash_status != 'unhashed' THEN excluded.hash_status
                WHEN media_items.hash_source_size = excluded.file_size AND media_items.hash_source_mtime_ns = excluded.mtime_ns THEN media_items.hash_status
                ELSE 'unhashed'
            END,
            hash_source_size = CASE
                WHEN excluded.hash_status != 'unhashed' THEN excluded.hash_source_size
                WHEN media_items.hash_source_size = excluded.file_size AND media_items.hash_source_mtime_ns = excluded.mtime_ns THEN media_items.hash_source_size
                ELSE NULL
            END,
            hash_source_mtime_ns = CASE
                WHEN excluded.hash_status != 'unhashed' THEN excluded.hash_source_mtime_ns
                WHEN media_items.hash_source_size = excluded.file_size AND media_items.hash_source_mtime_ns = excluded.mtime_ns THEN media_items.hash_source_mtime_ns
                ELSE NULL
            END,
            is_present = excluded.is_present,
            last_seen_at = excluded.last_seen_at,
            updated_at = excluded.updated_at;
        """

    private static func mediaItemBindings(_ item: MediaItem) -> [SQLiteValue] {
        [
            .integer(item.rootID),
            .text(item.absolutePath),
            .text(item.relativePath),
            .text(item.filename),
            .text(item.fileExtension),
            .text(item.category.rawValue),
            item.classification.map { .text($0.rawValue) } ?? .null,
            .text(item.reviewStatus.rawValue),
            item.reviewReason.map { .text($0) } ?? .null,
            .integer(item.fileSize),
            .integer(item.mtimeNs),
            item.volumeID.map { .text($0) } ?? .null,
            item.fileIdentifier.map { .text($0) } ?? .null,
            item.durationSeconds.map { .real($0) } ?? .null,
            item.width.map { .integer(Int64($0)) } ?? .null,
            item.height.map { .integer(Int64($0)) } ?? .null,
            item.resolutionTier.map { .text($0) } ?? .null,
            item.videoCodec.map { .text($0) } ?? .null,
            item.audioCodec.map { .text($0) } ?? .null,
            item.probeError.map { .text($0) } ?? .null,
            item.parsedTitle.map { .text($0) } ?? .null,
            item.parsedYear.map { .integer(Int64($0)) } ?? .null,
            item.parsedSeason.map { .integer(Int64($0)) } ?? .null,
            item.parsedEpisodeStart.map { .integer(Int64($0)) } ?? .null,
            item.parsedEpisodeEnd.map { .integer(Int64($0)) } ?? .null,
            item.parsedAbsoluteEp.map { .integer(Int64($0)) } ?? .null,
            item.parsedAirDate.map { .text($0) } ?? .null,
            item.parsedEpTitleHint.map { .text($0) } ?? .null,
            item.parsedPartIndex.map { .integer(Int64($0)) } ?? .null,
            item.parsedEdition.map { .text($0) } ?? .null,
            item.parsedTMDBID.map { .integer(Int64($0)) } ?? .null,
            item.parsedExtraType.map { .text($0.rawValue) } ?? .null,
            item.parsedExtraTitle.map { .text($0) } ?? .null,
            item.parsedResolution.map { .text($0) } ?? .null,
            item.parsedSource.map { .text($0) } ?? .null,
            item.parsedVideoCodec.map { .text($0) } ?? .null,
            item.parsedAudioCodec.map { .text($0) } ?? .null,
            item.parsedHDR.map { .text($0) } ?? .null,
            item.parsedReleaseGroup.map { .text($0) } ?? .null,
            item.parentItemID.map { .integer($0) } ?? .null,
            item.proposedPath.map { .text($0) } ?? .null,
            item.fastHashSHA256.map { .text($0) } ?? .null,
            item.fullHashSHA256.map { .text($0) } ?? .null,
            .text(item.hashStatus.rawValue),
            item.hashSourceSize.map { .integer($0) } ?? .null,
            item.hashSourceMtimeNs.map { .integer($0) } ?? .null,
            .integer(item.isPresent ? 1 : 0),
            .text(SQLiteDateCodec.string(from: item.lastSeenAt)),
            .text(SQLiteDateCodec.string(from: item.createdAt)),
            .text(SQLiteDateCodec.string(from: item.updatedAt))
        ]
    }

    private static func decodeMediaItem(_ row: SQLiteRow) throws -> MediaItem {
        let categoryRaw = try row.requiredString("category")
        guard let category = FileCategory(rawValue: categoryRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "category", expected: "FileCategory", actual: .text(categoryRaw))
        }
        let classification: VideoClassification?
        if let raw = row.string("classification") {
            guard let parsed = VideoClassification(rawValue: raw) else {
                throw SQLiteError.columnTypeMismatch(column: "classification", expected: "VideoClassification", actual: .text(raw))
            }
            classification = parsed
        } else {
            classification = nil
        }
        let reviewRaw = try row.requiredString("review_status")
        guard let reviewStatus = ReviewStatus(rawValue: reviewRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "review_status", expected: "ReviewStatus", actual: .text(reviewRaw))
        }
        let extraType: ExtraType?
        if let raw = row.string("parsed_extra_type") {
            guard let parsed = ExtraType(rawValue: raw) else {
                throw SQLiteError.columnTypeMismatch(column: "parsed_extra_type", expected: "ExtraType", actual: .text(raw))
            }
            extraType = parsed
        } else {
            extraType = nil
        }
        let hashStatusRaw = try row.requiredString("hash_status")
        guard let hashStatus = HashStatus(rawValue: hashStatusRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "hash_status", expected: "HashStatus", actual: .text(hashStatusRaw))
        }

        let lastSeenRaw = try row.requiredString("last_seen_at")
        let createdRaw = try row.requiredString("created_at")
        let updatedRaw = try row.requiredString("updated_at")
        guard let lastSeenAt = SQLiteDateCodec.date(from: lastSeenRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "last_seen_at", expected: "ISO-8601 date", actual: .text(lastSeenRaw))
        }
        guard let createdAt = SQLiteDateCodec.date(from: createdRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "created_at", expected: "ISO-8601 date", actual: .text(createdRaw))
        }
        guard let updatedAt = SQLiteDateCodec.date(from: updatedRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "updated_at", expected: "ISO-8601 date", actual: .text(updatedRaw))
        }

        return MediaItem(
            id: try row.requiredInt64("id"),
            rootID: try row.requiredInt64("root_id"),
            absolutePath: try row.requiredString("absolute_path"),
            relativePath: try row.requiredString("relative_path"),
            filename: try row.requiredString("filename"),
            fileExtension: try row.requiredString("extension"),
            category: category,
            classification: classification,
            reviewStatus: reviewStatus,
            reviewReason: row.string("review_reason"),
            fileSize: try row.requiredInt64("file_size"),
            mtimeNs: try row.requiredInt64("mtime_ns"),
            volumeID: row.string("volume_id"),
            fileIdentifier: row.string("file_identifier"),
            durationSeconds: row.double("duration_seconds"),
            width: row.int("width"),
            height: row.int("height"),
            resolutionTier: row.string("resolution_tier"),
            videoCodec: row.string("video_codec"),
            audioCodec: row.string("audio_codec"),
            probeError: row.string("probe_error"),
            parsedTitle: row.string("parsed_title"),
            parsedYear: row.int("parsed_year"),
            parsedSeason: row.int("parsed_season"),
            parsedEpisodeStart: row.int("parsed_episode_start"),
            parsedEpisodeEnd: row.int("parsed_episode_end"),
            parsedAbsoluteEp: row.int("parsed_absolute_ep"),
            parsedAirDate: row.string("parsed_air_date"),
            parsedEpTitleHint: row.string("parsed_ep_title_hint"),
            parsedPartIndex: row.int("parsed_part_index"),
            parsedEdition: row.string("parsed_edition"),
            parsedTMDBID: row.int("parsed_tmdb_id"),
            parsedExtraType: extraType,
            parsedExtraTitle: row.string("parsed_extra_title"),
            parsedResolution: row.string("parsed_resolution"),
            parsedSource: row.string("parsed_source"),
            parsedVideoCodec: row.string("parsed_video_codec"),
            parsedAudioCodec: row.string("parsed_audio_codec"),
            parsedHDR: row.string("parsed_hdr"),
            parsedReleaseGroup: row.string("parsed_release_group"),
            parentItemID: row.int64("parent_item_id"),
            proposedPath: row.string("proposed_path"),
            fastHashSHA256: row.string("fast_hash_sha256"),
            fullHashSHA256: row.string("full_hash_sha256"),
            hashStatus: hashStatus,
            hashSourceSize: row.int64("hash_source_size"),
            hashSourceMtimeNs: row.int64("hash_source_mtime_ns"),
            isPresent: try row.requiredBool("is_present"),
            lastSeenAt: lastSeenAt,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private static func decodeCompanionFile(_ row: SQLiteRow) throws -> CompanionFile {
        let kindRaw = try row.requiredString("kind")
        guard let kind = CompanionKind(rawValue: kindRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "kind", expected: "CompanionKind", actual: .text(kindRaw))
        }
        let lastSeenRaw = try row.requiredString("last_seen_at")
        let createdRaw = try row.requiredString("created_at")
        let updatedRaw = try row.requiredString("updated_at")
        guard let lastSeenAt = SQLiteDateCodec.date(from: lastSeenRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "last_seen_at", expected: "ISO-8601 date", actual: .text(lastSeenRaw))
        }
        guard let createdAt = SQLiteDateCodec.date(from: createdRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "created_at", expected: "ISO-8601 date", actual: .text(createdRaw))
        }
        guard let updatedAt = SQLiteDateCodec.date(from: updatedRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "updated_at", expected: "ISO-8601 date", actual: .text(updatedRaw))
        }

        return CompanionFile(
            id: try row.requiredInt64("id"),
            rootID: try row.requiredInt64("root_id"),
            mediaItemID: row.int64("media_item_id"),
            absolutePath: try row.requiredString("absolute_path"),
            filename: try row.requiredString("filename"),
            fileExtension: try row.requiredString("extension"),
            kind: kind,
            languageCode: row.string("language_code"),
            pairKey: row.string("pair_key"),
            fileSize: try row.requiredInt64("file_size"),
            mtimeNs: try row.requiredInt64("mtime_ns"),
            proposedPath: row.string("proposed_path"),
            needsReview: try row.requiredBool("needs_review"),
            isPresent: try row.requiredBool("is_present"),
            lastSeenAt: lastSeenAt,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private static func decodeItemMatch(_ row: SQLiteRow) throws -> ItemMatchRecord {
        let matchedRaw = try row.requiredString("matched_at")
        guard let matchedAt = SQLiteDateCodec.date(from: matchedRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "matched_at", expected: "ISO-8601 date", actual: .text(matchedRaw))
        }
        guard let confidence = row.double("confidence") else {
            throw SQLiteError.columnTypeMismatch(
                column: "confidence",
                expected: "REAL",
                actual: row["confidence"] ?? .null
            )
        }

        return ItemMatchRecord(
            id: try row.requiredInt64("id"),
            mediaItemID: try row.requiredInt64("media_item_id"),
            tmdbMediaType: try row.requiredString("tmdb_media_type"),
            tmdbID: try row.requiredInt("tmdb_id"),
            canonicalTitle: try row.requiredString("canonical_title"),
            releaseYear: row.int("release_year"),
            overview: row.string("overview"),
            posterPath: row.string("poster_path"),
            seasonNumber: row.int("season_number"),
            episodeNumber: row.int("episode_number"),
            episodeEnd: row.int("episode_end"),
            episodeTitle: row.string("episode_title"),
            matchStatus: try row.requiredString("match_status"),
            confidence: confidence,
            rankOrder: try row.requiredInt("rank_order"),
            matchedAt: matchedAt
        )
    }
}
