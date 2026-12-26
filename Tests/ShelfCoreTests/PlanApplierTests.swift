import Foundation
import Testing
@testable import ShelfCore

@Suite("Plan Applier Safety & Cross-Volume Tests")
struct PlanApplierTests {
    private struct Harness {
        let sandbox: TempSandbox
        let connection: SQLiteConnection
        let planRepo: PlanRepository
        let journal: OperationJournal
        let inventoryRepo: MediaInventoryRepository
        let activityRepo: ActivityRepository
        let sourceRoot: LibraryRoot
        let moviesRoot: LibraryRoot
    }

    private func makeHarness(sameRoot: Bool = false) async throws -> Harness {
        let sandbox = try TempSandbox(prefix: "shelf-applier")
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)
        let rootRepo = LibraryRootRepository(connection: connection)
        let planRepo = PlanRepository(connection: connection)
        let journal = OperationJournal(connection: connection)
        let inventoryRepo = MediaInventoryRepository(connection: connection)
        let activityRepo = ActivityRepository(connection: connection)

        let moviesURL = try sandbox.createDirectory("Movies")
        let sourceURL = sameRoot ? moviesURL : try sandbox.createDirectory("Source")
        let sourceRoot = try await rootRepo.upsert(LibraryRoot(role: .source, displayName: "Source", path: sourceURL.path))
        let moviesRoot = try await rootRepo.upsert(LibraryRoot(role: .moviesDestination, displayName: "Movies", path: moviesURL.path))

