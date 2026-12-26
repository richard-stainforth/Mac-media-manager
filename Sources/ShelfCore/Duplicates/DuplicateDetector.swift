import Foundation

public struct DuplicateDetector: Sendable {
    private let inventoryRepository: MediaInventoryRepository?
    private let duplicateRepository: DuplicateRepository?
    private let keeperSelector: KeeperSelector
    private let activityRepository: ActivityRepository?

    public init(
        inventoryRepository: MediaInventoryRepository? = nil,
        duplicateRepository: DuplicateRepository? = nil,
        keeperSelector: KeeperSelector = KeeperSelector(),
        activityRepository: ActivityRepository? = nil
    ) {
        self.inventoryRepository = inventoryRepository
        self.duplicateRepository = duplicateRepository
        self.keeperSelector = keeperSelector
        self.activityRepository = activityRepository
    }

    /// Runs the 3-stage duplicate detection funnel off the main actor:
    /// 1. Exact byte size grouping (unique sizes are skipped with zero file reads).
    /// 2. Partial edge SHA-256 (first 8 MiB + last 8 MiB; files <= 16 MiB are full-hashed once).
    /// 3. Full streaming SHA-256 (1 MiB chunks) only for files still colliding after Stage 2.
    public func detectDuplicates(
        items: [MediaItem],
        roots: [LibraryRoot],
        onProgress: (@Sendable (HashProgress) -> Void)? = nil
    ) async throws -> [DuplicateGroup] {
        try Task.checkCancellation()

        // Stage 1: Exact file size grouping (only present video items with database IDs).
        onProgress?(
            HashProgress(
                stage: .groupingBySize,
                completedFiles: 0,
                totalFiles: 0,
                bytesHashed: 0,
                totalBytesToHash: 0
            )
        )

        let eligibleItems = items.filter { $0.isPresent && $0.category == .video && $0.id != nil }
        var sizeBuckets: [Int64: [MediaItem]] = [:]
        for item in eligibleItems {
            sizeBuckets[item.fileSize, default: []].append(item)
        }

        let stage2Candidates = sizeBuckets
            .filter { $0.value.count >= 2 }
            .sorted { $0.key < $1.key }
            .flatMap { bucket in
                bucket.value.sorted { $0.absolutePath < $1.absolutePath }
            }

        guard !stage2Candidates.isEmpty else {
            let emptyGroups = try await finalizeAndPersist(groups: [])
            onProgress?(
                HashProgress(
                    stage: .complete,
                    completedFiles: 0,
                    totalFiles: 0,
                    bytesHashed: 0,
                    totalBytesToHash: 0
                )
            )
            return emptyGroups
        }

        let tracker = ProgressTracker()
        let stage2TotalBytes = stage2Candidates.reduce(Int64(0)) { partial, item in
            guard !Self.hasValidCachedFastHash(item) else { return partial }
            return partial + min(item.fileSize, StreamingSHA256.fastFullThreshold)
        }
        tracker.configure(totalFiles: stage2Candidates.count, totalBytesToHash: stage2TotalBytes)

        // Stage 2: Partial edge hash (or single full hash for files <= 16 MiB).
        var stage2Items: [MediaItem] = []
        stage2Items.reserveCapacity(stage2Candidates.count)

        for var item in stage2Candidates {
            try Task.checkCancellation()
            guard let itemID = item.id else { continue }

            if Self.hasValidCachedFastHash(item), let cachedFast = item.fastHashSHA256 {
                if item.fileSize <= StreamingSHA256.fastFullThreshold, item.fullHashSHA256 == nil || item.hashStatus != .fullHashed {
                    item.fullHashSHA256 = cachedFast
                    item.hashStatus = .fullHashed
                    item.hashSourceSize = item.fileSize
                    item.hashSourceMtimeNs = item.mtimeNs
                    try await inventoryRepository?.updateMediaItemHashes(
                        id: itemID,
                        fastHash: cachedFast,
                        fullHash: cachedFast,
                        status: .fullHashed,
                        sourceSize: item.fileSize,
                        sourceMtimeNs: item.mtimeNs
                    )
                }
                stage2Items.append(item)
                let snapshot = tracker.advanceCompletedFile()
                onProgress?(snapshot.progress(stage: .partialHash, currentFilePath: item.absolutePath))
                continue
            }

            let fileURL = URL(fileURLWithPath: item.absolutePath)
            let fileSize = item.fileSize
            let filePath = item.absolutePath
            onProgress?(tracker.snapshot().progress(stage: .partialHash, currentFilePath: filePath))

            do {
                let result = try await Self.runOffMainActor {
                    try StreamingSHA256.fastHash(fileURL: fileURL, fileSize: fileSize) { delta in
                        let snapshot = tracker.addBytes(delta)
                        onProgress?(snapshot.progress(stage: .partialHash, currentFilePath: filePath))
                    }
                }
                try Task.checkCancellation()

                item.fastHashSHA256 = result.hash
                item.hashSourceSize = item.fileSize
                item.hashSourceMtimeNs = item.mtimeNs
                if result.isFullHash {
                    item.fullHashSHA256 = result.hash
                    item.hashStatus = .fullHashed
                } else {
                    item.fullHashSHA256 = nil
                    item.hashStatus = .fastHashed
                }

                try await inventoryRepository?.updateMediaItemHashes(
                    id: itemID,
                    fastHash: item.fastHashSHA256,
                    fullHash: item.fullHashSHA256,
                    status: item.hashStatus,
                    sourceSize: item.hashSourceSize,
                    sourceMtimeNs: item.hashSourceMtimeNs
                )
                stage2Items.append(item)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await recordHashFailure(itemID: itemID, path: filePath, stage: "partial", error: error)
            }

            let snapshot = tracker.advanceCompletedFile()
            onProgress?(snapshot.progress(stage: .partialHash, currentFilePath: filePath))
        }

        // Drop non-colliding `(fileSize, fastHash)` buckets before Stage 3.
        var fastBuckets: [SizeHashKey: [MediaItem]] = [:]
        for item in stage2Items {
            guard let fastHash = item.fastHashSHA256 else { continue }
            let key = SizeHashKey(fileSize: item.fileSize, hash: fastHash)
            fastBuckets[key, default: []].append(item)
        }

        let stage3Candidates = fastBuckets
            .filter { $0.value.count >= 2 }
            .sorted { lhs, rhs in
                if lhs.key.fileSize != rhs.key.fileSize {
                    return lhs.key.fileSize < rhs.key.fileSize
                }
                return lhs.key.hash < rhs.key.hash
            }
            .flatMap { bucket in
                bucket.value.sorted { $0.absolutePath < $1.absolutePath }
            }

        let stage3ItemsNeedingRead = stage3Candidates.filter { !Self.hasValidCachedFullHash($0) }
        if !stage3ItemsNeedingRead.isEmpty {
            let extraBytes = stage3ItemsNeedingRead.reduce(Int64(0)) { $0 + $1.fileSize }
            tracker.addWork(additionalFiles: stage3ItemsNeedingRead.count, additionalBytes: extraBytes)
        }

        // Stage 3: Full streaming SHA-256 only for remaining colliding items not yet full-hashed.
        var stage3Items: [MediaItem] = []
        stage3Items.reserveCapacity(stage3Candidates.count)

        for var item in stage3Candidates {
            try Task.checkCancellation()
            guard let itemID = item.id else { continue }

            if Self.hasValidCachedFullHash(item) {
                stage3Items.append(item)
                continue
            }

            let fileURL = URL(fileURLWithPath: item.absolutePath)
            let filePath = item.absolutePath
            onProgress?(tracker.snapshot().progress(stage: .fullHash, currentFilePath: filePath))

            do {
                let fullHash = try await Self.runOffMainActor {
                    try StreamingSHA256.fullHash(fileURL: fileURL) { delta in
                        let snapshot = tracker.addBytes(delta)
                        onProgress?(snapshot.progress(stage: .fullHash, currentFilePath: filePath))
                    }
                }
                try Task.checkCancellation()

                item.fullHashSHA256 = fullHash
                item.hashStatus = .fullHashed
                item.hashSourceSize = item.fileSize
                item.hashSourceMtimeNs = item.mtimeNs

                try await inventoryRepository?.updateMediaItemHashes(
                    id: itemID,
                    fastHash: item.fastHashSHA256,
                    fullHash: fullHash,
                    status: .fullHashed,
                    sourceSize: item.fileSize,
                    sourceMtimeNs: item.mtimeNs
                )
                stage3Items.append(item)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await recordHashFailure(itemID: itemID, path: filePath, stage: "full", error: error)
            }

            let snapshot = tracker.advanceCompletedFile()
            onProgress?(snapshot.progress(stage: .fullHash, currentFilePath: filePath))
        }

        try Task.checkCancellation()

        // Final grouping by exact `(fileSize, fullHash)`.
        var fullBuckets: [SizeHashKey: [MediaItem]] = [:]
        for item in stage3Items {
            guard let fullHash = item.fullHashSHA256 else { continue }
            let key = SizeHashKey(fileSize: item.fileSize, hash: fullHash)
            fullBuckets[key, default: []].append(item)
        }

        let detectedAt = Date()
        let rawGroups: [DuplicateGroup] = fullBuckets
            .filter { $0.value.count >= 2 }
            .sorted { lhs, rhs in
                if lhs.key.fileSize != rhs.key.fileSize {
                    return lhs.key.fileSize > rhs.key.fileSize
                }
                return lhs.key.hash < rhs.key.hash
            }
            .map { key, groupItems in
                let recommendation = keeperSelector.recommendKeeper(among: groupItems, roots: roots)
                let sortedItems = groupItems.sorted { lhs, rhs in
                    let lhsIsKeeper = lhs.id == recommendation.mediaItemID
                    let rhsIsKeeper = rhs.id == recommendation.mediaItemID
                    if lhsIsKeeper != rhsIsKeeper {
                        return lhsIsKeeper
                    }
                    return lhs.absolutePath < rhs.absolutePath
                }

                let members = sortedItems.compactMap { memberItem -> DuplicateMember? in
                    guard let memberID = memberItem.id else { return nil }
                    let isKeeper = memberID == recommendation.mediaItemID
                    return DuplicateMember(
                        mediaItemID: memberID,
                        isKeeper: isKeeper,
                        keeperReason: isKeeper ? recommendation.reason : nil,
                        memberStatus: .active,
                        item: memberItem
                    )
                }

                return DuplicateGroup(
                    sha256: key.hash,
                    fileSize: key.fileSize,
                    memberCount: members.count,
                    detectedAt: detectedAt,
                    members: members
                )
            }

        let finalGroups = try await finalizeAndPersist(groups: rawGroups)
        let finalSnapshot = tracker.snapshot()
        onProgress?(
            HashProgress(
                stage: .complete,
                completedFiles: finalSnapshot.completedFiles,
                totalFiles: finalSnapshot.totalFiles,
                bytesHashed: finalSnapshot.bytesHashed,
                totalBytesToHash: finalSnapshot.totalBytesToHash
            )
        )
        return finalGroups
    }

