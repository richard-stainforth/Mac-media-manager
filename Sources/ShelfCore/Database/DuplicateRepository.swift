import Foundation

public enum DuplicateRepositoryError: Error, Sendable, Equatable, CustomStringConvertible {
    case groupNotFound(Int64)
    case memberNotActiveInGroup(groupID: Int64, mediaItemID: Int64)

    public var description: String {
        switch self {
        case let .groupNotFound(groupID):
            return "Duplicate group \(groupID) was not found."
        case let .memberNotActiveInGroup(groupID, mediaItemID):
            return "Media item \(mediaItemID) is not an active member of duplicate group \(groupID)."
        }
    }
}

public struct DuplicateRepository: Sendable {
    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    /// Atomically replaces all active duplicate groups and members from a fresh full scan,
    /// returning the persisted rows with database IDs assigned.
    public func replaceGroups(_ groups: [DuplicateGroup]) async throws -> [DuplicateGroup] {
        var mutableItemsByID: [Int64: MediaItem] = [:]
        for group in groups {
            for member in group.members {
                if let item = member.item {
                    mutableItemsByID[member.mediaItemID] = item
                }
            }
        }
        let itemsByID = mutableItemsByID

        return try await connection.withTransaction {
            try await connection.execute("DELETE FROM duplicate_members;")
            try await connection.execute("DELETE FROM duplicate_groups;")

            for group in groups {
                let activeMembers = group.members.filter { $0.memberStatus == .active }
                guard activeMembers.count >= 2 else { continue }

                try await connection.execute(
                    """
                    INSERT INTO duplicate_groups (sha256, file_size, member_count, detected_at)
                    VALUES (?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(group.sha256),
                        .integer(group.fileSize),
                        .integer(Int64(activeMembers.count)),
                        .text(SQLiteDateCodec.string(from: group.detectedAt))
                    ]
                )
                let groupID = try await connection.lastInsertRowID()

                let designatedKeeperID = activeMembers.first(where: { $0.isKeeper })?.mediaItemID
                    ?? activeMembers[0].mediaItemID

                for member in group.members {
                    let isKeeper = member.memberStatus == .active && member.mediaItemID == designatedKeeperID
                    try await connection.execute(
                        """
                        INSERT INTO duplicate_members (
                            group_id, media_item_id, is_keeper, keeper_reason, member_status, trashed_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?);
                        """,
                        bindings: [
                            .integer(groupID),
                            .integer(member.mediaItemID),
                            .integer(isKeeper ? 1 : 0),
                            isKeeper ? (member.keeperReason.map { .text($0) } ?? .null) : .null,
                            .text(member.memberStatus.rawValue),
                            member.trashedAt.map { .text(SQLiteDateCodec.string(from: $0)) } ?? .null
                        ]
                    )
                }
            }

            return try await fetchGroupsQuery(itemsByID: itemsByID)
        }
    }

    /// Returns only active duplicate groups with at least two active, present members.
    /// Attaches transient `member.item` entries when provided in `itemsByID`.
    public func fetchGroups(itemsByID: [Int64: MediaItem] = [:]) async throws -> [DuplicateGroup] {
        try await fetchGroupsQuery(itemsByID: itemsByID)
    }

    /// Marks `keeperMediaItemID` as the sole keeper within `groupID`, verifying it is an active member.
    public func setKeeper(groupID: Int64, keeperMediaItemID: Int64) async throws {
        try await connection.withTransaction {
            let groupRows = try await connection.query(
                "SELECT id FROM duplicate_groups WHERE id = ?;",
                bindings: [.integer(groupID)]
            )
            guard !groupRows.isEmpty else {
                throw DuplicateRepositoryError.groupNotFound(groupID)
            }

            let memberRows = try await connection.query(
                """
                SELECT id
                FROM duplicate_members
                WHERE group_id = ? AND media_item_id = ? AND member_status = 'active';
                """,
                bindings: [.integer(groupID), .integer(keeperMediaItemID)]
            )
            guard !memberRows.isEmpty else {
                throw DuplicateRepositoryError.memberNotActiveInGroup(
                    groupID: groupID,
                    mediaItemID: keeperMediaItemID
                )
            }

            try await connection.execute(
                "UPDATE duplicate_members SET is_keeper = 0, keeper_reason = NULL WHERE group_id = ?;",
                bindings: [.integer(groupID)]
            )
            try await connection.execute(
                """
                UPDATE duplicate_members
                SET is_keeper = 1, keeper_reason = ?
                WHERE group_id = ? AND media_item_id = ?;
                """,
                bindings: [
                    .text("Selected by user"),
                    .integer(groupID),
                    .integer(keeperMediaItemID)
                ]
            )
        }
    }

    /// Marks matching active `duplicate_members` rows as `'trashed'`, recomputes `member_count`,
    /// promotes a new keeper if the trashed member was keeper and >= 2 active members remain,
    /// and deletes groups once fewer than 2 active members remain.
    public func markMembersTrashed(
        mediaItemIDs: [Int64],
        at date: Date = Date()
    ) async throws -> (remainingGroupCount: Int, clearedGroupCount: Int) {
        var seen = Set<Int64>()
        let uniqueIDs = mediaItemIDs.filter { seen.insert($0).inserted }

        guard !uniqueIDs.isEmpty else {
            let rows = try await connection.query("SELECT COUNT(*) AS count FROM duplicate_groups;")
            let remaining = rows.first?.int("count") ?? 0
            return (remainingGroupCount: remaining, clearedGroupCount: 0)
        }

        let timestamp = SQLiteDateCodec.string(from: date)
        let placeholders = Array(repeating: "?", count: uniqueIDs.count).joined(separator: ", ")
        let idBindings = uniqueIDs.map { SQLiteValue.integer($0) }

        return try await connection.withTransaction {
            let affectedGroupRows = try await connection.query(
                """
                SELECT DISTINCT group_id
                FROM duplicate_members
                WHERE media_item_id IN (\(placeholders));
                """,
                bindings: idBindings
            )
            let affectedGroupIDs = try affectedGroupRows.map { try $0.requiredInt64("group_id") }

            try await connection.execute(
                """
                UPDATE duplicate_members
                SET member_status = 'trashed',
                    trashed_at = ?,
                    is_keeper = 0
                WHERE media_item_id IN (\(placeholders)) AND member_status = 'active';
                """,
                bindings: [.text(timestamp)] + idBindings
            )

            var clearedGroupCount = 0

            for groupID in affectedGroupIDs {
                let activeRows = try await connection.query(
                    """
                    SELECT id, is_keeper
                    FROM duplicate_members
                    WHERE group_id = ? AND member_status = 'active'
                    ORDER BY id ASC;
                    """,
                    bindings: [.integer(groupID)]
                )

                if activeRows.count < 2 {
                    try await connection.execute(
                        "DELETE FROM duplicate_groups WHERE id = ?;",
                        bindings: [.integer(groupID)]
                    )
                    clearedGroupCount += 1
                } else {
                    try await connection.execute(
                        "UPDATE duplicate_groups SET member_count = ? WHERE id = ?;",
                        bindings: [.integer(Int64(activeRows.count)), .integer(groupID)]
                    )

                    let hasKeeper = try activeRows.contains { try $0.requiredBool("is_keeper") }
                    if !hasKeeper, let firstActiveID = try activeRows.first?.requiredInt64("id") {
                        try await connection.execute(
                            """
                            UPDATE duplicate_members
                            SET is_keeper = 1, keeper_reason = ?
                            WHERE id = ?;
                            """,
                            bindings: [
                                .text("Promoted after previous keeper was moved to Trash"),
                                .integer(firstActiveID)
                            ]
                        )
                    }
                }
            }

            let countRows = try await connection.query("SELECT COUNT(*) AS count FROM duplicate_groups;")
            let remainingGroupCount = countRows.first?.int("count") ?? 0
            return (remainingGroupCount: remainingGroupCount, clearedGroupCount: clearedGroupCount)
        }
    }

    private func fetchGroupsQuery(itemsByID: [Int64: MediaItem]) async throws -> [DuplicateGroup] {
        let groupRows = try await connection.query(
            """
            SELECT id, sha256, file_size, member_count, detected_at
            FROM duplicate_groups
            ORDER BY file_size DESC, sha256 ASC, id ASC;
            """
        )

        var groups: [DuplicateGroup] = []
        groups.reserveCapacity(groupRows.count)

        for groupRow in groupRows {
            let groupID = try groupRow.requiredInt64("id")
            let memberRows = try await connection.query(
                """
                SELECT dm.id, dm.group_id, dm.media_item_id, dm.is_keeper, dm.keeper_reason,
                       dm.member_status, dm.trashed_at
                FROM duplicate_members dm
                INNER JOIN media_items mi ON mi.id = dm.media_item_id
                WHERE dm.group_id = ? AND dm.member_status = 'active' AND mi.is_present = 1
                ORDER BY dm.is_keeper DESC, dm.id ASC;
                """,
                bindings: [.integer(groupID)]
            )

            guard memberRows.count >= 2 else { continue }

            let detectedRaw = try groupRow.requiredString("detected_at")
            guard let detectedAt = SQLiteDateCodec.date(from: detectedRaw) else {
                throw SQLiteError.columnTypeMismatch(
                    column: "detected_at",
                    expected: "ISO-8601 date",
                    actual: .text(detectedRaw)
                )
            }

            let members = try memberRows.map { row -> DuplicateMember in
                let mediaItemID = try row.requiredInt64("media_item_id")
                let statusRaw = try row.requiredString("member_status")
                guard let status = DuplicateMemberStatus(rawValue: statusRaw) else {
                    throw SQLiteError.columnTypeMismatch(
                        column: "member_status",
                        expected: "DuplicateMemberStatus",
                        actual: .text(statusRaw)
                    )
                }
                let trashedAt = row.string("trashed_at").flatMap(SQLiteDateCodec.date(from:))

                return DuplicateMember(
                    id: try row.requiredInt64("id"),
                    groupID: try row.requiredInt64("group_id"),
                    mediaItemID: mediaItemID,
                    isKeeper: try row.requiredBool("is_keeper"),
                    keeperReason: row.string("keeper_reason"),
                    memberStatus: status,
                    trashedAt: trashedAt,
                    item: itemsByID[mediaItemID]
                )
            }

            groups.append(
                DuplicateGroup(
                    id: groupID,
                    sha256: try groupRow.requiredString("sha256"),
                    fileSize: try groupRow.requiredInt64("file_size"),
                    memberCount: members.count,
                    detectedAt: detectedAt,
                    members: members
                )
            )
        }

        return groups
    }
}