        return Harness(
            sandbox: sandbox,
            connection: connection,
            planRepo: planRepo,
            journal: journal,
            inventoryRepo: inventoryRepo,
            activityRepo: activityRepo,
            sourceRoot: sourceRoot,
            moviesRoot: moviesRoot
        )
    }

    @Test("Dry-run apply writes zero bytes and zero directories on disk")
    func dryRunWritesNothing() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let src = try h.sandbox.writeFile("Source/Avatar (2009).mkv", contents: Data("avatar".utf8))
        let destDir = h.sandbox.path(for: "Movies/Avatar (2009)")
        let destFile = h.sandbox.path(for: "Movies/Avatar (2009)/Avatar (2009).mkv")

        let plan = OrganisePlan(
            mode: .move,
            isDryRun: true,
            operations: [
                PlanOperation(sequenceNo: 1, opKind: .createDirectory, destinationRootID: h.moviesRoot.id!, toPath: destDir, reason: "mkdir"),
                PlanOperation(sequenceNo: 2, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: destFile, reason: "move")
            ]
        )

        let applier = PlanApplier(journal: h.journal, planRepository: h.planRepo, activityRepository: h.activityRepo)
        let report = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot])

        #expect(report.isDryRun == true)
        #expect(report.appliedCount == 0)
        #expect(report.batchID == nil)
        #expect(FileManager.default.fileExists(atPath: src.path))
        #expect(!FileManager.default.fileExists(atPath: destDir))
        #expect(!FileManager.default.fileExists(atPath: destFile))
    }

    @Test("Same-volume atomic move executes cleanly and journals exact before/after metadata")
    func sameVolumeAtomicMoveJournalsMetadata() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let payload = Data("same-volume-video-bytes".utf8)
        let src = try h.sandbox.writeFile("Source/Matrix (1999).mkv", contents: payload)
        let destDir = h.sandbox.path(for: "Movies/Matrix (1999)")
        let destFile = h.sandbox.path(for: "Movies/Matrix (1999)/Matrix (1999).mkv")

        let plan = try await h.planRepo.savePlan(
            OrganisePlan(
                mode: .move,
                isDryRun: false,
                operations: [
                    PlanOperation(sequenceNo: 1, opKind: .createDirectory, destinationRootID: h.moviesRoot.id!, toPath: destDir, reason: "mkdir"),
                    PlanOperation(sequenceNo: 2, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: destFile, reason: "move")
                ]
            )
        )

        let volumes = MockVolumeProvider(defaultVolumeID: "vol-1")
        let applier = PlanApplier(volumeProvider: volumes, journal: h.journal, planRepository: h.planRepo, activityRepository: h.activityRepo)
        let report = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)

        #expect(report.appliedCount == 2)
        #expect(report.failedCount == 0)
        #expect(!FileManager.default.fileExists(atPath: src.path))
        #expect(try Data(contentsOf: URL(fileURLWithPath: destFile)) == payload)

        let batchID = try #require(report.batchID)
        let entries = try await h.journal.fetchEntries(forBatchID: batchID)
        #expect(entries.count == 2)
        let moveEntry = try #require(entries.first { $0.opKind == .move })
        #expect(moveEntry.fromPath == src.path)
        #expect(moveEntry.toPath == destFile)
        #expect(moveEntry.wasCrossVolume == false)
        #expect(moveEntry.appliedDestSize == Int64(payload.count))
        #expect(moveEntry.appliedDestMtimeNs != nil)
    }

    @Test("Cross-volume Move copies, verifies exact size, and removes source only after verification")
    func crossVolumeMoveCopiesVerifiesAndRemovesSource() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let payload = Data(repeating: 0x5A, count: 4096)
        let src = try h.sandbox.writeFile("Source/Dune (2021).mkv", contents: payload)
        let destDir = try h.sandbox.createDirectory("Movies/Dune (2021)").path
        let destFile = "\(destDir)/Dune (2021).mkv"

        let volumes = MockVolumeProvider(mapping: [
            h.sourceRoot.path: "vol-source",
            h.moviesRoot.path: "vol-dest"
        ])
        let trackedFS = FailingCopyFileSystem()
        let plan = OrganisePlan(
            mode: .move,
            isDryRun: false,
            operations: [
                PlanOperation(sequenceNo: 1, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: destFile, reason: "cross-vol move")
            ]
        )

        let applier = PlanApplier(fileSystem: trackedFS, volumeProvider: volumes, journal: h.journal)
        let report = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)

        #expect(report.appliedCount == 1)
        #expect(report.failedCount == 0)
        #expect(trackedFS.copyAttempts.count == 1)
        #expect(trackedFS.removedVerifiedSources == [src.path])
        #expect(trackedFS.removedPartialDestinations.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: src.path))
        #expect(try Data(contentsOf: URL(fileURLWithPath: destFile)) == payload)

        let entries = try await h.journal.fetchEntries(forBatchID: try #require(report.batchID))
        #expect(entries[0].wasCrossVolume == true)
        #expect(entries[0].appliedDestSize == Int64(payload.count))
    }

    @Test("Cross-volume copy size mismatch leaves source intact, removes partial destination, and reports failure")
    func crossVolumeVerifyFailureRollsBackPartialDestination() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let payload = Data(repeating: 0x33, count: 2048)
        let src = try h.sandbox.writeFile("Source/Interstellar (2014).mkv", contents: payload)
        let destDir = try h.sandbox.createDirectory("Movies/Interstellar (2014)").path
        let destFile = "\(destDir)/Interstellar (2014).mkv"

        let volumes = MockVolumeProvider(mapping: [
            h.sourceRoot.path: "vol-a",
            h.moviesRoot.path: "vol-b"
        ])
        let failingFS = FailingCopyFileSystem(
            failuresByDestination: [destFile: .truncateToBytes(512)]
        )
        let plan = OrganisePlan(
            mode: .move,
            isDryRun: false,
            operations: [
                PlanOperation(sequenceNo: 1, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: destFile, reason: "cross-vol move")
            ]
        )

        let applier = PlanApplier(fileSystem: failingFS, volumeProvider: volumes, journal: h.journal, activityRepository: h.activityRepo)
        let report = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)

        #expect(report.appliedCount == 0)
        #expect(report.failedCount == 1)
        #expect(report.errors.first?.lowercased().contains("verification") == true)
        #expect(failingFS.removedVerifiedSources.isEmpty)
        #expect(failingFS.removedPartialDestinations == [destFile])
        // Source remains completely intact and partial destination was cleaned up.
        #expect(try Data(contentsOf: src) == payload)
        #expect(!FileManager.default.fileExists(atPath: destFile))
    }

    @Test("TOCTOU collision appearing before apply skips without overwriting pre-existing destination")
    func toctouCollisionSkipsWithoutOverwrite() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let src = try h.sandbox.writeFile("Source/Movie (2020).mkv", contents: Data("source-bytes".utf8))
        let existingBytes = Data("do-not-overwrite".utf8)
        let dest = try h.sandbox.writeFile("Movies/Movie (2020)/Movie (2020).mkv", contents: existingBytes)

        let plan = try await h.planRepo.savePlan(
            OrganisePlan(
                mode: .move,
                isDryRun: false,
                operations: [
                    PlanOperation(sequenceNo: 1, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: dest.path, reason: "move")
                ]
            )
        )

        let applier = PlanApplier(journal: h.journal, planRepository: h.planRepo)
        let report = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)

        #expect(report.appliedCount == 0)
        #expect(report.skippedCount == 1)
        #expect(try Data(contentsOf: src) == Data("source-bytes".utf8))
        #expect(try Data(contentsOf: dest) == existingBytes)

        let planID = try #require(plan.id)
        let updatedPlan = try #require(await h.planRepo.fetchPlan(id: planID))
        #expect(updatedPlan.operations[0].collisionStatus == .collision)
        #expect(updatedPlan.operations[0].executionStatus == .skipped)
    }

    @Test("Rejects ../ traversal and symlinks pointing outside destination root before writing")
    func rejectsPathTraversalAndSymlinkEscape() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let outsideDir = try h.sandbox.createDirectory("Outside")
        let src = try h.sandbox.writeFile("Source/Escape (2020).mkv", contents: Data("escape".utf8))
        let traversalPath = "\(h.moviesRoot.path)/../Outside/Escape (2020).mkv"
        let escapeLink = try h.sandbox.createSymlink("Movies/LinkOut", destinationPath: outsideDir.path)
        let symlinkTargetPath = "\(escapeLink.path)/Escape (2020).mkv"

        let plan = try await h.planRepo.savePlan(
            OrganisePlan(
                mode: .move,
                isDryRun: false,
                operations: [
                    PlanOperation(sequenceNo: 1, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: traversalPath, reason: "traversal"),
                    PlanOperation(sequenceNo: 2, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: symlinkTargetPath, reason: "symlink")
                ]
            )
        )

        let applier = PlanApplier(journal: h.journal, planRepository: h.planRepo)
        let report = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)

        #expect(report.appliedCount == 0)
        #expect(report.skippedCount == 2)
        #expect(FileManager.default.fileExists(atPath: src.path))
        #expect(!FileManager.default.fileExists(atPath: "\(outsideDir.path)/Escape (2020).mkv"))

        let planID = try #require(plan.id)
        let updatedPlan = try #require(await h.planRepo.fetchPlan(id: planID))
        #expect(updatedPlan.operations.allSatisfy { $0.collisionStatus == .outsideRoot && $0.executionStatus == .skipped })
    }

    @Test("Case-only same-inode rename succeeds without false collision")
    func caseOnlyRenameSameInodeSucceeds() async throws {
        let h = try await makeHarness(sameRoot: true)
        defer { h.sandbox.cleanup() }

        let originalURL = try h.sandbox.writeFile("Movies/avatar (2009).mkv", contents: Data("case-test".utf8))
        let renamedPath = h.sandbox.path(for: "Movies/Avatar (2009).mkv")
        let fs = LocalFileSystem()
        let beforeID = try #require(fs.lstatIdentity(atPath: originalURL.path))

        let plan = OrganisePlan(
            mode: .move,
            isDryRun: false,
            operations: [
                PlanOperation(
                    sequenceNo: 1,
                    opKind: .rename,
                    destinationRootID: h.moviesRoot.id!,
                    fromPath: originalURL.path,
                    toPath: renamedPath,
                    reason: "case fix",
                    collisionStatus: .caseOnlyRename
                )
            ]
        )

        let applier = PlanApplier(
            fileSystem: fs,
            volumeProvider: MockVolumeProvider(defaultVolumeID: "vol-1"),
            journal: h.journal
        )
        let report = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)

        #expect(report.appliedCount == 1)
        #expect(report.skippedCount == 0)
        #expect(report.failedCount == 0)
        let afterID = try #require(fs.lstatIdentity(atPath: renamedPath))
        #expect(afterID.inode == beforeID.inode)
        let entries = try FileManager.default.contentsOfDirectory(atPath: h.moviesRoot.path)
        #expect(entries.contains("Avatar (2009).mkv"))
        #expect(!entries.contains("avatar (2009).mkv"))
    }

    @Test("Same source == destination root organises safely in place and is idempotent")
    func sameRootOrganisesAndIsIdempotent() async throws {
        let h = try await makeHarness(sameRoot: true)
        defer { h.sandbox.cleanup() }

        let messyURL = try h.sandbox.writeFile("Movies/Avatar.2009.1080p.mkv", contents: Data("in-place".utf8))
        let item = try await h.inventoryRepo.upsertMediaItems([
            MediaItem(
                rootID: h.moviesRoot.id!,
                absolutePath: messyURL.path,
                relativePath: "Avatar.2009.1080p.mkv",
                filename: "Avatar.2009.1080p.mkv",
                fileExtension: "mkv",
                category: .video,
                classification: .movie,
                reviewStatus: .confirmed,
                fileSize: 8,
                mtimeNs: 1,
                parsedTitle: "Avatar",
                parsedYear: 2009,
                parsedResolution: "1080p"
            )
        ])[0]

        let builder = PlanBuilder()
        let firstPlan = builder.buildPlan(items: [item], roots: [h.sourceRoot, h.moviesRoot], mode: .move)
        #expect(!firstPlan.operations.isEmpty)

        let applier = PlanApplier(journal: h.journal, inventoryRepository: h.inventoryRepo)
        let firstReport = try await applier.apply(plan: firstPlan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)
        #expect(firstReport.failedCount == 0)
        #expect(FileManager.default.fileExists(atPath: h.sandbox.path(for: "Movies/Avatar (2009)/Avatar (2009).mkv")))

        let relocatedItems = try await h.inventoryRepo.fetchMediaItems(presentOnly: true)
        let replan = builder.buildPlan(items: relocatedItems, roots: [h.sourceRoot, h.moviesRoot], mode: .move)
        #expect(replan.operations.isEmpty)
    }
}
