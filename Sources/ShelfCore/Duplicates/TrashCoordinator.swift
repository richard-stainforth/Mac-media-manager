import Foundation

public enum TrashCoordinatorError: Error, Sendable, Equatable, CustomStringConvertible {
    case emptySelection
    case confirmationCountMismatch(expected: Int, received: String)
    case wouldLeaveZeroCopies(groupID: Int64?)
    case itemNotFound(Int64)
    case duplicateGroupRequired(Int64)

    public var description: String {
        switch self {
        case .emptySelection:
            return "Select at least one duplicate file to move to Trash."
        case let .confirmationCountMismatch(expected, received):
            return "Confirmation count mismatch: expected '\(expected)', received '\(received)'."
        case let .wouldLeaveZeroCopies(groupID):
            if let groupID {
                return "Cannot move files to Trash because duplicate group \(groupID) would have zero remaining copies."
            }
            return "Cannot move files to Trash because a duplicate group would have zero remaining copies."
        case let .itemNotFound(mediaItemID):
            return "Media item \(mediaItemID) could not be found."
        case let .duplicateGroupRequired(mediaItemID):
            return "Media item \(mediaItemID) is not an active member of any duplicate group and cannot be moved to Trash."
        }
    }
}

public struct TrashCoordinator: Sendable {
    private let trashService: FileTrashing
    private let duplicateRepository: DuplicateRepository
    private let inventoryRepository: MediaInventoryRepository
    private let activityRepository: ActivityRepository

    public init(
        trashService: FileTrashing,
        duplicateRepository: DuplicateRepository,
        inventoryRepository: MediaInventoryRepository,
        activityRepository: ActivityRepository
    ) {
        self.trashService = trashService
        self.duplicateRepository = duplicateRepository
        self.inventoryRepository = inventoryRepository
        self.activityRepository = activityRepository
    }

    /// Validates duplicate-only Trash invariants, invokes the platform `FileTrashing` service,
    /// updates duplicate groups and inventory presence, and records every trashed path in `activity_log`.
    public func moveToTrash(
        request: TrashBatchRequest,
        groups: [DuplicateGroup]
    ) async throws -> TrashResult {
        // 1. Deduplicate selection and reject empty batches.
        var seen = Set<Int64>()
        let uniqueIDs = request.mediaItemIDs.filter { seen.insert($0).inserted }
        guard !uniqueIDs.isEmpty else {
            throw TrashCoordinatorError.emptySelection
        }

        // 2. Enforce exact integer string confirmation (reject whitespace, non-numeric, or wrong counts).
        let expectedConfirmation = String(uniqueIDs.count)
        guard request.typedConfirmationCount == expectedConfirmation else {
            throw TrashCoordinatorError.confirmationCountMismatch(
                expected: uniqueIDs.count,
                received: request.typedConfirmationCount
            )
        }

        // 3. Map active duplicate members across provided groups.
        var activeMembership: [Int64: (groupIndex: Int, group: DuplicateGroup, member: DuplicateMember)] = [:]
        for (groupIndex, group) in groups.enumerated() {
            for member in group.activeMembers {
                activeMembership[member.mediaItemID] = (groupIndex, group, member)
            }
        }

        // Verify every requested ID belongs to an active duplicate member and resolve its file path.
        var itemsToTrash: [MediaItem] = []
        itemsToTrash.reserveCapacity(uniqueIDs.count)
        var affectedGroupIndices: [Int] = []
        var seenGroupIndices = Set<Int>()

        for mediaItemID in uniqueIDs {
            guard let entry = activeMembership[mediaItemID] else {
                if try await inventoryRepository.fetchMediaItem(byID: mediaItemID) != nil {
                    throw TrashCoordinatorError.duplicateGroupRequired(mediaItemID)
                }
                throw TrashCoordinatorError.itemNotFound(mediaItemID)
            }

            let resolvedItem: MediaItem
            if let transientItem = entry.member.item {
                resolvedItem = transientItem
            } else if let fetched = try await inventoryRepository.fetchMediaItem(byID: mediaItemID) {
                resolvedItem = fetched
            } else {
                throw TrashCoordinatorError.itemNotFound(mediaItemID)
            }

            itemsToTrash.append(resolvedItem)
            if seenGroupIndices.insert(entry.groupIndex).inserted {
                affectedGroupIndices.append(entry.groupIndex)
            }
        }

        // Enforce that at least one active copy remains in every affected duplicate group.
        let requestedIDSet = Set(uniqueIDs)
        for groupIndex in affectedGroupIndices {
            let group = groups[groupIndex]
            let activeIDs = Set(group.activeMembers.map(\.mediaItemID))
            let remainingActive = activeIDs.subtracting(requestedIDSet)
            guard !remainingActive.isEmpty else {
                throw TrashCoordinatorError.wouldLeaveZeroCopies(groupID: group.id)
            }
        }

        // 4. Delegate deletion strictly to platform Trash (`FileTrashing`).
        let urls = itemsToTrash.map { URL(fileURLWithPath: $0.absolutePath) }
        let outcomes: [TrashedFileOutcome]
        do {
            outcomes = try await trashService.moveToTrash(urls)
        } catch {
            _ = try? await activityRepository.append(
                level: .error,
                category: .trash,
                message: "Failed to move \(urls.count) duplicate file(s) to Trash.",
                detail: String(describing: error)
            )
            throw error
        }

        // 5. Update duplicate groups, inventory presence, and append exact trashed paths to Activity.
        let now = Date()
        let (remainingGroupCount, clearedGroupCount) = try await duplicateRepository.markMembersTrashed(
            mediaItemIDs: uniqueIDs,
            at: now
        )
        try await inventoryRepository.markMediaItemsNotPresent(ids: uniqueIDs)

        let trashedPaths = outcomes.map(\.originalPath)
        for outcome in outcomes {
            let filename = URL(fileURLWithPath: outcome.originalPath).lastPathComponent
            let detail: String
            if let trashedDestination = outcome.trashedPath {
                detail = "\(outcome.originalPath)\nTrash destination: \(trashedDestination)"
            } else {
                detail = outcome.originalPath
            }
            _ = try await activityRepository.append(
                level: .info,
                category: .trash,
                message: "Moved duplicate to Trash: \(filename)",
                detail: detail,
                at: now
            )
        }

        return TrashResult(
            trashedPaths: trashedPaths,
            remainingGroupCount: remainingGroupCount,
            clearedGroupCount: clearedGroupCount
        )
    }
}
