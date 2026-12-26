import Foundation

/// Executes an `OrganisePlan` with strict pre-write guards, verified cross-volume moves,
/// operation journaling for Undo, inventory relocation, and activity logging.
public struct PlanApplier: Sendable {
    private let fileSystem: FileSystemProtocol
    private let volumeProvider: VolumeProvider
    private let journal: OperationJournal
    private let planRepository: PlanRepository?
    private let inventoryRepository: MediaInventoryRepository?
    private let activityRepository: ActivityRepository?

    public init(
        fileSystem: FileSystemProtocol = LocalFileSystem(),
        volumeProvider: VolumeProvider = LocalVolumeProvider(),
        journal: OperationJournal,
        planRepository: PlanRepository? = nil,
        inventoryRepository: MediaInventoryRepository? = nil,
        activityRepository: ActivityRepository? = nil
    ) {
        self.fileSystem = fileSystem
        self.volumeProvider = volumeProvider
        self.journal = journal
        self.planRepository = planRepository
        self.inventoryRepository = inventoryRepository
        self.activityRepository = activityRepository
    }

    public func apply(
        plan: OrganisePlan,
        roots: [LibraryRoot],
        selectedOperationIDs: Set<Int64>? = nil,
        dryRun: Bool? = nil
    ) async throws -> PlanApplyReport {
        let effectiveDryRun = dryRun ?? plan.isDryRun
        if effectiveDryRun {
            var skippedReasons: [String] = []
            for op in plan.operations {
                if !isOperationSelected(op, selectedOperationIDs: selectedOperationIDs) {
                    continue
                }
                if let detail = op.collisionDetail, op.collisionStatus == .collision || op.collisionStatus == .outsideRoot {
                    skippedReasons.append(detail)
                }
            }
            return PlanApplyReport(
                planID: plan.id,
                batchID: nil,
                isDryRun: true,
                appliedCount: 0,
                skippedCount: skippedReasons.count,
                failedCount: 0,
                errors: [],
                skippedReasons: skippedReasons
            )
        }

        let rootsByID: [Int64: LibraryRoot] = Dictionary(
            uniqueKeysWithValues: roots.compactMap { root in
                guard let id = root.id else { return nil }
                return (id, root)
            }
        )

        var appliedCount = 0
        var skippedCount = 0
        var failedCount = 0
        var hadSelectedSkipOrFailure = false
        var errors: [String] = []
        var skippedReasons: [String] = []
        var journalEntries: [JournalEntry] = []
        var journalSequence = 1

        let sortedOperations = plan.operations.sorted { $0.sequenceNo < $1.sequenceNo }

        for op in sortedOperations {
            guard isOperationSelected(op, selectedOperationIDs: selectedOperationIDs) else {
                continue
            }

            if op.collisionStatus == .excluded {
                skippedCount += 1
                hadSelectedSkipOrFailure = true
                let reason = op.collisionDetail ?? "Excluded operation skipped: \(op.toPath)"
                skippedReasons.append(reason)
                await recordOperationResult(
                    op: op,
                    collisionStatus: .excluded,
                    collisionDetail: reason,
                    executionStatus: .skipped,
                    errorMessage: nil
                )
                continue
            }

            guard let destRoot = rootsByID[op.destinationRootID] else {
                failedCount += 1
                hadSelectedSkipOrFailure = true
                let message = "Destination root ID \(op.destinationRootID) is not configured for '\(op.toPath)'."
                errors.append(message)
                await recordOperationResult(
                    op: op,
                    collisionStatus: op.collisionStatus,
                    collisionDetail: op.collisionDetail,
                    executionStatus: .failed,
                    errorMessage: message
                )
                continue
            }

            // Re-check destination-root containment immediately before every write (never trust stale checks).
            guard fileSystem.isPath(op.toPath, containedWithin: destRoot.path) else {
                skippedCount += 1
                hadSelectedSkipOrFailure = true
                let detail = "Refused write outside destination root '\(destRoot.path)': '\(op.toPath)'."
                skippedReasons.append(detail)
                await recordOperationResult(
                    op: op,
                    collisionStatus: .outsideRoot,
                    collisionDetail: detail,
                    executionStatus: .skipped,
                    errorMessage: nil
                )
                continue
            }

            switch op.opKind {
            case .createDirectory:
                if let existing = fileSystem.lstatIdentity(atPath: op.toPath) {
                    if existing.isDirectory {
                        skippedCount += 1
                        skippedReasons.append("Directory already exists: '\(op.toPath)'.")
                        await recordOperationResult(
                            op: op,
                            collisionStatus: .none,
                            collisionDetail: "Directory already exists.",
                            executionStatus: .skipped,
                            errorMessage: nil
                        )
                    } else {
                        skippedCount += 1
                        hadSelectedSkipOrFailure = true
                        let detail = "Cannot create directory because a file exists at '\(op.toPath)'."
                        skippedReasons.append(detail)
                        await recordOperationResult(
                            op: op,
                            collisionStatus: .collision,
                            collisionDetail: detail,
                            executionStatus: .skipped,
                            errorMessage: nil
                        )
                    }
                    continue
                }

                do {
                    try fileSystem.createDirectory(atPath: op.toPath)
                    journalEntries.append(
                        JournalEntry(
                            sequenceNo: journalSequence,
                            opKind: .createDirectory,
                            fromPath: nil,
                            toPath: op.toPath,
                            wasCrossVolume: false
                        )
                    )
                    journalSequence += 1
                    appliedCount += 1
                    await recordOperationResult(
                        op: op,
                        collisionStatus: .none,
                        collisionDetail: nil,
                        executionStatus: .applied,
                        errorMessage: nil
                    )
                } catch {
                    failedCount += 1
                    hadSelectedSkipOrFailure = true
                    let message = "Failed to create directory '\(op.toPath)': \(error)"
                    errors.append(message)
                    await recordOperationResult(
                        op: op,
                        collisionStatus: op.collisionStatus,
                        collisionDetail: op.collisionDetail,
                        executionStatus: .failed,
                        errorMessage: message
                    )
                }

            case .rename, .move, .copy:
                guard let fromPath = op.fromPath else {
                    failedCount += 1
                    hadSelectedSkipOrFailure = true
                    let message = "Missing source path for \(op.opKind.rawValue) to '\(op.toPath)'."
                    errors.append(message)
                    await recordOperationResult(
                        op: op,
                        collisionStatus: op.collisionStatus,
                        collisionDetail: op.collisionDetail,
                        executionStatus: .failed,
                        errorMessage: message
                    )
                    continue
                }

                guard let sourceIdentity = fileSystem.lstatIdentity(atPath: fromPath) else {
                    failedCount += 1
                    hadSelectedSkipOrFailure = true
                    let message = FileSystemError.sourceMissing(fromPath).description
                    errors.append(message)
                    await recordOperationResult(
                        op: op,
                        collisionStatus: op.collisionStatus,
                        collisionDetail: op.collisionDetail,
                        executionStatus: .failed,
                        errorMessage: message
                    )
                    continue
                }

                let fromDir = OrganiserPathUtilities.parentDirectory(of: fromPath)
                let toDir = OrganiserPathUtilities.parentDirectory(of: op.toPath)
                let fromName = OrganiserPathUtilities.lastComponent(of: fromPath)
                let toName = OrganiserPathUtilities.lastComponent(of: op.toPath)

                // Exact no-op guard.
                if fromPath == op.toPath {
                    skippedCount += 1
                    let detail = "Source and destination are identical: '\(op.toPath)'."
                    skippedReasons.append(detail)
                    await recordOperationResult(
                        op: op,
                        collisionStatus: .none,
                        collisionDetail: detail,
                        executionStatus: .skipped,
                        errorMessage: nil
                    )
                    continue
                }

                // Ensure destination parent exists before executing the file op.
                guard let parentIdentity = fileSystem.statIdentity(atPath: toDir), parentIdentity.isDirectory else {
                    failedCount += 1
                    hadSelectedSkipOrFailure = true
                    let message = "Destination parent directory does not exist: '\(toDir)'."
                    errors.append(message)
                    await recordOperationResult(
                        op: op,
                        collisionStatus: op.collisionStatus,
                        collisionDetail: op.collisionDetail,
                        executionStatus: .failed,
                        errorMessage: message
                    )
                    continue
                }

                // Re-check no-overwrite collision guard immediately before writing.
                let isCaseOnlySameInode: Bool
                if let destIdentity = fileSystem.lstatIdentity(atPath: op.toPath) {
                    let sameIdentity = destIdentity.device == sourceIdentity.device && destIdentity.inode == sourceIdentity.inode
                    let caseOnlyDiff =
                        fileSystem.canonicalPath(forPath: fromDir).lowercased() == fileSystem.canonicalPath(forPath: toDir).lowercased()
                        && fromName.lowercased() == toName.lowercased()
                        && fromName != toName
                    if sameIdentity && caseOnlyDiff && op.opKind != .copy {
                        isCaseOnlySameInode = true
                    } else {
                        skippedCount += 1
                        hadSelectedSkipOrFailure = true
                        let detail = "Collision — destination already exists and will not be overwritten: '\(op.toPath)'."
                        skippedReasons.append(detail)
                        await recordOperationResult(
                            op: op,
                            collisionStatus: .collision,
                            collisionDetail: detail,
                            executionStatus: .skipped,
                            errorMessage: nil
                        )
                        continue
                    }
                } else {
                    isCaseOnlySameInode = false
                }

                let isCrossVolume: Bool
                do {
                    let fromVolume = try volumeProvider.volumeID(forPath: fromPath)
                    let toVolume = try volumeProvider.volumeID(forPath: op.toPath)
                    isCrossVolume = (fromVolume != toVolume)
                } catch {
                    failedCount += 1
                    hadSelectedSkipOrFailure = true
                    let message = "Volume check failed for '\(fromPath)' -> '\(op.toPath)': \(error)"
                    errors.append(message)
                    await recordOperationResult(
                        op: op,
                        collisionStatus: op.collisionStatus,
                        collisionDetail: op.collisionDetail,
                        executionStatus: .failed,
                        errorMessage: message
                    )
                    continue
                }

                // Execute copy or move/rename.
                var destinationCreatedByThisOp = false
                do {
                    let appliedDestIdentity: FileIdentity
                    let journalOpKind: JournalOperationKind

                    if op.opKind == .copy {
                        destinationCreatedByThisOp = true
                        try fileSystem.copyItem(fromPath: fromPath, toPath: op.toPath)
                        guard let destID = fileSystem.lstatIdentity(atPath: op.toPath),
                              destID.size == sourceIdentity.size else {
                            let actualSize = fileSystem.lstatIdentity(atPath: op.toPath)?.size ?? -1
                            throw FileSystemError.verificationFailed(sourceSize: sourceIdentity.size, destSize: actualSize)
                        }
                        appliedDestIdentity = destID
                        journalOpKind = .copy
                    } else if isCrossVolume {
                        destinationCreatedByThisOp = true
                        try fileSystem.copyItem(fromPath: fromPath, toPath: op.toPath)
                        guard let destID = fileSystem.lstatIdentity(atPath: op.toPath),
                              destID.size == sourceIdentity.size else {
                            let actualSize = fileSystem.lstatIdentity(atPath: op.toPath)?.size ?? -1
                            throw FileSystemError.verificationFailed(sourceSize: sourceIdentity.size, destSize: actualSize)
                        }
                        // Verification passed — only now remove the source file per SPEC.md §8.
                        try fileSystem.removeVerifiedMovedSource(atPath: fromPath)
                        appliedDestIdentity = destID
                        journalOpKind = .move
                    } else {
                        if op.opKind == .rename || isCaseOnlySameInode {
                            try fileSystem.renameItem(fromPath: fromPath, toPath: op.toPath)
                            journalOpKind = .rename
                        } else {
                            try fileSystem.moveItem(fromPath: fromPath, toPath: op.toPath)
                            journalOpKind = .move
                        }
                        guard let destID = fileSystem.lstatIdentity(atPath: op.toPath) else {
                            throw FileSystemError.operationFailed("Destination missing after move: '\(op.toPath)'.")
                        }
                        appliedDestIdentity = destID
                    }

                    journalEntries.append(
                        JournalEntry(
                            sequenceNo: journalSequence,
                            opKind: journalOpKind,
                            fromPath: fromPath,
                            toPath: op.toPath,
                            wasCrossVolume: isCrossVolume,
                            appliedDestSize: appliedDestIdentity.size,
                            appliedDestMtimeNs: appliedDestIdentity.mtimeNs
                        )
                    )
                    journalSequence += 1
                    appliedCount += 1

                    if journalOpKind == .rename || journalOpKind == .move {
                        try await relocateInventory(
                            op: op,
                            fromPath: fromPath,
                            toPath: op.toPath,
                            destRoot: destRoot,
                            newMtimeNs: appliedDestIdentity.mtimeNs
                        )
                    }

                    await recordOperationResult(
                        op: op,
                        collisionStatus: isCaseOnlySameInode ? .caseOnlyRename : .none,
                        collisionDetail: isCaseOnlySameInode ? "Case-only rename completed." : nil,
                        executionStatus: .applied,
                        errorMessage: nil
                    )
                } catch {
                    // Clean up partial destination ONLY if this operation created it (never pre-existing files).
                    if destinationCreatedByThisOp {
                        if case FileSystemError.destinationExists = error {
                            // Another process created the file first; leave it untouched.
                        } else {
                            try? fileSystem.removePartialFailedDestination(atPath: op.toPath)
                        }
                    }

                    failedCount += 1
                    hadSelectedSkipOrFailure = true
                    let message = "Failed \(op.opKind.rawValue) '\(fromPath)' -> '\(op.toPath)': \(error)"
                    errors.append(message)
                    await recordOperationResult(
                        op: op,
                        collisionStatus: op.collisionStatus,
                        collisionDetail: op.collisionDetail,
                        executionStatus: .failed,
                        errorMessage: message
                    )
                }
            }
        }

        let appliedAt = Date()
        var batchID: Int64?
        if !journalEntries.isEmpty {
            let batchMode: JournalBatchMode = plan.mode == .copy ? .copy : .move
            let batchStatus: JournalBatchStatus = hadSelectedSkipOrFailure ? .partiallyApplied : .applied
            let batch = try await journal.createBatch(
                planID: plan.id,
                mode: batchMode,
                status: batchStatus,
                entries: journalEntries,
                appliedAt: appliedAt
            )
            batchID = batch.id
        }

        if let planID = plan.id, let planRepository {
            let newStatus: PlanStatus
            if appliedCount > 0 && !hadSelectedSkipOrFailure {
                newStatus = .applied
            } else if appliedCount > 0 {
                newStatus = .partiallyApplied
            } else {
                newStatus = plan.status
            }
            try await planRepository.updatePlanStatus(
                id: planID,
                status: newStatus,
                isDryRun: false,
                appliedAt: appliedCount > 0 ? appliedAt : nil
            )
        }

        if let activityRepository {
            let level: ActivityLevel
            if failedCount > 0 && appliedCount == 0 {
                level = .error
            } else if failedCount > 0 || !skippedReasons.isEmpty {
                level = .warning
            } else {
                level = .info
            }
            let detailLines = (skippedReasons + errors)
            _ = try? await activityRepository.append(
                level: level,
                category: .apply,
                message: "Applied plan (\(plan.mode.displayName)): \(appliedCount) applied, \(skippedCount) skipped, \(failedCount) failed.",
                detail: detailLines.isEmpty ? nil : detailLines.joined(separator: "\n"),
                at: appliedAt
            )
        }

        return PlanApplyReport(
            planID: plan.id,
            batchID: batchID,
            isDryRun: false,
            appliedCount: appliedCount,
            skippedCount: skippedCount,
            failedCount: failedCount,
            errors: errors,
            skippedReasons: skippedReasons
        )
    }

