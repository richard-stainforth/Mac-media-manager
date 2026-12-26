import Foundation

/// Persists operation journal batches and ordered entries for Undo (`journal_batches`, `journal_entries`).
public struct OperationJournal: Sendable {
    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    public func createBatch(
        planID: Int64?,
        mode: JournalBatchMode,
        status: JournalBatchStatus,
        entries: [JournalEntry],
        appliedAt: Date = Date()
    ) async throws -> JournalBatch {
        let appliedAtText = SQLiteDateCodec.string(from: appliedAt)
        let modeRaw = mode.rawValue
        let statusRaw = status.rawValue
        let entryCount = entries.count
        let entriesSnapshot = entries

        return try await connection.withTransaction {
            try await connection.execute(
                """
                INSERT INTO journal_batches (plan_id, mode, status, entry_count, applied_at, undone_at)
                VALUES (?, ?, ?, ?, ?, NULL);
                """,
                bindings: [
                    planID.map { .integer($0) } ?? .null,
                    .text(modeRaw),
                    .text(statusRaw),
                    .integer(Int64(entryCount)),
                    .text(appliedAtText)
                ]
            )

            let batchID = try await connection.lastInsertRowID()

            for entry in entriesSnapshot {
                try await connection.execute(
                    """
                    INSERT INTO journal_entries (
                        batch_id, sequence_no, op_kind, from_path, to_path,
                        was_cross_volume, applied_dest_size, applied_dest_mtime_ns,
                        undo_status, undo_detail, created_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .integer(batchID),
                        .integer(Int64(entry.sequenceNo)),
                        .text(entry.opKind.rawValue),
                        entry.fromPath.map { .text($0) } ?? .null,
                        .text(entry.toPath),
                        .integer(entry.wasCrossVolume ? 1 : 0),
                        entry.appliedDestSize.map { .integer($0) } ?? .null,
                        entry.appliedDestMtimeNs.map { .integer($0) } ?? .null,
                        .text(entry.undoStatus.rawValue),
                        entry.undoDetail.map { .text($0) } ?? .null,
                        .text(SQLiteDateCodec.string(from: entry.createdAt))
                    ]
                )
            }

            return JournalBatch(
                id: batchID,
                planID: planID,
                mode: mode,
                status: status,
                entryCount: entryCount,
                appliedAt: appliedAt,
                undoneAt: nil
            )
        }
    }

    /// Records downloaded `poster.jpg` files in the journal (`mode = .posterDownload`, `opKind = .posterDownload`).
    /// On Undo these files are left in place and marked `.skippedDownload`.
    public func recordPosterDownloads(
        _ downloads: [(toPath: String, size: Int64, mtimeNs: Int64)],
        appliedAt: Date = Date()
    ) async throws -> JournalBatch {
        let entries: [JournalEntry] = downloads.enumerated().map { offset, item in
            JournalEntry(
                sequenceNo: offset + 1,
                opKind: .posterDownload,
                fromPath: nil,
                toPath: item.toPath,
                wasCrossVolume: false,
                appliedDestSize: item.size,
                appliedDestMtimeNs: item.mtimeNs,
                undoStatus: .notUndone,
                undoDetail: nil,
                createdAt: appliedAt
            )
        }
        return try await createBatch(
            planID: nil,
            mode: .posterDownload,
            status: .applied,
            entries: entries,
            appliedAt: appliedAt
        )
    }

    /// Returns the most recent batch in `'applied'` or `'partially_applied'` status with entries
    /// ordered by `sequence_no ASC`.
    public func fetchLatestUndoableBatch() async throws -> (batch: JournalBatch, entries: [JournalEntry])? {
        let rows = try await connection.query(
            """
            SELECT id, plan_id, mode, status, entry_count, applied_at, undone_at
            FROM journal_batches
            WHERE status IN ('applied', 'partially_applied')
            ORDER BY applied_at DESC, id DESC
            LIMIT 1;
            """
        )
        guard let row = rows.first else {
            return nil
        }
        let batch = try Self.decodeBatch(row)
        guard let batchID = batch.id else {
            return nil
        }
        let entries = try await fetchEntries(forBatchID: batchID)
        return (batch: batch, entries: entries)
    }

    public func fetchEntries(forBatchID batchID: Int64) async throws -> [JournalEntry] {
        let rows = try await connection.query(
            """
            SELECT id, batch_id, sequence_no, op_kind, from_path, to_path,
                   was_cross_volume, applied_dest_size, applied_dest_mtime_ns,
                   undo_status, undo_detail, created_at
            FROM journal_entries
            WHERE batch_id = ?
            ORDER BY sequence_no ASC, id ASC;
            """,
            bindings: [.integer(batchID)]
        )
        return try rows.map(Self.decodeEntry)
    }

    public func updateEntryUndoStatus(entryID: Int64, status: UndoStatus, detail: String?) async throws {
        try await connection.execute(
            """
            UPDATE journal_entries
            SET undo_status = ?, undo_detail = ?
            WHERE id = ?;
            """,
            bindings: [
                .text(status.rawValue),
                detail.map { .text($0) } ?? .null,
                .integer(entryID)
            ]
        )
    }

    public func updateBatchStatus(batchID: Int64, status: JournalBatchStatus, undoneAt: Date?) async throws {
        try await connection.execute(
            """
            UPDATE journal_batches
            SET status = ?, undone_at = ?
            WHERE id = ?;
            """,
            bindings: [
                .text(status.rawValue),
                undoneAt.map { .text(SQLiteDateCodec.string(from: $0)) } ?? .null,
                .integer(batchID)
            ]
        )
    }

    private static func decodeBatch(_ row: SQLiteRow) throws -> JournalBatch {
        let modeRaw = try row.requiredString("mode")
        guard let mode = JournalBatchMode(rawValue: modeRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "mode", expected: "JournalBatchMode", actual: .text(modeRaw))
        }
        let statusRaw = try row.requiredString("status")
        guard let status = JournalBatchStatus(rawValue: statusRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "status", expected: "JournalBatchStatus", actual: .text(statusRaw))
        }
        let appliedRaw = try row.requiredString("applied_at")
        guard let appliedAt = SQLiteDateCodec.date(from: appliedRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "applied_at", expected: "ISO-8601 date", actual: .text(appliedRaw))
        }
        let undoneAt = row.string("undone_at").flatMap(SQLiteDateCodec.date(from:))

        return JournalBatch(
            id: try row.requiredInt64("id"),
            planID: row.int64("plan_id"),
            mode: mode,
            status: status,
            entryCount: try row.requiredInt("entry_count"),
            appliedAt: appliedAt,
            undoneAt: undoneAt
        )
    }

    private static func decodeEntry(_ row: SQLiteRow) throws -> JournalEntry {
        let kindRaw = try row.requiredString("op_kind")
        guard let kind = JournalOperationKind(rawValue: kindRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "op_kind", expected: "JournalOperationKind", actual: .text(kindRaw))
        }
        let undoRaw = try row.requiredString("undo_status")
        guard let undoStatus = UndoStatus(rawValue: undoRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "undo_status", expected: "UndoStatus", actual: .text(undoRaw))
        }
        let createdRaw = try row.requiredString("created_at")
        guard let createdAt = SQLiteDateCodec.date(from: createdRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "created_at", expected: "ISO-8601 date", actual: .text(createdRaw))
        }

        return JournalEntry(
            id: try row.requiredInt64("id"),
            batchID: try row.requiredInt64("batch_id"),
            sequenceNo: try row.requiredInt("sequence_no"),
            opKind: kind,
            fromPath: row.string("from_path"),
            toPath: try row.requiredString("to_path"),
            wasCrossVolume: try row.requiredBool("was_cross_volume"),
            appliedDestSize: row.int64("applied_dest_size"),
            appliedDestMtimeNs: row.int64("applied_dest_mtime_ns"),
            undoStatus: undoStatus,
            undoDetail: row.string("undo_detail"),
            createdAt: createdAt
        )
    }
}
