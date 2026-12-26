import Foundation
import Testing
@testable import ShelfCore

@Suite("Trash Workflow & Safety Gate Tests")
struct TrashWorkflowTests {
    private struct Harness {
        let sandbox: TempSandbox
        let connection: SQLiteConnection
        let inventoryRepo: MediaInventoryRepository
        let duplicateRepo: DuplicateRepository
        let activityRepo: ActivityRepository
        let trashService: TempSandboxTrashService
        let coordinator: TrashCoordinator
        let sourceRoot: LibraryRoot
        let items: [MediaItem]
        let group: DuplicateGroup
    }

    private func makeThreeCopyGroup() async throws -> Harness {
        let sandbox = try TempSandbox(prefix: "shelf-trash")
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)

        let rootRepo = LibraryRootRepository(connection: connection)
        let inventoryRepo = MediaInventoryRepository(connection: connection)
        let duplicateRepo = DuplicateRepository(connection: connection)
        let activityRepo = ActivityRepository(connection: connection)

        let sourcePath = try sandbox.createDirectory("Source").path
        let sourceRoot = try await rootRepo.upsert(LibraryRoot(role: .source, displayName: "Source", path: sourcePath))

        let payload = Data(repeating: 0xAB, count: 4096)
        let urls = [
            try sandbox.writeFile("Source/keep.mkv", contents: payload),
            try sandbox.writeFile("Source/dup1.mkv", contents: payload),
            try sandbox.writeFile("Source/dup2.mkv", contents: payload)
        ]

        let drafts = urls.map { url in
            MediaItem(
                rootID: sourceRoot.id!,
                absolutePath: url.path,
                relativePath: url.lastPathComponent,
                filename: url.lastPathComponent,
                fileExtension: "mkv",
                category: .video,
                classification: .movie,
                reviewStatus: .confirmed,
                fileSize: Int64(payload.count),
                mtimeNs: 100
            )
        }
        let persistedItems = try await inventoryRepo.upsertMediaItems(drafts)

        let detector = DuplicateDetector(
            inventoryRepository: inventoryRepo,
            duplicateRepository: duplicateRepo,
            activityRepository: activityRepo
        )
        let groups = try await detector.detectDuplicates(items: persistedItems, roots: [sourceRoot])
        let group = try #require(groups.first)

        let trashService = TempSandboxTrashService(sandbox: sandbox)
        let coordinator = TrashCoordinator(
            trashService: trashService,
            duplicateRepository: duplicateRepo,
            inventoryRepository: inventoryRepo,
            activityRepository: activityRepo
        )

