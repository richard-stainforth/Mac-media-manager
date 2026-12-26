import Foundation

/// Replays the most recent undoable journal batch in reverse `sequence_no` order without ever
/// silently deleting copied files, downloaded posters, modified files, or non-empty directories.
public struct UndoService: Sendable {
    private let fileSystem: FileSystemProtocol
    private let volumeProvider: VolumeProvider
    private let journal: OperationJournal
    private let inventoryRepository: MediaInventoryRepository?
    private let activityRepository: ActivityRepository?

    public init(
        fileSystem: FileSystemProtocol = LocalFileSystem(),
        volumeProvider: VolumeProvider = LocalVolumeProvider(),
        journal: OperationJournal,
        inventoryRepository: MediaInventoryRepository? = nil,
        activityRepository: ActivityRepository? = nil
    ) {
        self.fileSystem = fileSystem
        self.volumeProvider = volumeProvider
        self.journal = journal
        self.inventoryRepository = inventoryRepository
        self.activityRepository = activityRepository
    }

    public func undoLastApply(roots: [LibraryRoot]? = nil) async throws -> UndoReport {
        guard let (batch, entries) = try await journal.fetchLatestUndoableBatch() else {
            return UndoReport(messages: ["No undoable batch found."])
        }

        var undoneCount = 0
        var skippedCount = 0
        var failedCount = 0
        var messages: [String] = []
        var entryStatuses: [UndoStatus] = []

        let reversedEntries = entries.sorted { $0.sequenceNo > $1.sequenceNo }

        for entry in reversedEntries {
            if entry.undoStatus != .notUndone {
                entryStatuses.append(entry.undoStatus)
                continue
            }

            switch entry.opKind {
            case .copy:
                let detail = "Copy left in place — remove unwanted copies from Duplicates via Trash: '\(entry.toPath)'."
                await updateEntry(entry, status: .skippedCopy, detail: detail)
                skippedCount += 1
                messages.append(detail)
                entryStatuses.append(.skippedCopy)
                _ = try? await activityRepository?.append(
                    level: .info,
                    category: .undo,
                    message: "Undo skipped copy (file left in place).",
                    detail: entry.toPath
                )

            case .posterDownload:
                let detail = "Downloaded poster left in place: '\(entry.toPath)'."
                await updateEntry(entry, status: .skippedDownload, detail: detail)
                skippedCount += 1
                messages.append(detail)
                entryStatuses.append(.skippedDownload)
                _ = try? await activityRepository?.append(
                    level: .info,
                    category: .undo,
                    message: "Undo skipped poster download (file left in place).",
                    detail: entry.toPath
                )

            case .createDirectory:
                guard let dirIdentity = fileSystem.lstatIdentity(atPath: entry.toPath) else {
                    let detail = "Created directory already missing: '\(entry.toPath)'."
                    await updateEntry(entry, status: .skippedMissing, detail: detail)
                    skippedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.skippedMissing)
                    continue
                }
                guard dirIdentity.isDirectory else {
                    let detail = "Path is no longer a directory: '\(entry.toPath)'."
                    await updateEntry(entry, status: .skippedModified, detail: detail)
                    skippedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.skippedModified)
                    continue
                }

                do {
                    let removed = try fileSystem.removeEmptyDirectory(atPath: entry.toPath)
                    if removed {
                        await updateEntry(entry, status: .undone, detail: nil)
                        undoneCount += 1
                        entryStatuses.append(.undone)
                    } else {
                        let detail = "Directory is not empty — left in place: '\(entry.toPath)'."
                        await updateEntry(entry, status: .skippedNonEmpty, detail: detail)
                        skippedCount += 1
                        messages.append(detail)
                        entryStatuses.append(.skippedNonEmpty)
                    }
                } catch {
                    let detail = "Failed to remove empty directory '\(entry.toPath)': \(error)"
                    await updateEntry(entry, status: .failed, detail: detail)
                    failedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.failed)
                }

