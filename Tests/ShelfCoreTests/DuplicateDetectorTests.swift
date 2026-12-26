import Foundation
import Testing
@testable import ShelfCore

@Suite("Duplicate Detector & Streaming SHA-256 Tests")
struct DuplicateDetectorTests {
    private static let oneMiB = 1_048_576

    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [HashProgress] = []
        private var onEvent: (@Sendable (HashProgress) -> Void)?

        init(onEvent: (@Sendable (HashProgress) -> Void)? = nil) {
            self.onEvent = onEvent
        }

        func record(_ progress: HashProgress) {
            lock.lock()
            _events.append(progress)
            let callback = onEvent
            lock.unlock()
            callback?(progress)
        }

        var events: [HashProgress] {
            lock.lock()
            defer { lock.unlock() }
            return _events
        }
    }

    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<[DuplicateGroup], Error>?
        private var didCancel = false

        func set(_ task: Task<[DuplicateGroup], Error>) {
            lock.lock()
            self.task = task
            let shouldCancel = didCancel
            lock.unlock()
            if shouldCancel {
                task.cancel()
            }
        }

        func cancelOnce() {
            lock.lock()
            guard !didCancel else {
                lock.unlock()
                return
            }
            didCancel = true
            let current = task
            lock.unlock()
            current?.cancel()
        }
    }

    private func makeFixture(in sandbox: TempSandbox) async throws -> (
        connection: SQLiteConnection,
        inventoryRepo: MediaInventoryRepository,
        duplicateRepo: DuplicateRepository,
        activityRepo: ActivityRepository,
        sourceRoot: LibraryRoot,
        detector: DuplicateDetector
    ) {
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)
        let rootRepo = LibraryRootRepository(connection: connection)
        let inventoryRepo = MediaInventoryRepository(connection: connection)
        let duplicateRepo = DuplicateRepository(connection: connection)
        let activityRepo = ActivityRepository(connection: connection)

        let sourcePath = try sandbox.createDirectory("Source").path
        let sourceRoot = try await rootRepo.upsert(LibraryRoot(role: .source, displayName: "Source", path: sourcePath))
        let detector = DuplicateDetector(
            inventoryRepository: inventoryRepo,
            duplicateRepository: duplicateRepo,
            activityRepository: activityRepo
        )
        return (connection, inventoryRepo, duplicateRepo, activityRepo, sourceRoot, detector)
    }

    /// Streams an exact-size synthetic file in 1 MiB blocks with an optional single-byte mutation inside the middle region.
    private func writePatternFile(
        in sandbox: TempSandbox,
        relativePath: String,
        sizeMiB: Int,
        patternByte: UInt8 = 0x2A,
        middleMutation: (miBIndex: Int, byteValue: UInt8)? = nil
    ) throws -> URL {
        let target = sandbox.url(for: relativePath)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: target.path, contents: nil)
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }

        let baseBlock = Data(repeating: patternByte, count: Self.oneMiB)
        for index in 0..<sizeMiB {
            if let mutation = middleMutation, mutation.miBIndex == index {
                var modified = baseBlock
                modified[0] = mutation.byteValue
                try handle.write(contentsOf: modified)
            } else {
                try handle.write(contentsOf: baseBlock)
            }
        }
        return target
    }

    private func registerItem(
        fileURL: URL,
        root: LibraryRoot,
        inventoryRepo: MediaInventoryRepository,
        resolution: String? = nil
    ) async throws -> MediaItem {
        let identity = try #require(LocalFileSystem().lstatIdentity(atPath: fileURL.path))
        let item = MediaItem(
            rootID: try #require(root.id),
            absolutePath: fileURL.path,
            relativePath: fileURL.lastPathComponent,
            filename: fileURL.lastPathComponent,
            fileExtension: fileURL.pathExtension.lowercased(),
            category: .video,
            classification: .movie,
            reviewStatus: .confirmed,
            fileSize: identity.size,
            mtimeNs: identity.mtimeNs,
            parsedTitle: "Sample",
            parsedYear: 2020,
            parsedResolution: resolution
        )
        return try await inventoryRepo.upsertMediaItems([item])[0]
    }

    @Test("Two identical files <= 16 MiB hash once in full and group accurately")
    func smallIdenticalFilesHashOnceInFull() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-dup-small")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let fileA = try writePatternFile(in: sandbox, relativePath: "Source/copyA.mkv", sizeMiB: 2, patternByte: 0x11)
        let fileB = try writePatternFile(in: sandbox, relativePath: "Source/copyB.mkv", sizeMiB: 2, patternByte: 0x11)
        let itemA = try await registerItem(fileURL: fileA, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)
        let itemB = try await registerItem(fileURL: fileB, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)

        let recorder = ProgressRecorder()
        let groups = try await fixture.detector.detectDuplicates(
            items: [itemA, itemB],
            roots: [fixture.sourceRoot],
            onProgress: { recorder.record($0) }
        )

        #expect(groups.count == 1)
        #expect(groups[0].memberCount == 2)
        #expect(groups[0].fileSize == Int64(2 * Self.oneMiB))
        // Files <= 16 MiB must NEVER enter the separate Stage 3 fullHash pass (hashed once in full).
        #expect(!recorder.events.contains { $0.stage == .fullHash })
        #expect(recorder.events.last?.stage == .complete)
        #expect(recorder.events.last?.bytesHashed == Int64(4 * Self.oneMiB))

        let idA = try #require(itemA.id)
        let idB = try #require(itemB.id)
        let reloadedA = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idA))
        let reloadedB = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idB))
        #expect(reloadedA.hashStatus == .fullHashed)
        #expect(reloadedB.hashStatus == .fullHashed)
        #expect(reloadedA.fastHashSHA256 == reloadedA.fullHashSHA256)
        #expect(reloadedA.fullHashSHA256 == reloadedB.fullHashSHA256)
    }

    @Test("Two identical 18 MiB files funnel size -> fast -> full and group accurately")
    func largeIdenticalFilesCompleteThreeStageFunnel() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-dup-large")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let fileA = try writePatternFile(in: sandbox, relativePath: "Source/largeA.mkv", sizeMiB: 18, patternByte: 0x42)
        let fileB = try writePatternFile(in: sandbox, relativePath: "Source/largeB.mkv", sizeMiB: 18, patternByte: 0x42)
        let itemA = try await registerItem(fileURL: fileA, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)
        let itemB = try await registerItem(fileURL: fileB, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)

        let recorder = ProgressRecorder()
        let groups = try await fixture.detector.detectDuplicates(
            items: [itemA, itemB],
            roots: [fixture.sourceRoot],
            onProgress: { recorder.record($0) }
        )

        #expect(groups.count == 1)
        #expect(groups[0].memberCount == 2)
        #expect(groups[0].fileSize == Int64(18 * Self.oneMiB))
        #expect(recorder.events.contains { $0.stage == .partialHash })
        #expect(recorder.events.contains { $0.stage == .fullHash })

        let idA = try #require(itemA.id)
        let idB = try #require(itemB.id)
        let reloadedA = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idA))
        let reloadedB = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idB))
        #expect(reloadedA.hashStatus == .fullHashed)
        #expect(reloadedB.hashStatus == .fullHashed)
        #expect(reloadedA.fullHashSHA256 == reloadedB.fullHashSHA256)
        #expect(reloadedA.fastHashSHA256 != reloadedA.fullHashSHA256)
    }

    @Test("Two 18 MiB files with identical first 8 MiB and last 8 MiB diverging in the middle collide at fast hash and separate at full SHA-256")
    func midFileDivergenceSeparatesAtFullHash() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-dup-mid")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        // Indices 0..7 are first 8 MiB, 8..9 are middle 2 MiB, 10..17 are last 8 MiB.
        let fileA = try writePatternFile(in: sandbox, relativePath: "Source/midA.mkv", sizeMiB: 18, patternByte: 0x55, middleMutation: (miBIndex: 9, byteValue: 0xAA))
        let fileB = try writePatternFile(in: sandbox, relativePath: "Source/midB.mkv", sizeMiB: 18, patternByte: 0x55, middleMutation: (miBIndex: 9, byteValue: 0xBB))

        let fastA = try StreamingSHA256.fastHash(fileURL: fileA, fileSize: Int64(18 * Self.oneMiB))
        let fastB = try StreamingSHA256.fastHash(fileURL: fileB, fileSize: Int64(18 * Self.oneMiB))
        #expect(fastA.isFullHash == false)
        #expect(fastB.isFullHash == false)
        #expect(fastA.hash == fastB.hash)

        let itemA = try await registerItem(fileURL: fileA, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)
        let itemB = try await registerItem(fileURL: fileB, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)

        let groups = try await fixture.detector.detectDuplicates(items: [itemA, itemB], roots: [fixture.sourceRoot])
        #expect(groups.isEmpty)

        let idA = try #require(itemA.id)
        let idB = try #require(itemB.id)
        let reloadedA = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idA))
        let reloadedB = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idB))
        #expect(reloadedA.hashStatus == .fullHashed)
        #expect(reloadedB.hashStatus == .fullHashed)
        #expect(reloadedA.fastHashSHA256 == reloadedB.fastHashSHA256)
        #expect(reloadedA.fullHashSHA256 != reloadedB.fullHashSHA256)
    }

    @Test("Same movie at 1080p and 2160p is NOT grouped as duplicates")
    func multiResolutionVersionsExcluded() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-dup-versions")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let f1080 = try sandbox.writeFile("Source/Avatar (2009) - 1080p.mkv", contents: Data(repeating: 0x01, count: 4096))
        let f2160 = try sandbox.writeFile("Source/Avatar (2009) - 2160p.mkv", contents: Data(repeating: 0x02, count: 8192))
        let i1080 = try await registerItem(fileURL: f1080, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo, resolution: "1080p")
        let i2160 = try await registerItem(fileURL: f2160, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo, resolution: "2160p")

        let groups = try await fixture.detector.detectDuplicates(items: [i1080, i2160], roots: [fixture.sourceRoot])
        #expect(groups.isEmpty)
    }

    @Test("Unique file sizes skip hashing completely leaving hashStatus unhashed")
    func uniqueSizesSkipHashing() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-dup-unique")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let file1 = try sandbox.writeFile("Source/one.mkv", contents: Data(repeating: 0x10, count: 100))
        let file2 = try sandbox.writeFile("Source/two.mkv", contents: Data(repeating: 0x20, count: 250))
        let item1 = try await registerItem(fileURL: file1, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)
        let item2 = try await registerItem(fileURL: file2, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)

        let recorder = ProgressRecorder()
        let groups = try await fixture.detector.detectDuplicates(
            items: [item1, item2],
            roots: [fixture.sourceRoot],
            onProgress: { recorder.record($0) }
        )

        #expect(groups.isEmpty)
        #expect(recorder.events.allSatisfy { $0.bytesHashed == 0 })
        #expect(!recorder.events.contains { $0.stage == .partialHash || $0.stage == .fullHash })

        let id1 = try #require(item1.id)
        let id2 = try #require(item2.id)
        let r1 = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: id1))
        let r2 = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: id2))
        #expect(r1.hashStatus == .unhashed)
        #expect(r2.hashStatus == .unhashed)
        #expect(r1.fastHashSHA256 == nil)
        #expect(r2.fullHashSHA256 == nil)
    }

    @Test("Cooperative cancellation stops cleanly mid-stream without corrupting cached hashes")
    func cooperativeCancellationLeavesDatabaseClean() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-dup-cancel")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let fileA = try writePatternFile(in: sandbox, relativePath: "Source/cancelA.mkv", sizeMiB: 18, patternByte: 0x77)
        let fileB = try writePatternFile(in: sandbox, relativePath: "Source/cancelB.mkv", sizeMiB: 18, patternByte: 0x77)
        let itemA = try await registerItem(fileURL: fileA, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)
        let itemB = try await registerItem(fileURL: fileB, root: fixture.sourceRoot, inventoryRepo: fixture.inventoryRepo)

        let taskBox = TaskBox()
        let task = Task<[DuplicateGroup], Error> {
            try await fixture.detector.detectDuplicates(
                items: [itemA, itemB],
                roots: [fixture.sourceRoot],
                onProgress: { progress in
                    if progress.bytesHashed > 0 {
                        taskBox.cancelOnce()
                    }
                }
            )
        }
        taskBox.set(task)

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }

        // Neither item should have a corrupt partial/error full hash persisted.
        let idA = try #require(itemA.id)
        let idB = try #require(itemB.id)
        let afterCancelA = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idA))
        let afterCancelB = try #require(await fixture.inventoryRepo.fetchMediaItem(byID: idB))
        #expect(afterCancelA.hashStatus != .error)
        #expect(afterCancelB.hashStatus != .error)
        #expect(afterCancelA.fullHashSHA256 == nil)
        #expect(afterCancelB.fullHashSHA256 == nil)

        // A subsequent clean run completes and groups accurately.
        let groups = try await fixture.detector.detectDuplicates(items: [afterCancelA, afterCancelB], roots: [fixture.sourceRoot])
        #expect(groups.count == 1)
        #expect(groups[0].memberCount == 2)
    }
}