    private func finalizeAndPersist(groups: [DuplicateGroup]) async throws -> [DuplicateGroup] {
        try Task.checkCancellation()
        let persistedGroups: [DuplicateGroup]
        if let duplicateRepository {
            persistedGroups = try await duplicateRepository.replaceGroups(groups)
        } else {
            persistedGroups = groups
        }

        if let activityRepository {
            let totalFiles = persistedGroups.reduce(0) { $0 + $1.memberCount }
            let message = persistedGroups.isEmpty
                ? "Duplicate scan completed: no byte-identical duplicates found."
                : "Duplicate scan completed: \(persistedGroups.count) group(s) across \(totalFiles) file(s)."
            _ = try? await activityRepository.append(
                level: .info,
                category: .duplicate,
                message: message
            )
        }

        return persistedGroups
    }

    private func recordHashFailure(
        itemID: Int64,
        path: String,
        stage: String,
        error: Error
    ) async throws {
        try? await inventoryRepository?.updateMediaItemHashes(
            id: itemID,
            fastHash: nil,
            fullHash: nil,
            status: .error,
            sourceSize: nil,
            sourceMtimeNs: nil
        )
        _ = try? await activityRepository?.append(
            level: .warning,
            category: .duplicate,
            message: "Skipped unreadable file during \(stage) hash stage.",
            detail: "\(path): \(error)"
        )
    }