    private func isOperationSelected(_ op: PlanOperation, selectedOperationIDs: Set<Int64>?) -> Bool {
        if let selectedOperationIDs {
            guard let id = op.id else { return false }
            return selectedOperationIDs.contains(id)
        }
        return op.isSelected
    }

    private func relocateInventory(
        op: PlanOperation,
        fromPath: String,
        toPath: String,
        destRoot: LibraryRoot,
        newMtimeNs: Int64
    ) async throws {
        guard let inventoryRepository else { return }
        let newFilename = OrganiserPathUtilities.lastComponent(of: toPath)
        let newRelativePath = OrganiserPathUtilities.relativePath(of: toPath, fromRoot: destRoot.path)

        if op.companionFileID != nil {
            try await inventoryRepository.relocateCompanionFile(
                fromPath: fromPath,
                toPath: toPath,
                newRootID: op.destinationRootID,
                newFilename: newFilename,
                newMtimeNs: newMtimeNs
            )
        } else {
            try await inventoryRepository.relocateMediaItem(
                fromPath: fromPath,
                toPath: toPath,
                newRootID: op.destinationRootID,
                newRelativePath: newRelativePath,
                newFilename: newFilename,
                newMtimeNs: newMtimeNs
            )
        }
    }

    private func recordOperationResult(
        op: PlanOperation,
        collisionStatus: CollisionStatus,
        collisionDetail: String?,
        executionStatus: ExecutionStatus,
        errorMessage: String?
    ) async {
        guard let opID = op.id, let planRepository else { return }
        try? await planRepository.updateOperationResult(
            id: opID,
            collisionStatus: collisionStatus,
            collisionDetail: collisionDetail,
            executionStatus: executionStatus,
            errorMessage: errorMessage
        )
    }
}