            case .rename, .move:
                guard let fromPath = entry.fromPath else {
                    let detail = "Missing original path in journal for '\(entry.toPath)'."
                    await updateEntry(entry, status: .failed, detail: detail)
                    failedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.failed)
                    continue
                }

                guard let currentDestID = fileSystem.lstatIdentity(atPath: entry.toPath) else {
                    let detail = "Destination file is missing: '\(entry.toPath)'."
                    await updateEntry(entry, status: .skippedMissing, detail: detail)
                    skippedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.skippedMissing)
                    continue
                }

                if let expectedSize = entry.appliedDestSize, currentDestID.size != expectedSize {
                    let detail = "File size changed since apply (\(currentDestID.size) vs \(expectedSize) bytes): '\(entry.toPath)'."
                    await updateEntry(entry, status: .skippedModified, detail: detail)
                    skippedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.skippedModified)
                    continue
                }

                if let expectedMtimeNs = entry.appliedDestMtimeNs, currentDestID.mtimeNs != expectedMtimeNs {
                    let detail = "File modification time changed since apply: '\(entry.toPath)'."
                    await updateEntry(entry, status: .skippedModified, detail: detail)
                    skippedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.skippedModified)
                    continue
                }

                let isCaseOnlySameInode: Bool
                if let existingOriginID = fileSystem.lstatIdentity(atPath: fromPath) {
                    let sameIdentity = existingOriginID.device == currentDestID.device
                        && existingOriginID.inode == currentDestID.inode
                    let fromDir = OrganiserPathUtilities.parentDirectory(of: fromPath)
                    let toDir = OrganiserPathUtilities.parentDirectory(of: entry.toPath)
                    let fromName = OrganiserPathUtilities.lastComponent(of: fromPath)
                    let toName = OrganiserPathUtilities.lastComponent(of: entry.toPath)
                    let caseOnlyDiff =
                        fileSystem.canonicalPath(forPath: fromDir).lowercased() == fileSystem.canonicalPath(forPath: toDir).lowercased()
                        && fromName.lowercased() == toName.lowercased()
                        && fromName != toName
                    if sameIdentity && caseOnlyDiff {
                        isCaseOnlySameInode = true
                    } else {
                        let detail = "Original path is now occupied: '\(fromPath)'."
                        await updateEntry(entry, status: .skippedOccupied, detail: detail)
                        skippedCount += 1
                        messages.append(detail)
                        entryStatuses.append(.skippedOccupied)
                        continue
                    }
                } else {
                    isCaseOnlySameInode = false
                }

                let originParent = OrganiserPathUtilities.parentDirectory(of: fromPath)
                guard let parentID = fileSystem.statIdentity(atPath: originParent), parentID.isDirectory else {
                    let detail = "Original parent directory no longer exists: '\(originParent)'."
                    await updateEntry(entry, status: .failed, detail: detail)
                    failedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.failed)
                    continue
                }

                var createdOriginByCopy = false
                do {
                    let destVolume = try volumeProvider.volumeID(forPath: entry.toPath)
                    let originVolume = try volumeProvider.volumeID(forPath: fromPath)
                    let restoredID: FileIdentity

                    if destVolume != originVolume {
                        createdOriginByCopy = true
                        try fileSystem.copyItem(fromPath: entry.toPath, toPath: fromPath)
                        guard let copiedID = fileSystem.lstatIdentity(atPath: fromPath),
                              copiedID.size == currentDestID.size else {
                            let actualSize = fileSystem.lstatIdentity(atPath: fromPath)?.size ?? -1
                            throw FileSystemError.verificationFailed(sourceSize: currentDestID.size, destSize: actualSize)
                        }
                        // Verification passed — only now remove the moved copy per SPEC.md §8.
                        try fileSystem.removeVerifiedMovedSource(atPath: entry.toPath)
                        restoredID = copiedID
                    } else {
                        if entry.opKind == .rename || isCaseOnlySameInode {
                            try fileSystem.renameItem(fromPath: entry.toPath, toPath: fromPath)
                        } else {
                            try fileSystem.moveItem(fromPath: entry.toPath, toPath: fromPath)
                        }
                        guard let movedID = fileSystem.lstatIdentity(atPath: fromPath) else {
                            throw FileSystemError.operationFailed("Restored file missing at '\(fromPath)'.")
                        }
                        restoredID = movedID
                    }

                    if let inventoryRepository {
                        try await relocateInventoryBack(
                            inventoryRepository: inventoryRepository,
                            fromCurrentPath: entry.toPath,
                            toOriginalPath: fromPath,
                            newMtimeNs: restoredID.mtimeNs,
                            roots: roots
                        )
                    }

                    await updateEntry(entry, status: .undone, detail: nil)
                    undoneCount += 1
                    entryStatuses.append(.undone)
                } catch {
                    if createdOriginByCopy {
                        if case FileSystemError.destinationExists = error {
                            // Leave pre-existing file untouched.
                        } else {
                            try? fileSystem.removePartialFailedDestination(atPath: fromPath)
                        }
                    }
                    let detail = "Failed to undo '\(entry.toPath)' -> '\(fromPath)': \(error)"
                    await updateEntry(entry, status: .failed, detail: detail)
                    failedCount += 1
                    messages.append(detail)
                    entryStatuses.append(.failed)
                }
            }
        }

        let undoneAt = Date()
        let finalStatus: JournalBatchStatus = (skippedCount == 0 && failedCount == 0) ? .undone : .partiallyUndone
        if let batchID = batch.id {
            try await journal.updateBatchStatus(batchID: batchID, status: finalStatus, undoneAt: undoneAt)
        }

        if let activityRepository {
            let level: ActivityLevel
            if failedCount > 0 && undoneCount == 0 {
                level = .error
            } else if failedCount > 0 || skippedCount > 0 {
                level = .warning
            } else {
                level = .info
            }
            _ = try? await activityRepository.append(
                level: level,
                category: .undo,
                message: "Undo completed: \(undoneCount) undone, \(skippedCount) skipped, \(failedCount) failed.",
                detail: messages.isEmpty ? nil : messages.joined(separator: "\n"),
                at: undoneAt
            )
        }

        return UndoReport(
            batchID: batch.id,
            undoneCount: undoneCount,
            skippedCount: skippedCount,
            failedCount: failedCount,
            messages: messages,
            entryStatuses: entryStatuses
        )
    }

    private func updateEntry(_ entry: JournalEntry, status: UndoStatus, detail: String?) async {
        guard let entryID = entry.id else { return }
        try? await journal.updateEntryUndoStatus(entryID: entryID, status: status, detail: detail)
    }

    private func relocateInventoryBack(
        inventoryRepository: MediaInventoryRepository,
        fromCurrentPath: String,
        toOriginalPath: String,
        newMtimeNs: Int64,
        roots: [LibraryRoot]?
    ) async throws {
        let filename = OrganiserPathUtilities.lastComponent(of: toOriginalPath)
        var newRootID: Int64?
        var newRelativePath: String?

        if let roots,
           let match = LibraryRootRepository.preferredRoot(forAbsolutePath: toOriginalPath, among: roots) {
            newRootID = match.preferred.id
            newRelativePath = OrganiserPathUtilities.relativePath(of: toOriginalPath, fromRoot: match.preferred.path)
        }

        try await inventoryRepository.relocateMediaItem(
            fromPath: fromCurrentPath,
            toPath: toOriginalPath,
            newRootID: newRootID,
            newRelativePath: newRelativePath,
            newFilename: filename,
            newMtimeNs: newMtimeNs
        )
        try await inventoryRepository.relocateCompanionFile(
            fromPath: fromCurrentPath,
            toPath: toOriginalPath,
            newRootID: newRootID,
            newFilename: filename,
            newMtimeNs: newMtimeNs
        )
    }
}