    private static func hasValidCachedFastHash(_ item: MediaItem) -> Bool {
        item.hashSourceSize == item.fileSize
            && item.hashSourceMtimeNs == item.mtimeNs
            && item.fastHashSHA256 != nil
            && item.hashStatus != .error
            && item.hashStatus != .unhashed
    }

    private static func hasValidCachedFullHash(_ item: MediaItem) -> Bool {
        item.hashSourceSize == item.fileSize
            && item.hashSourceMtimeNs == item.mtimeNs
            && item.hashStatus == .fullHashed
            && item.fullHashSHA256 != nil
    }

    private static func runOffMainActor<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: .utility) {
            try work()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private struct SizeHashKey: Hashable {
        let fileSize: Int64
        let hash: String
    }

    private struct ProgressSnapshot: Sendable {
        let completedFiles: Int
        let totalFiles: Int
        let bytesHashed: Int64
        let totalBytesToHash: Int64

        func progress(stage: HashFunnelStage, currentFilePath: String? = nil) -> HashProgress {
            HashProgress(
                stage: stage,
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                bytesHashed: bytesHashed,
                totalBytesToHash: totalBytesToHash,
                currentFilePath: currentFilePath
            )
        }
    }

    private final class ProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var completedFiles: Int = 0
        private var totalFiles: Int = 0
        private var bytesHashed: Int64 = 0
        private var totalBytesToHash: Int64 = 0

        func configure(totalFiles: Int, totalBytesToHash: Int64) {
            lock.lock()
            self.completedFiles = 0
            self.totalFiles = totalFiles
            self.bytesHashed = 0
            self.totalBytesToHash = totalBytesToHash
            lock.unlock()
        }

        func addWork(additionalFiles: Int, additionalBytes: Int64) {
            lock.lock()
            totalFiles += additionalFiles
            totalBytesToHash += additionalBytes
            lock.unlock()
        }

        func addBytes(_ delta: Int64) -> ProgressSnapshot {
            lock.lock()
            bytesHashed += delta
            let snap = ProgressSnapshot(
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                bytesHashed: bytesHashed,
                totalBytesToHash: totalBytesToHash
            )
            lock.unlock()
            return snap
        }

        func advanceCompletedFile() -> ProgressSnapshot {
            lock.lock()
            completedFiles += 1
            let snap = ProgressSnapshot(
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                bytesHashed: bytesHashed,
                totalBytesToHash: totalBytesToHash
            )
            lock.unlock()
            return snap
        }

        func snapshot() -> ProgressSnapshot {
            lock.lock()
            let snap = ProgressSnapshot(
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                bytesHashed: bytesHashed,
                totalBytesToHash: totalBytesToHash
            )
            lock.unlock()
            return snap
        }
    }
}
