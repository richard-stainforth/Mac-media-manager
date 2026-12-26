import Foundation

public struct SchemaMigrations: Sendable {
    public static let currentVersion: Int = 1

    public static func migrate(_ connection: SQLiteConnection) async throws {
        let rows = try await connection.query("PRAGMA user_version;")
        let version = rows.first?.int("user_version") ?? 0

        if version < 1 {
            let now = SQLiteDateCodec.string(from: Date())
            try await connection.withTransaction {
                try await connection.executeScript(v1DDL)
                let defaults: [(key: String, value: String)] = [
                    (AppSettings.minimumFeatureSizeKey, String(AppSettings.defaultMinimumFeatureSizeBytes)),
                    (AppSettings.writeTMDBIDKey, "true"),
                    (AppSettings.downloadPostersKey, "false"),
                    (AppSettings.defaultApplyModeKey, "move")
                ]
                for entry in defaults {
                    try await connection.execute(
                        """
                        INSERT OR IGNORE INTO settings (key, value, updated_at)
                        VALUES (?, ?, ?);
                        """,
                        bindings: [.text(entry.key), .text(entry.value), .text(now)]
                    )
                }
                try await connection.executeScript("PRAGMA user_version = 1;")
            }
        }
    }

    /// Exact v1 DDL from SPEC.md §9 covering all 14 tables and indexes.
    static let v1DDL: String = """
    CREATE TABLE IF NOT EXISTS settings (
        key         TEXT PRIMARY KEY,
        value       TEXT NOT NULL,
        updated_at  TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS library_roots (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        role            TEXT NOT NULL CHECK (role IN ('source', 'movies_destination', 'tv_destination')),
        display_name    TEXT NOT NULL,
        path            TEXT NOT NULL,
        bookmark_data   BLOB,
        bookmark_stale  INTEGER NOT NULL DEFAULT 0 CHECK (bookmark_stale IN (0, 1)),
        last_scanned_at TEXT,
        created_at      TEXT NOT NULL,
        updated_at      TEXT NOT NULL,
        UNIQUE (role, path)
    );

    CREATE INDEX IF NOT EXISTS idx_library_roots_role ON library_roots (role);

    CREATE TABLE IF NOT EXISTS media_items (
        id                  INTEGER PRIMARY KEY AUTOINCREMENT,
        root_id             INTEGER NOT NULL REFERENCES library_roots(id) ON DELETE CASCADE,
        absolute_path       TEXT NOT NULL UNIQUE,
        relative_path       TEXT NOT NULL,
        filename            TEXT NOT NULL,
        extension           TEXT NOT NULL,
        category            TEXT NOT NULL CHECK (category IN ('video', 'packed', 'music', 'audiobook', 'photo')),
        classification      TEXT CHECK (classification IN ('movie', 'tv-episode', 'extra', 'sample', 'short-clip', 'unknown')),
        review_status       TEXT NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending', 'ready', 'needs_review', 'confirmed', 'flagged', 'ignored')),
        review_reason       TEXT,
        file_size           INTEGER NOT NULL CHECK (file_size >= 0),
        mtime_ns            INTEGER NOT NULL,
        volume_id           TEXT,
        file_identifier     TEXT,
        duration_seconds    REAL,
        width               INTEGER,
        height              INTEGER,
        resolution_tier     TEXT,
        video_codec         TEXT,
        audio_codec         TEXT,
        probe_error         TEXT,
        parsed_title        TEXT,
        parsed_year         INTEGER,
        parsed_season       INTEGER,
        parsed_episode_start INTEGER,
        parsed_episode_end  INTEGER,
        parsed_absolute_ep  INTEGER,
        parsed_air_date     TEXT,
        parsed_ep_title_hint TEXT,
        parsed_part_index   INTEGER,
        parsed_edition      TEXT,
        parsed_tmdb_id      INTEGER,
        parsed_extra_type   TEXT,
        parsed_extra_title  TEXT,
        parsed_resolution   TEXT,
        parsed_source       TEXT,
        parsed_video_codec  TEXT,
        parsed_audio_codec  TEXT,
        parsed_hdr          TEXT,
        parsed_release_group TEXT,
        parent_item_id      INTEGER REFERENCES media_items(id) ON DELETE SET NULL,
        proposed_path       TEXT,
        fast_hash_sha256    TEXT,
        full_hash_sha256    TEXT,
        hash_status         TEXT NOT NULL DEFAULT 'unhashed' CHECK (hash_status IN ('unhashed', 'fast_hashed', 'full_hashed', 'error')),
        hash_source_size    INTEGER,
        hash_source_mtime_ns INTEGER,
        is_present          INTEGER NOT NULL DEFAULT 1 CHECK (is_present IN (0, 1)),
        last_seen_at        TEXT NOT NULL,
        created_at          TEXT NOT NULL,
        updated_at          TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_media_items_root_id ON media_items (root_id);
    CREATE INDEX IF NOT EXISTS idx_media_items_classification ON media_items (classification);
    CREATE INDEX IF NOT EXISTS idx_media_items_review_status ON media_items (review_status);
    CREATE INDEX IF NOT EXISTS idx_media_items_file_size ON media_items (file_size);
    CREATE INDEX IF NOT EXISTS idx_media_items_fast_hash ON media_items (fast_hash_sha256);
    CREATE INDEX IF NOT EXISTS idx_media_items_full_hash ON media_items (full_hash_sha256);

    CREATE TABLE IF NOT EXISTS companion_files (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        root_id         INTEGER NOT NULL REFERENCES library_roots(id) ON DELETE CASCADE,
        media_item_id   INTEGER REFERENCES media_items(id) ON DELETE SET NULL,
        absolute_path   TEXT NOT NULL UNIQUE,
        filename        TEXT NOT NULL,
        extension       TEXT NOT NULL,
        kind            TEXT NOT NULL CHECK (kind IN ('subtitle', 'vobsub_sub', 'vobsub_idx', 'artwork', 'nfo')),
        language_code   TEXT,
        pair_key        TEXT,
        file_size       INTEGER NOT NULL CHECK (file_size >= 0),
        mtime_ns        INTEGER NOT NULL,
        proposed_path   TEXT,
        needs_review    INTEGER NOT NULL DEFAULT 0 CHECK (needs_review IN (0, 1)),
        is_present      INTEGER NOT NULL DEFAULT 1 CHECK (is_present IN (0, 1)),
        last_seen_at    TEXT NOT NULL,
        created_at      TEXT NOT NULL,
        updated_at      TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_companion_files_media_item_id ON companion_files (media_item_id);
    CREATE INDEX IF NOT EXISTS idx_companion_files_kind ON companion_files (kind);

    CREATE TABLE IF NOT EXISTS tmdb_cache (
        cache_key       TEXT PRIMARY KEY,
        endpoint        TEXT NOT NULL,
        status_code     INTEGER NOT NULL,
        response_body   BLOB NOT NULL,
        fetched_at      TEXT NOT NULL,
        expires_at      TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_tmdb_cache_expires_at ON tmdb_cache (expires_at);

    CREATE TABLE IF NOT EXISTS pinned_matches (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        media_item_id   INTEGER NOT NULL UNIQUE REFERENCES media_items(id) ON DELETE CASCADE,
        tmdb_media_type TEXT NOT NULL CHECK (tmdb_media_type IN ('movie', 'tv')),
        tmdb_id         INTEGER NOT NULL,
        canonical_title TEXT NOT NULL,
        release_year    INTEGER,
        season_number   INTEGER,
        episode_number  INTEGER,
        episode_end     INTEGER,
        episode_title   TEXT,
        poster_path     TEXT,
        pinned_at       TEXT NOT NULL,
        updated_at      TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_pinned_matches_tmdb_id ON pinned_matches (tmdb_media_type, tmdb_id);

    CREATE TABLE IF NOT EXISTS item_matches (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        media_item_id   INTEGER NOT NULL REFERENCES media_items(id) ON DELETE CASCADE,
        tmdb_media_type TEXT NOT NULL CHECK (tmdb_media_type IN ('movie', 'tv')),
        tmdb_id         INTEGER NOT NULL,
        canonical_title TEXT NOT NULL,
        release_year    INTEGER,
        overview        TEXT,
        poster_path     TEXT,
        season_number   INTEGER,
        episode_number  INTEGER,
        episode_end     INTEGER,
        episode_title   TEXT,
        match_status    TEXT NOT NULL CHECK (match_status IN ('auto_accepted', 'candidate', 'accepted', 'rejected', 'pinned')),
        confidence      REAL NOT NULL CHECK (confidence >= 0.0 AND confidence <= 1.0),
        rank_order      INTEGER NOT NULL DEFAULT 0,
        matched_at      TEXT NOT NULL,
        UNIQUE (media_item_id, tmdb_media_type, tmdb_id)
    );

    CREATE INDEX IF NOT EXISTS idx_item_matches_media_item_id ON item_matches (media_item_id, match_status);

    CREATE TABLE IF NOT EXISTS plans (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        mode            TEXT NOT NULL CHECK (mode IN ('move', 'copy')),
        is_dry_run      INTEGER NOT NULL DEFAULT 1 CHECK (is_dry_run IN (0, 1)),
        status          TEXT NOT NULL CHECK (status IN ('draft', 'applied', 'partially_applied', 'superseded', 'cancelled')),
        operation_count INTEGER NOT NULL DEFAULT 0,
        collision_count INTEGER NOT NULL DEFAULT 0,
        created_at      TEXT NOT NULL,
        applied_at      TEXT
    );

    CREATE TABLE IF NOT EXISTS plan_operations (
        id                  INTEGER PRIMARY KEY AUTOINCREMENT,
        plan_id             INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
        sequence_no         INTEGER NOT NULL,
        op_kind             TEXT NOT NULL CHECK (op_kind IN ('create_directory', 'rename', 'move', 'copy')),
        media_item_id       INTEGER REFERENCES media_items(id) ON DELETE SET NULL,
        companion_file_id   INTEGER REFERENCES companion_files(id) ON DELETE SET NULL,
        destination_root_id INTEGER NOT NULL REFERENCES library_roots(id) ON DELETE RESTRICT,
        from_path           TEXT,
        to_path             TEXT NOT NULL,
        reason              TEXT NOT NULL,
        is_selected         INTEGER NOT NULL DEFAULT 1 CHECK (is_selected IN (0, 1)),
        collision_status    TEXT NOT NULL DEFAULT 'none' CHECK (collision_status IN ('none', 'collision', 'case_only_rename', 'outside_root', 'excluded')),
        collision_detail    TEXT,
        execution_status    TEXT NOT NULL DEFAULT 'pending' CHECK (execution_status IN ('pending', 'applied', 'skipped', 'failed')),
        error_message       TEXT,
        UNIQUE (plan_id, sequence_no)
    );

    CREATE INDEX IF NOT EXISTS idx_plan_operations_plan_id ON plan_operations (plan_id, sequence_no);

    CREATE TABLE IF NOT EXISTS journal_batches (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        plan_id         INTEGER REFERENCES plans(id) ON DELETE SET NULL,
        mode            TEXT NOT NULL CHECK (mode IN ('move', 'copy', 'poster_download')),
        status          TEXT NOT NULL CHECK (status IN ('applied', 'partially_applied', 'undone', 'partially_undone')),
        entry_count     INTEGER NOT NULL DEFAULT 0,
        applied_at      TEXT NOT NULL,
        undone_at       TEXT
    );

    CREATE TABLE IF NOT EXISTS journal_entries (
        id                      INTEGER PRIMARY KEY AUTOINCREMENT,
        batch_id                INTEGER NOT NULL REFERENCES journal_batches(id) ON DELETE CASCADE,
        sequence_no             INTEGER NOT NULL,
        op_kind                 TEXT NOT NULL CHECK (op_kind IN ('create_directory', 'rename', 'move', 'copy', 'poster_download')),
        from_path               TEXT,
        to_path                 TEXT NOT NULL,
        was_cross_volume        INTEGER NOT NULL DEFAULT 0 CHECK (was_cross_volume IN (0, 1)),
        applied_dest_size       INTEGER,
        applied_dest_mtime_ns   INTEGER,
        undo_status             TEXT NOT NULL DEFAULT 'not_undone' CHECK (undo_status IN ('not_undone', 'undone', 'skipped_modified', 'skipped_occupied', 'skipped_missing', 'skipped_non_empty', 'skipped_copy', 'skipped_download', 'failed')),
        undo_detail             TEXT,
        created_at              TEXT NOT NULL,
        UNIQUE (batch_id, sequence_no)
    );

    CREATE INDEX IF NOT EXISTS idx_journal_entries_batch_id ON journal_entries (batch_id, sequence_no);

    CREATE TABLE IF NOT EXISTS duplicate_groups (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        sha256          TEXT NOT NULL UNIQUE,
        file_size       INTEGER NOT NULL CHECK (file_size >= 0),
        member_count    INTEGER NOT NULL CHECK (member_count >= 2),
        detected_at     TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS duplicate_members (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        group_id        INTEGER NOT NULL REFERENCES duplicate_groups(id) ON DELETE CASCADE,
        media_item_id   INTEGER NOT NULL UNIQUE REFERENCES media_items(id) ON DELETE CASCADE,
        is_keeper       INTEGER NOT NULL DEFAULT 0 CHECK (is_keeper IN (0, 1)),
        keeper_reason   TEXT,
        member_status   TEXT NOT NULL DEFAULT 'active' CHECK (member_status IN ('active', 'trashed', 'missing')),
        trashed_at      TEXT
    );

    CREATE INDEX IF NOT EXISTS idx_duplicate_members_group_id ON duplicate_members (group_id);

    CREATE TABLE IF NOT EXISTS activity_log (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        level       TEXT NOT NULL CHECK (level IN ('info', 'warning', 'error')),
        category    TEXT NOT NULL CHECK (category IN ('scan', 'probe', 'tmdb', 'plan', 'apply', 'undo', 'duplicate', 'trash', 'poster', 'system')),
        message     TEXT NOT NULL,
        detail      TEXT,
        created_at  TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_activity_log_created_at ON activity_log (created_at);
    """
}
