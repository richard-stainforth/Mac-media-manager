import Foundation
import Testing
@testable import ShelfCore

@Suite("Operation Journal & Undo Service Tests")
struct OperationJournalUndoTests {
    private struct Harness {
        let sandbox: TempSandbox
        let connection: SQLiteConnection
        let journal: OperationJournal
        let activityRepo: ActivityRepository
        let sourceRoot: LibraryRoot
        let moviesRoot: LibraryRoot
        let fs: LocalFileSystem
    }

    private func makeHarness() async throws -> Harness {
        let sandbox = try TempSandbox(prefix: "shelf-undo")
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)
        let rootRepo = LibraryRootRepository(connection: connection)
        let journal = OperationJournal(connection: connection)
        let activityRepo = ActivityRepository(connection: connection)

        let sourcePath = try sandbox.createDirectory("Source").path
        let moviesPath = try sandbox.createDirectory("Movies").path
        let sourceRoot = try await rootRepo.upsert(LibraryRoot(role: .source, displayName: "Source", path: sourcePath))
        let moviesRoot = try await rootRepo.upsert(LibraryRoot(role: .moviesDestination, displayName: "Movies", path: moviesPath))

        return Harness(
            sandbox: sandbox,
            connection: connection,
            journal: journal,
            activityRepo: activityRepo,
            sourceRoot: sourceRoot,
            moviesRoot: moviesRoot,
            fs: LocalFileSystem()
        )
    }

    @Test("Reverses rename and move entries, removes newly created empty dirs, and leaves non-empty dirs intact")
    func reverseReplayAndEmptyDirCleanup() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let srcMove = try h.sandbox.writeFile("Source/Movie A.mkv", contents: Data("movie-a".utf8))
        let srcRename = try h.sandbox.writeFile("Source/movie b.mkv", contents: Data("movie-b".utf8))
        let emptyDir = h.sandbox.path(for: "Movies/Movie A (2020)")
        let movedDest = "\(emptyDir)/Movie A (2020).mkv"
        let nonEmptyDir = h.sandbox.path(for: "Movies/KeepMe")
        let renamedDest = h.sandbox.path(for: "Source/Movie B (2021).mkv")

        let plan = OrganisePlan(
            mode: .move,
            isDryRun: false,
            operations: [
                PlanOperation(sequenceNo: 1, opKind: .createDirectory, destinationRootID: h.moviesRoot.id!, toPath: emptyDir, reason: "mkdir empty"),
                PlanOperation(sequenceNo: 2, opKind: .createDirectory, destinationRootID: h.moviesRoot.id!, toPath: nonEmptyDir, reason: "mkdir nonempty"),
                PlanOperation(sequenceNo: 3, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: srcMove.path, toPath: movedDest, reason: "move"),
                PlanOperation(sequenceNo: 4, opKind: .rename, destinationRootID: h.sourceRoot.id!, fromPath: srcRename.path, toPath: renamedDest, reason: "rename")
            ]
        )

        let applier = PlanApplier(fileSystem: h.fs, journal: h.journal, activityRepository: h.activityRepo)
        let applyReport = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)
        #expect(applyReport.appliedCount == 4)

        // Add an extra file inside nonEmptyDir so Undo must leave it intact.
        let bystander = try h.sandbox.writeFile("Movies/KeepMe/bystander.txt", contents: Data("keep".utf8))

        let undoService = UndoService(fileSystem: h.fs, journal: h.journal, activityRepository: h.activityRepo)
        let undoReport = try await undoService.undoLastApply(roots: [h.sourceRoot, h.moviesRoot])

        #expect(undoReport.undoneCount == 3)
        #expect(undoReport.skippedCount == 1)
        #expect(undoReport.failedCount == 0)
        #expect(FileManager.default.fileExists(atPath: srcMove.path))
        #expect(FileManager.default.fileExists(atPath: srcRename.path))
        #expect(!FileManager.default.fileExists(atPath: movedDest))
        #expect(!FileManager.default.fileExists(atPath: renamedDest))
        #expect(!FileManager.default.fileExists(atPath: emptyDir))
        #expect(FileManager.default.fileExists(atPath: nonEmptyDir))
        #expect(FileManager.default.fileExists(atPath: bystander.path))

        let entries = try await h.journal.fetchEntries(forBatchID: try #require(applyReport.batchID))
        let nonEmptyEntry = try #require(entries.first { $0.toPath == nonEmptyDir })
        #expect(nonEmptyEntry.undoStatus == .skippedNonEmpty)
    }

    @Test("Skips modified files when size or mtime changed after apply with clear explanation")
    func skipsModifiedSizeOrMtime() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let srcSize = try h.sandbox.writeFile("Source/SizeChange.mkv", contents: Data("12345".utf8))
        let srcMtime = try h.sandbox.writeFile("Source/MtimeChange.mkv", contents: Data("abcde".utf8))
        let destSize = h.sandbox.path(for: "Movies/SizeChange.mkv")
        let destMtime = h.sandbox.path(for: "Movies/MtimeChange.mkv")

        let plan = OrganisePlan(
            mode: .move,
            isDryRun: false,
            operations: [
                PlanOperation(sequenceNo: 1, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: srcSize.path, toPath: destSize, reason: "move1"),
                PlanOperation(sequenceNo: 2, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: srcMtime.path, toPath: destMtime, reason: "move2")
            ]
        )

        let applier = PlanApplier(fileSystem: h.fs, journal: h.journal)
        let applyReport = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)
        #expect(applyReport.appliedCount == 2)

        // Modify size of first destination file.
        try Data("123456789".utf8).write(to: URL(fileURLWithPath: destSize))
        // Modify mtime only of second destination file (same 5-byte size).
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(3600)],
            ofItemAtPath: destMtime
        )

        let undoService = UndoService(fileSystem: h.fs, journal: h.journal, activityRepository: h.activityRepo)
        let undoReport = try await undoService.undoLastApply()

        #expect(undoReport.undoneCount == 0)
        #expect(undoReport.skippedCount == 2)
        #expect(undoReport.entryStatuses == [.skippedModified, .skippedModified])
        #expect(undoReport.messages.contains { $0.lowercased().contains("size changed") })
        #expect(undoReport.messages.contains { $0.lowercased().contains("modification time changed") })
        #expect(FileManager.default.fileExists(atPath: destSize))
        #expect(FileManager.default.fileExists(atPath: destMtime))
    }

    @Test("Skips occupied original path leaving both files untouched")
    func skipsOccupiedOriginalPath() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let src = try h.sandbox.writeFile("Source/Movie.mkv", contents: Data("original".utf8))
        let dest = h.sandbox.path(for: "Movies/Movie.mkv")

        let plan = OrganisePlan(
            mode: .move,
            isDryRun: false,
            operations: [
                PlanOperation(sequenceNo: 1, opKind: .move, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: dest, reason: "move")
            ]
        )

        let applier = PlanApplier(fileSystem: h.fs, journal: h.journal)
        _ = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)

        // New file occupies original source path.
        let occupantBytes = Data("occupant".utf8)
        try occupantBytes.write(to: src)

        let undoService = UndoService(fileSystem: h.fs, journal: h.journal, activityRepository: h.activityRepo)
        let undoReport = try await undoService.undoLastApply()

        #expect(undoReport.undoneCount == 0)
        #expect(undoReport.skippedCount == 1)
        #expect(undoReport.entryStatuses == [.skippedOccupied])
        #expect(try Data(contentsOf: src) == occupantBytes)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dest)) == Data("original".utf8))
    }

    @Test("Undo leaves copy entries untouched on disk, marks skippedCopy, and logs to activity_log")
    func leavesCopyUntouchedAndLogsSkippedCopy() async throws {
        let h = try await makeHarness()
        defer { h.sandbox.cleanup() }

        let payload = Data("copied-movie".utf8)
        let src = try h.sandbox.writeFile("Source/CopyMe.mkv", contents: payload)
        let dest = h.sandbox.path(for: "Movies/CopyMe.mkv")

        let plan = OrganisePlan(
            mode: .copy,
            isDryRun: false,
            operations: [
                PlanOperation(sequenceNo: 1, opKind: .copy, destinationRootID: h.moviesRoot.id!, fromPath: src.path, toPath: dest, reason: "copy")
            ]
        )

        let applier = PlanApplier(fileSystem: h.fs, journal: h.journal, activityRepository: h.activityRepo)
        let applyReport = try await applier.apply(plan: plan, roots: [h.sourceRoot, h.moviesRoot], dryRun: false)
        #expect(applyReport.appliedCount == 1)
        #expect(FileManager.default.fileExists(atPath: src.path))
        #expect(FileManager.default.fileExists(atPath: dest))

        let undoService = UndoService(fileSystem: h.fs, journal: h.journal, activityRepository: h.activityRepo)
        let undoReport = try await undoService.undoLastApply()

        #expect(undoReport.undoneCount == 0)
        #expect(undoReport.skippedCount == 1)
        #expect(undoReport.entryStatuses == [.skippedCopy])
        #expect(try Data(contentsOf: src) == payload)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dest)) == payload)

        let entries = try await h.journal.fetchEntries(forBatchID: try #require(applyReport.batchID))
        #expect(entries[0].undoStatus == .skippedCopy)

        let activities = try await h.activityRepo.fetchRecent(limit: 20)
        #expect(activities.contains { $0.category == .undo && $0.detail == dest })
    }
}
