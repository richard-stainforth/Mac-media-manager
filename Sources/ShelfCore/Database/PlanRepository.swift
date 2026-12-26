import Foundation

/// Persists proposed and applied organisation plans (`plans` and `plan_operations`).
public struct PlanRepository: Sendable {
    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    /// Marks any previous `'draft'` plans as `'superseded'`, then inserts `plan` and all of its
    /// operations inside a single transaction, returning the persisted plan with assigned DB IDs.
    public func savePlan(_ plan: OrganisePlan) async throws -> OrganisePlan {
        let createdAtText = SQLiteDateCodec.string(from: plan.createdAt)
        let appliedAtText = plan.appliedAt.map(SQLiteDateCodec.string(from:))
        let operationCount = plan.operations.count
        let collisionCount = plan.operations.filter {
            $0.collisionStatus == .collision || $0.collisionStatus == .outsideRoot
        }.count
        let modeRaw = plan.mode.rawValue
        let isDryRunInt: Int64 = plan.isDryRun ? 1 : 0
        let statusRaw = plan.status.rawValue
        let operationsSnapshot = plan.operations

        return try await connection.withTransaction {
            try await connection.execute(
                "UPDATE plans SET status = 'superseded' WHERE status = 'draft';"
            )

            try await connection.execute(
                """
                INSERT INTO plans (
                    mode, is_dry_run, status, operation_count, collision_count,
                    created_at, applied_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(modeRaw),
                    .integer(isDryRunInt),
                    .text(statusRaw),
                    .integer(Int64(operationCount)),
                    .integer(Int64(collisionCount)),
                    .text(createdAtText),
                    appliedAtText.map { .text($0) } ?? .null
                ]
            )

            let planID = try await connection.lastInsertRowID()
            var persistedOperations: [PlanOperation] = []
            persistedOperations.reserveCapacity(operationsSnapshot.count)

            for operation in operationsSnapshot {
                try await connection.execute(
                    """
                    INSERT INTO plan_operations (
                        plan_id, sequence_no, op_kind, media_item_id, companion_file_id,
                        destination_root_id, from_path, to_path, reason, is_selected,
                        collision_status, collision_detail, execution_status, error_message
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .integer(planID),
                        .integer(Int64(operation.sequenceNo)),
                        .text(operation.opKind.rawValue),
                        operation.mediaItemID.map { .integer($0) } ?? .null,
                        operation.companionFileID.map { .integer($0) } ?? .null,
                        .integer(operation.destinationRootID),
                        operation.fromPath.map { .text($0) } ?? .null,
                        .text(operation.toPath),
                        .text(operation.reason),
                        .integer(operation.isSelected ? 1 : 0),
                        .text(operation.collisionStatus.rawValue),
                        operation.collisionDetail.map { .text($0) } ?? .null,
                        .text(operation.executionStatus.rawValue),
                        operation.errorMessage.map { .text($0) } ?? .null
                    ]
                )

                let operationID = try await connection.lastInsertRowID()
                var stored = operation
                stored.id = operationID
                stored.planID = planID
                persistedOperations.append(stored)
            }

            return OrganisePlan(
                id: planID,
                mode: plan.mode,
                isDryRun: plan.isDryRun,
                status: plan.status,
                operations: persistedOperations,
                operationCount: operationCount,
                collisionCount: collisionCount,
                createdAt: plan.createdAt,
                appliedAt: plan.appliedAt
            )
        }
    }

    public func fetchLatestPlan() async throws -> OrganisePlan? {
        let rows = try await connection.query(
            """
            SELECT id, mode, is_dry_run, status, operation_count, collision_count,
                   created_at, applied_at
            FROM plans
            ORDER BY id DESC
            LIMIT 1;
            """
        )
        guard let row = rows.first else {
            return nil
        }
        let planID = try row.requiredInt64("id")
        let operations = try await fetchOperations(forPlanID: planID)
        return try Self.decodePlan(row, operations: operations)
    }

    public func fetchPlan(id: Int64) async throws -> OrganisePlan? {
        let rows = try await connection.query(
            """
            SELECT id, mode, is_dry_run, status, operation_count, collision_count,
                   created_at, applied_at
            FROM plans
            WHERE id = ?;
            """,
            bindings: [.integer(id)]
        )
        guard let row = rows.first else {
            return nil
        }
        let operations = try await fetchOperations(forPlanID: id)
        return try Self.decodePlan(row, operations: operations)
    }

    public func updateOperationSelection(id: Int64, isSelected: Bool) async throws {
        try await connection.execute(
            "UPDATE plan_operations SET is_selected = ? WHERE id = ?;",
            bindings: [
                .integer(isSelected ? 1 : 0),
                .integer(id)
            ]
        )
    }

    public func updateOperationResult(
        id: Int64,
        collisionStatus: CollisionStatus,
        collisionDetail: String?,
        executionStatus: ExecutionStatus,
        errorMessage: String?
    ) async throws {
        try await connection.withTransaction {
            try await connection.execute(
                """
                UPDATE plan_operations
                SET collision_status = ?, collision_detail = ?, execution_status = ?, error_message = ?
                WHERE id = ?;
                """,
                bindings: [
                    .text(collisionStatus.rawValue),
                    collisionDetail.map { .text($0) } ?? .null,
                    .text(executionStatus.rawValue),
                    errorMessage.map { .text($0) } ?? .null,
                    .integer(id)
                ]
            )

            // Keep parent plan's collision_count aligned when runtime guards discover new collisions.
            try await connection.execute(
                """
                UPDATE plans
                SET collision_count = (
                    SELECT COUNT(*)
                    FROM plan_operations
                    WHERE plan_id = plans.id
                      AND collision_status IN ('collision', 'outside_root')
                )
                WHERE id = (SELECT plan_id FROM plan_operations WHERE id = ?);
                """,
                bindings: [.integer(id)]
            )
        }
    }

    public func updatePlanStatus(
        id: Int64,
        status: PlanStatus,
        isDryRun: Bool,
        appliedAt: Date?
    ) async throws {
        try await connection.execute(
            """
            UPDATE plans
            SET status = ?, is_dry_run = ?, applied_at = ?
            WHERE id = ?;
            """,
            bindings: [
                .text(status.rawValue),
                .integer(isDryRun ? 1 : 0),
                appliedAt.map { .text(SQLiteDateCodec.string(from: $0)) } ?? .null,
                .integer(id)
            ]
        )
    }

    private func fetchOperations(forPlanID planID: Int64) async throws -> [PlanOperation] {
        let rows = try await connection.query(
            """
            SELECT id, plan_id, sequence_no, op_kind, media_item_id, companion_file_id,
                   destination_root_id, from_path, to_path, reason, is_selected,
                   collision_status, collision_detail, execution_status, error_message
            FROM plan_operations
            WHERE plan_id = ?
            ORDER BY sequence_no ASC, id ASC;
            """,
            bindings: [.integer(planID)]
        )
        return try rows.map(Self.decodeOperation)
    }

    private static func decodePlan(_ row: SQLiteRow, operations: [PlanOperation]) throws -> OrganisePlan {
        let modeRaw = try row.requiredString("mode")
        guard let mode = ApplyMode(rawValue: modeRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "mode", expected: "ApplyMode", actual: .text(modeRaw))
        }
        let statusRaw = try row.requiredString("status")
        guard let status = PlanStatus(rawValue: statusRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "status", expected: "PlanStatus", actual: .text(statusRaw))
        }
        let createdRaw = try row.requiredString("created_at")
        guard let createdAt = SQLiteDateCodec.date(from: createdRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "created_at", expected: "ISO-8601 date", actual: .text(createdRaw))
        }
        let appliedAt = row.string("applied_at").flatMap(SQLiteDateCodec.date(from:))

        return OrganisePlan(
            id: try row.requiredInt64("id"),
            mode: mode,
            isDryRun: try row.requiredBool("is_dry_run"),
            status: status,
            operations: operations,
            operationCount: try row.requiredInt("operation_count"),
            collisionCount: try row.requiredInt("collision_count"),
            createdAt: createdAt,
            appliedAt: appliedAt
        )
    }

    private static func decodeOperation(_ row: SQLiteRow) throws -> PlanOperation {
        let kindRaw = try row.requiredString("op_kind")
        guard let kind = PlanOperationKind(rawValue: kindRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "op_kind", expected: "PlanOperationKind", actual: .text(kindRaw))
        }
        let collisionRaw = try row.requiredString("collision_status")
        guard let collisionStatus = CollisionStatus(rawValue: collisionRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "collision_status", expected: "CollisionStatus", actual: .text(collisionRaw))
        }
        let executionRaw = try row.requiredString("execution_status")
        guard let executionStatus = ExecutionStatus(rawValue: executionRaw) else {
            throw SQLiteError.columnTypeMismatch(column: "execution_status", expected: "ExecutionStatus", actual: .text(executionRaw))
        }

        return PlanOperation(
            id: try row.requiredInt64("id"),
            planID: try row.requiredInt64("plan_id"),
            sequenceNo: try row.requiredInt("sequence_no"),
            opKind: kind,
            mediaItemID: row.int64("media_item_id"),
            companionFileID: row.int64("companion_file_id"),
            destinationRootID: try row.requiredInt64("destination_root_id"),
            fromPath: row.string("from_path"),
            toPath: try row.requiredString("to_path"),
            reason: try row.requiredString("reason"),
            isSelected: try row.requiredBool("is_selected"),
            collisionStatus: collisionStatus,
            collisionDetail: row.string("collision_detail"),
            executionStatus: executionStatus,
            errorMessage: row.string("error_message")
        )
    }
}