        return Harness(
            sandbox: sandbox,
            connection: connection,
            inventoryRepo: inventoryRepo,
            duplicateRepo: duplicateRepo,
            activityRepo: activityRepo,
            trashService: trashService,
            coordinator: coordinator,
            sourceRoot: sourceRoot,
            items: persistedItems,
            group: group
        )
    }

    @Test("Rejects empty, whitespace, wrong, and non-numeric typed counts without trashing any file")
    func rejectsInvalidTypedConfirmationCounts() async throws {
        let h = try await makeThreeCopyGroup()
        defer { h.sandbox.cleanup() }

        let targetID = try #require(h.group.nonKeeperActiveMembers.first?.mediaItemID)

        // Empty selection rejected.
        await #expect(throws: TrashCoordinatorError.emptySelection) {
            _ = try await h.coordinator.moveToTrash(
                request: TrashBatchRequest(mediaItemIDs: [], typedConfirmationCount: "0"),
                groups: [h.group]
            )
        }

        let invalidInputs = ["", "   ", "0", "2", "one", " 1", "1 "]
        for input in invalidInputs {
            await #expect(throws: TrashCoordinatorError.confirmationCountMismatch(expected: 1, received: input)) {
                _ = try await h.coordinator.moveToTrash(
                    request: TrashBatchRequest(mediaItemIDs: [targetID], typedConfirmationCount: input),
                    groups: [h.group]
                )
            }
        }

        #expect(h.trashService.trashedURLs.isEmpty)
        for item in h.items {
            #expect(FileManager.default.fileExists(atPath: item.absolutePath))
        }
    }

    @Test("Refuses trashing all copies in a duplicate group to preserve at least one copy")
    func refusesTrashingAllCopies() async throws {
        let h = try await makeThreeCopyGroup()
        defer { h.sandbox.cleanup() }

        let allIDs = h.group.activeMembers.map(\.mediaItemID)
        await #expect(throws: TrashCoordinatorError.wouldLeaveZeroCopies(groupID: h.group.id)) {
            _ = try await h.coordinator.moveToTrash(
                request: TrashBatchRequest(mediaItemIDs: allIDs, typedConfirmationCount: String(allIDs.count)),
                groups: [h.group]
            )
        }

        #expect(h.trashService.trashedURLs.isEmpty)
        for item in h.items {
            #expect(FileManager.default.fileExists(atPath: item.absolutePath))
        }
    }

    @Test("Recomputes and prunes duplicate_groups.member_count post-trash, moves files to .SandboxTrash, and logs to activity_log")
    func trashesToSandboxTrashRecomputesAndLogs() async throws {
        let h = try await makeThreeCopyGroup()
        defer { h.sandbox.cleanup() }

        let nonKeepers = h.group.nonKeeperActiveMembers
        #expect(nonKeepers.count == 2)
        let firstTrashID = nonKeepers[0].mediaItemID
        let secondTrashID = nonKeepers[1].mediaItemID
        let keeperID = try #require(h.group.keeperMember?.mediaItemID)
        let firstPath = try #require(h.items.first { $0.id == firstTrashID }?.absolutePath)
        let secondPath = try #require(h.items.first { $0.id == secondTrashID }?.absolutePath)
        let keeperPath = try #require(h.items.first { $0.id == keeperID }?.absolutePath)

        // Step 1: trash 1 of 3 copies -> member_count drops from 3 to 2.
        let firstResult = try await h.coordinator.moveToTrash(
            request: TrashBatchRequest(mediaItemIDs: [firstTrashID], typedConfirmationCount: "1"),
            groups: [h.group]
        )
        #expect(firstResult.trashedPaths == [firstPath])
        #expect(firstResult.remainingGroupCount == 1)
        #expect(firstResult.clearedGroupCount == 0)

        let dbCountRows = try await h.connection.query("SELECT member_count FROM duplicate_groups WHERE id = ?;", bindings: [.integer(try #require(h.group.id))])
        #expect(dbCountRows.first?.int("member_count") == 2)

        let groupsAfterFirst = try await h.duplicateRepo.fetchGroups()
        #expect(groupsAfterFirst.count == 1)
        #expect(groupsAfterFirst[0].memberCount == 2)

        // Verify file was physically moved to .SandboxTrash (never removed via rm/removeItem).
        #expect(!FileManager.default.fileExists(atPath: firstPath))
        let trashedName1 = URL(fileURLWithPath: firstPath).lastPathComponent
        #expect(FileManager.default.fileExists(atPath: h.trashService.trashDirectoryURL.appendingPathComponent(trashedName1).path))

        // Step 2: trash 2nd duplicate -> only keeper remains -> group pruned.
        let secondResult = try await h.coordinator.moveToTrash(
            request: TrashBatchRequest(mediaItemIDs: [secondTrashID], typedConfirmationCount: "1"),
            groups: groupsAfterFirst
        )
        #expect(secondResult.trashedPaths == [secondPath])
        #expect(secondResult.remainingGroupCount == 0)
        #expect(secondResult.clearedGroupCount == 1)

        let remainingRows = try await h.connection.query("SELECT COUNT(*) AS count FROM duplicate_groups;")
        #expect(remainingRows.first?.int("count") == 0)
        #expect(FileManager.default.fileExists(atPath: keeperPath))
        #expect(!FileManager.default.fileExists(atPath: secondPath))

        let trashedName2 = URL(fileURLWithPath: secondPath).lastPathComponent
        #expect(FileManager.default.fileExists(atPath: h.trashService.trashDirectoryURL.appendingPathComponent(trashedName2).path))
        #expect(h.trashService.trashedURLs.map(\.path) == [firstPath, secondPath])

        let activities = try await h.activityRepo.fetchRecent(limit: 20)
        let trashEntries = activities.filter { $0.category == .trash }
        #expect(trashEntries.contains { $0.detail?.contains(firstPath) == true })
        #expect(trashEntries.contains { $0.detail?.contains(secondPath) == true })

        let trashedItemRecord = try await h.inventoryRepo.fetchMediaItem(byID: firstTrashID)
        #expect(trashedItemRecord?.isPresent == false)
    }
}
