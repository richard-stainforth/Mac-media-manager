import AppKit
import Foundation
import Observation
import ShelfCore

@MainActor
enum FolderPicker {
    static func chooseDirectory(prompt: String, message: String? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        if let message {
            panel.message = message
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseDirectories(prompt: String, message: String? = nil) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        if let message {
            panel.message = message
        }
        return panel.runModal() == .OK ? panel.urls : []
    }
}

@Observable
@MainActor
final class AppViewModel {
    var selectedSection: SidebarSection = .sources
    var selectedItemPath: String?
    var selectedActivityID: String?
    var searchText: String = ""

    var roots: [LibraryRoot] = []
    var items: [MediaItem] = []
    var companionsByItemID: [Int64: [CompanionFile]] = [:]
    var activityEntries: [ActivityEntry] = []
    var settings: AppSettings = AppSettings()

    // Phase 2: TMDB metadata matching & review queue
    var hasTMDBKey: Bool = false
    var candidatesByItemID: [Int64: [MatchCandidate]] = [:]
    var itemMatchesByItemID: [Int64: [ItemMatchRecord]] = [:]
    var pinnedMatchesByItemID: [Int64: PinnedMatch] = [:]
    var isMatchingTMDB: Bool = false
    var tmdbStatusMessage: String?
    var manualMatchItem: MediaItem?

    // Phase 3: Dry-run plan, apply & undo
    var currentPlan: OrganisePlan?
    var planMode: ApplyMode = .move
    var isDryRun: Bool = true
    var isBuildingPlan: Bool = false
    var isApplyingPlan: Bool = false
    var lastPlanReportSummary: String?
    var canUndo: Bool = false

    // Phase 4: Duplicates & Trash
    var duplicateGroups: [DuplicateGroup] = []
    var isHashingDuplicates: Bool = false
    var hashProgress: HashProgress?
    var duplicateStatusMessage: String?
    var trashSheetContext: TrashSheetContext?
    var isTrashing: Bool = false
    var trashErrorMessage: String?

    var isLoading: Bool = true
    var isScanning: Bool = false
    var ffprobePath: String?
    var ffprobeAvailable: Bool = true
    var ffprobeHint: String?
    var errorMessage: String?

    private let bookmarkStore: BookmarkPersisting
    private let secretStore: SecretStoring
    private let trashService: FileTrashing
    private let httpClient: HTTPClientProtocol
    private let tmdbRateLimiter = TMDBRateLimiter()
    private let planBuilder = PlanBuilder()

    private var connection: SQLiteConnection?
    private var rootRepository: LibraryRootRepository?
    private var inventoryRepository: MediaInventoryRepository?
    private var settingsRepository: SettingsRepository?
    private var activityRepository: ActivityRepository?
    private var tmdbCache: TMDBCache?
    private var tmdbClient: TMDBClient?
    private var pinnedMatchStore: PinnedMatchStore?
    private var metadataMatcher: MetadataMatcher?
    private var planRepository: PlanRepository?
    private var operationJournal: OperationJournal?
    private var planApplier: PlanApplier?
    private var undoService: UndoService?
    private var duplicateRepository: DuplicateRepository?
    private var duplicateDetector: DuplicateDetector?
    private var trashCoordinator: TrashCoordinator?
    private var posterDownloader: PosterDownloader?

    private var activeScanTask: Task<Void, Never>?
    private var activeMatchTask: Task<Void, Never>?
    private var activeHashTask: Task<Void, Never>?
    private var activeScopedURLs: [URL] = []
    private var lastParentPathByExtraPath: [String: String] = [:]

    init(
        bookmarkStore: BookmarkPersisting = MacBookmarkStore(),
        secretStore: SecretStoring = MacKeychainStore(),
        trashService: FileTrashing = MacTrashService(),
        httpClient: HTTPClientProtocol = RestrictedHTTPClient()
    ) {
        self.bookmarkStore = bookmarkStore
        self.secretStore = secretStore
        self.trashService = trashService
        self.httpClient = httpClient
    }

    var moviesRoot: LibraryRoot? {
        roots.first { $0.role == .moviesDestination }
    }

    var tvShowsRoot: LibraryRoot? {
        roots.first { $0.role == .tvShowsDestination }
    }

    var sourceRoots: [LibraryRoot] {
        roots.filter { $0.role == .source }
    }

    var hasConfiguredFolders: Bool {
        !roots.isEmpty
    }

    var hasVideoItems: Bool {
        items.contains { $0.isPresent && $0.category == .video }
    }

    var minimumFeatureSizeMiB: Int {
        max(1, Int((settings.minimumFeatureSizeBytes + 524_288) / 1_048_576))
    }

    var sectionCounts: [SidebarSection: Int] {
        [
            .sources: itemsForSection(.sources).count,
            .movies: itemsForSection(.movies).count,
            .tvShows: itemsForSection(.tvShows).count,
            .needsReview: itemsForSection(.needsReview).count,
            .plan: currentPlan?.operations.count ?? 0,
            .duplicates: duplicateGroups.count,
            .activity: activityEntries.count
        ]
    }

    var filteredItems: [MediaItem] {
        let base = itemsForSection(selectedSection)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return base
        }
        return base.filter { item in
            item.filename.localizedCaseInsensitiveContains(query)
                || (item.parsedTitle?.localizedCaseInsensitiveContains(query) ?? false)
                || (item.proposedPath?.localizedCaseInsensitiveContains(query) ?? false)
                || item.statusBadge.localizedCaseInsensitiveContains(query)
        }
    }

    var filteredPlan: OrganisePlan? {
        guard let currentPlan else { return nil }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return currentPlan }

        var filtered = currentPlan
        filtered.operations = currentPlan.operations.filter { op in
            (op.fromPath?.localizedCaseInsensitiveContains(query) ?? false)
                || op.toPath.localizedCaseInsensitiveContains(query)
                || op.reason.localizedCaseInsensitiveContains(query)
                || op.opKind.displayLabel.localizedCaseInsensitiveContains(query)
        }
        return filtered
    }

    var filteredDuplicateGroups: [DuplicateGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return duplicateGroups }

        return duplicateGroups.filter { group in
            group.sha256.localizedCaseInsensitiveContains(query)
                || group.activeMembers.contains { member in
                    (member.item?.filename.localizedCaseInsensitiveContains(query) ?? false)
                        || (member.item?.absolutePath.localizedCaseInsensitiveContains(query) ?? false)
                }
        }
    }

    var filteredActivityEntries: [ActivityEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return activityEntries
        }
        return activityEntries.filter { entry in
            entry.message.localizedCaseInsensitiveContains(query)
                || entry.category.rawValue.localizedCaseInsensitiveContains(query)
                || (entry.detail?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var selectedItem: MediaItem? {
        guard let selectedItemPath else { return nil }
        if let item = items.first(where: { $0.absolutePath == selectedItemPath }) {
            return item
        }
        for group in duplicateGroups {
            if let item = group.members.compactMap(\.item).first(where: { $0.absolutePath == selectedItemPath }) {
                return item
            }
        }
        return nil
    }

    var selectedItemCompanions: [CompanionFile] {
        guard let id = selectedItem?.id else { return [] }
        return companionsByItemID[id] ?? []
    }

    var selectedItemMatches: [ItemMatchRecord] {
        guard let id = selectedItem?.id else { return [] }
        return itemMatchesByItemID[id] ?? []
    }

    var selectedItemPinnedMatch: PinnedMatch? {
        guard let id = selectedItem?.id else { return nil }
        return pinnedMatchesByItemID[id]
    }

    var selectedActivityEntry: ActivityEntry? {
        guard let selectedActivityID else { return nil }
        let rows = filteredActivityEntries.enumerated().map { index, entry in
            ActivityRow(entry: entry, fallbackIndex: index)
        }
        return rows.first { $0.id == selectedActivityID }?.entry
    }

    // MARK: - Bootstrap & Lifecycle

    func bootstrap() async {
        guard connection == nil else { return }
        defer { isLoading = false }

        refreshFFprobeAvailability()
        refreshTMDBKeyStatus()

        do {
            let dbURL = try Self.defaultDatabaseURL()
            let conn = try SQLiteConnection(path: dbURL.path)
            try await SchemaMigrations.migrate(conn)

            let rootRepo = LibraryRootRepository(connection: conn)
            let inventoryRepo = MediaInventoryRepository(connection: conn)
            let settingsRepo = SettingsRepository(connection: conn)
            let activityRepo = ActivityRepository(connection: conn)
            let cache = TMDBCache(connection: conn)
            let client = TMDBClient(
                httpClient: httpClient,
                secretStore: secretStore,
                cache: cache,
                rateLimiter: tmdbRateLimiter
            )
            let pinnedStore = PinnedMatchStore(connection: conn)
            let matcher = MetadataMatcher(
                client: client,
                pinnedStore: pinnedStore,
                inventoryRepository: inventoryRepo,
                activityRepository: activityRepo
            )
            let planRepo = PlanRepository(connection: conn)
            let journal = OperationJournal(connection: conn)
            let applier = PlanApplier(
                journal: journal,
                planRepository: planRepo,
                inventoryRepository: inventoryRepo,
                activityRepository: activityRepo
            )
            let undo = UndoService(
                journal: journal,
                inventoryRepository: inventoryRepo,
                activityRepository: activityRepo
            )
            let duplicateRepo = DuplicateRepository(connection: conn)
            let detector = DuplicateDetector(
                inventoryRepository: inventoryRepo,
                duplicateRepository: duplicateRepo,
                activityRepository: activityRepo
            )
            let trash = TrashCoordinator(
                trashService: trashService,
                duplicateRepository: duplicateRepo,
                inventoryRepository: inventoryRepo,
                activityRepository: activityRepo
            )
            let posters = PosterDownloader(
                httpClient: httpClient,
                journal: journal,
                activityRepository: activityRepo
            )

            self.connection = conn
            self.rootRepository = rootRepo
            self.inventoryRepository = inventoryRepo
            self.settingsRepository = settingsRepo
            self.activityRepository = activityRepo
            self.tmdbCache = cache
            self.tmdbClient = client
            self.pinnedMatchStore = pinnedStore
            self.metadataMatcher = matcher
            self.planRepository = planRepo
            self.operationJournal = journal
            self.planApplier = applier
            self.undoService = undo
            self.duplicateRepository = duplicateRepo
            self.duplicateDetector = detector
            self.trashCoordinator = trash
            self.posterDownloader = posters

            self.settings = try await settingsRepo.load()
            self.planMode = ApplyMode(rawValue: settings.defaultApplyMode) ?? .move

            try await reloadRootsAndSecurityScopes()
            try await reloadInventoryAndActivity()
            try await reloadMatchesAndPins()
            try await reloadPlanAndUndoState()
            try await reloadDuplicates()
        } catch {
            self.errorMessage = "Could not open local database: \(error.localizedDescription)"
        }
    }

    func releaseSecurityScopes() {
        for url in activeScopedURLs {
            bookmarkStore.stopAccessing(url)
        }
        activeScopedURLs.removeAll()
    }

    // MARK: - Folders & Settings

    func completeFirstLaunchSetup(
        moviesURL: URL,
        tvShowsURL: URL,
        sourceURLs: [URL],
        tmdbAPIKey: String? = nil
    ) async {
        guard let rootRepository else { return }

        do {
            try await upsertRoot(url: moviesURL, role: .moviesDestination, via: rootRepository)
            try await upsertRoot(url: tvShowsURL, role: .tvShowsDestination, via: rootRepository)

            var seenPaths = Set<String>()
            for sourceURL in sourceURLs {
                let normalizedPath = sourceURL.standardizedFileURL.path
                guard seenPaths.insert(normalizedPath).inserted else { continue }
                try await upsertRoot(url: sourceURL, role: .source, via: rootRepository)
            }

            if let tmdbAPIKey, !tmdbAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveTMDBAPIKey(tmdbAPIKey)
            }

            try await reloadRootsAndSecurityScopes()
            await logActivity(
                level: .info,
                category: .system,
                message: "Configured library folders.",
                detail: "\(roots.count) folder root(s) saved."
            )
            try await reloadActivity()
            startScan()
        } catch {
            self.errorMessage = "Could not save folder configuration: \(error.localizedDescription)"
        }
    }

    func setDestinationFolder(role: LibraryRootRole, url: URL) async {
        guard role.isDestination, let rootRepository else { return }
        do {
            let standardized = url.standardizedFileURL
            let newPath = standardized.path
            let existing = try await rootRepository.fetch(role: role)
            if let primary = existing.first, let primaryID = primary.id {
                if primary.path == newPath {
                    try await upsertRoot(url: standardized, role: role, via: rootRepository)
                } else {
                    let bookmarkData = try bookmarkStore.createBookmark(for: standardized)
                    let updated = LibraryRoot(
                        id: primaryID,
                        role: role,
                        displayName: standardized.lastPathComponent.isEmpty ? newPath : standardized.lastPathComponent,
                        path: newPath,
                        bookmarkData: bookmarkData,
                        bookmarkStale: false
                    )
                    _ = try await rootRepository.replaceRoot(id: primaryID, with: updated)
                }
            } else {
                try await upsertRoot(url: standardized, role: role, via: rootRepository)
            }
            try await reloadRootsAndSecurityScopes()
            try await reloadInventoryAndActivity()
            await logActivity(
                level: .info,
                category: .system,
                message: "Updated \(role.displayName) destination folder.",
                detail: newPath
            )
            try await reloadActivity()
            if currentPlan != nil {
                await buildDryRunPlan()
            }
        } catch {
            self.errorMessage = "Could not update destination folder: \(error.localizedDescription)"
        }
    }

    func addSourceFolders(_ urls: [URL]) async {
        guard let rootRepository else { return }
        do {
            let existingPaths = Set(sourceRoots.map(\.path))
            var addedPaths: [String] = []
            for url in urls {
                let path = url.standardizedFileURL.path
                guard !existingPaths.contains(path), !addedPaths.contains(path) else { continue }
                try await upsertRoot(url: url, role: .source, via: rootRepository)
                addedPaths.append(path)
            }
            guard !addedPaths.isEmpty else { return }
            try await reloadRootsAndSecurityScopes()
            await logActivity(
                level: .info,
                category: .system,
                message: "Added \(addedPaths.count) source folder(s).",
                detail: addedPaths.joined(separator: "\n")
            )
            try await reloadActivity()
        } catch {
            self.errorMessage = "Could not add source folder: \(error.localizedDescription)"
        }
    }

    func removeRoot(_ root: LibraryRoot) async {
        guard let id = root.id, let rootRepository else { return }
        do {
            try await rootRepository.delete(id: id)
            try await reloadRootsAndSecurityScopes()
            await logActivity(
                level: .info,
                category: .system,
                message: "Removed \(root.role.displayName) folder.",
                detail: root.path
            )
            try await reloadInventoryAndActivity()
            try await reloadDuplicates()
            if let selectedItemPath, !items.contains(where: { $0.absolutePath == selectedItemPath }) {
                self.selectedItemPath = nil
            }
            if currentPlan != nil {
                await buildDryRunPlan()
            }
        } catch {
            self.errorMessage = "Could not remove folder: \(error.localizedDescription)"
        }
    }

    func refreshTMDBKeyStatus() {
        if let raw = try? secretStore.readSecret(for: .tmdbAPIv3Key) {
            self.hasTMDBKey = !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } else {
            self.hasTMDBKey = false
        }
    }

    func saveTMDBAPIKey(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearTMDBAPIKey()
            return
        }
        do {
            try secretStore.saveSecret(trimmed, for: .tmdbAPIv3Key)
            refreshTMDBKeyStatus()
            Task {
                await logActivity(
                    level: .info,
                    category: .tmdb,
                    message: "Saved TMDB API v3 key in macOS Keychain."
                )
                try? await reloadActivity()
            }
        } catch {
            let safeError = NetworkPolicy.sanitiseError(error, secret: trimmed)
            self.errorMessage = "Could not save TMDB API key: \(safeError)"
        }
    }

    func clearTMDBAPIKey() {
        do {
            try secretStore.deleteSecret(for: .tmdbAPIv3Key)
            refreshTMDBKeyStatus()
            Task {
                await logActivity(
                    level: .info,
                    category: .tmdb,
                    message: "Removed TMDB API v3 key from macOS Keychain."
                )
                try? await reloadActivity()
            }
        } catch {
            self.errorMessage = "Could not remove TMDB API key: \(NetworkPolicy.sanitiseError(error))"
        }
    }

    func updateMinimumFeatureSizeMiB(_ mib: Int) async {
        guard let settingsRepository else { return }
        let clamped = max(1, min(mib, 10_240))
        let bytes = Int64(clamped) * 1_048_576
        guard bytes != settings.minimumFeatureSizeBytes else { return }

        settings.minimumFeatureSizeBytes = bytes
        do {
            try await settingsRepository.save(settings)
            await logActivity(
                level: .info,
                category: .system,
                message: "Updated minimum feature size to \(clamped) MiB."
            )
            try await reloadActivity()
        } catch {
            self.errorMessage = "Could not save settings: \(error.localizedDescription)"
        }
    }

    func updateWriteTMDBID(_ enabled: Bool) async {
        guard let settingsRepository, settings.writeTMDBID != enabled else { return }
        settings.writeTMDBID = enabled
        do {
            try await settingsRepository.save(settings)
            await logActivity(
                level: .info,
                category: .system,
                message: enabled ? "Enabled {tmdb-id} naming." : "Disabled {tmdb-id} naming."
            )
            try await reloadActivity()
            if currentPlan != nil {
                await buildDryRunPlan()
            }
        } catch {
            self.errorMessage = "Could not save settings: \(error.localizedDescription)"
        }
    }

    func updateDefaultApplyMode(_ mode: ApplyMode) async {
        guard let settingsRepository else { return }
        settings.defaultApplyMode = mode.rawValue
        planMode = mode
        do {
            try await settingsRepository.save(settings)
            await logActivity(
                level: .info,
                category: .system,
                message: "Updated default apply mode to \(mode.displayName)."
            )
            try await reloadActivity()
            if currentPlan != nil {
                await buildDryRunPlan(mode: mode)
            }
        } catch {
            self.errorMessage = "Could not save settings: \(error.localizedDescription)"
        }
    }

    func updateDownloadPosters(_ enabled: Bool) async {
        guard let settingsRepository, settings.downloadPosters != enabled else { return }
        settings.downloadPosters = enabled
        do {
            try await settingsRepository.save(settings)
            await logActivity(
                level: .info,
                category: .system,
                message: enabled ? "Enabled optional poster.jpg downloads." : "Disabled optional poster.jpg downloads."
            )
            try await reloadActivity()
        } catch {
            self.errorMessage = "Could not save settings: \(error.localizedDescription)"
        }
    }

    // MARK: - Read-Only Scanning

    func startScan() {
        activeScanTask?.cancel()
        activeScanTask = Task { [weak self] in
            guard let self else { return }
            await self.performScan()
        }
    }

    func cancelScan() {
        activeScanTask?.cancel()
        activeScanTask = nil
        isScanning = false
    }

    private func performScan() async {
        guard !roots.isEmpty,
              let inventoryRepository,
              let rootRepository
        else {
            return
        }

        isScanning = true
        errorMessage = nil
        defer {
            isScanning = false
            activeScanTask = nil
        }

        let scanStartedAt = Date()
        let currentRoots = roots
        let minFeatureSize = settings.minimumFeatureSizeBytes
        let writeTMDBID = settings.writeTMDBID

        do {
            let scanner = FileScanner(
                minimumFeatureSizeBytes: minFeatureSize,
                writeTMDBID: writeTMDBID
            )
            let result = try await scanner.scan(roots: currentRoots, runProbe: true)
            try Task.checkCancellation()

            self.ffprobeAvailable = result.ffprobeAvailable
            self.ffprobeHint = result.ffprobeHint
            self.lastParentPathByExtraPath = result.parentPathByExtraPath

            let savedItems = try await inventoryRepository.upsertMediaItems(result.items)
            let idByPath = Dictionary(
                uniqueKeysWithValues: savedItems.compactMap { item in
                    item.id.map { (item.absolutePath, $0) }
                }
            )

            for (extraPath, parentPath) in result.parentPathByExtraPath {
                if let extraID = idByPath[extraPath], let parentID = idByPath[parentPath] {
                    try await inventoryRepository.updateParentItemID(itemID: extraID, parentItemID: parentID)
                }
            }

            let resolvedCompanions = result.companions.map { companion in
                var updated = companion
                if updated.mediaItemID == nil {
                    updated.mediaItemID = Self.matchCompanionParentID(companion: companion, idByPath: idByPath)
                }
                return updated
            }
            _ = try await inventoryRepository.upsertCompanionFiles(resolvedCompanions)

            let scannedRootIDs = currentRoots.compactMap(\.id)
            if !scannedRootIDs.isEmpty {
                try await inventoryRepository.markMissingNotSeen(inRootIDs: scannedRootIDs, since: scanStartedAt)
                for rootID in scannedRootIDs {
                    try await rootRepository.updateLastScanned(id: rootID, at: Date())
                }
            }

            for scanError in result.errors {
                await logActivity(level: .warning, category: .scan, message: "Scan warning", detail: scanError)
            }
            if !result.ffprobeAvailable, let hint = result.ffprobeHint {
                await logActivity(level: .info, category: .probe, message: hint)
            }

            await logActivity(
                level: .info,
                category: .scan,
                message: "Scan finished: \(savedItems.count) item(s), \(resolvedCompanions.count) companion(s).",
                detail: result.skippedIgnoredCount > 0 ? "Ignored \(result.skippedIgnoredCount) system file(s)." : nil
            )

            try await reloadInventoryAndActivity()
            try await reloadMatchesAndPins()

            // Always apply pinned overrides (even offline); run TMDB auto-matching only when a key is configured.
            if let metadataMatcher, hasTMDBKey || !pinnedMatchesByItemID.isEmpty {
                do {
                    _ = try await metadataMatcher.matchAllInventory(writeTMDBID: writeTMDBID)
                    try await reloadInventoryAndActivity()
                    try await reloadMatchesAndPins()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    await logActivity(
                        level: .warning,
                        category: .tmdb,
                        message: "TMDB lookup after scan failed.",
                        detail: String(describing: NetworkPolicy.sanitiseError(error))
                    )
                }
            }

            // Never auto-apply on scan: generate a strictly read-only dry-run plan preview.
            await buildDryRunPlan(mode: planMode)
            try await reloadDuplicates()
            try await reloadActivity()
        } catch is CancellationError {
            await logActivity(level: .info, category: .scan, message: "Scan cancelled.")
            try? await reloadActivity()
        } catch {
            self.errorMessage = "Scan failed: \(error.localizedDescription)"
            await logActivity(
                level: .error,
                category: .scan,
                message: "Scan failed.",
                detail: error.localizedDescription
            )
            try? await reloadActivity()
        }
    }

    // MARK: - TMDB Matching & Review Queue

    func presentManualMatch(for item: MediaItem) {
        self.manualMatchItem = item
    }

    func loadInspectorMatchesForSelectedItem() async {
        guard let itemID = selectedItem?.id, let inventoryRepository else { return }
        if let matches = try? await inventoryRepository.fetchItemMatches(forMediaItemID: itemID) {
            itemMatchesByItemID[itemID] = matches
        }
        if let pinnedMatchStore {
            pinnedMatchesByItemID[itemID] = try? await pinnedMatchStore.fetchPin(forMediaItemID: itemID)
        }
    }

    func startMatchingNeedsReview() {
        guard hasTMDBKey, let metadataMatcher else { return }
        activeMatchTask?.cancel()
        isMatchingTMDB = true
        tmdbStatusMessage = "Matching review queue with TMDB…"

        let reviewItems = itemsForSection(.needsReview)
        let companionsSnapshot = companionsByItemID
        let writeTMDBID = settings.writeTMDBID

        activeMatchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isMatchingTMDB = false
                self.activeMatchTask = nil
            }

            var autoAccepted = 0
            var stillNeedsReview = 0
            var failures = 0

            for item in reviewItems {
                if Task.isCancelled {
                    self.tmdbStatusMessage = "Matching cancelled."
                    return
                }
                let companions = item.id.flatMap { companionsSnapshot[$0] } ?? []
                do {
                    let decision = try await metadataMatcher.matchItem(
                        item,
                        writeTMDBID: writeTMDBID,
                        companions: companions
                    )
                    switch decision {
                    case .autoAccepted, .pinned:
                        autoAccepted += 1
                    case .needsReview:
                        stillNeedsReview += 1
                    case .missingAPIKey:
                        self.refreshTMDBKeyStatus()
                        self.tmdbStatusMessage = "Missing TMDB API v3 key."
                        return
                    case .failed:
                        failures += 1
                    case .skipped:
                        break
                    }
                } catch is CancellationError {
                    self.tmdbStatusMessage = "Matching cancelled."
                    return
                } catch {
                    failures += 1
                }
            }

            self.tmdbStatusMessage = "\(autoAccepted) matched, \(stillNeedsReview) need review" + (failures > 0 ? ", \(failures) failed." : ".")
            try? await self.reloadInventoryAndActivity()
            try? await self.reloadMatchesAndPins()
            await self.buildDryRunPlan(mode: self.planMode)
        }
    }

    func cancelMatching() {
        activeMatchTask?.cancel()
        activeMatchTask = nil
        isMatchingTMDB = false
        tmdbStatusMessage = "Matching cancelled."
    }

    func manualSearch(
        query: String,
        year: Int?,
        mediaType: TMDBMediaType
    ) async throws -> [MatchCandidate] {
        guard let metadataMatcher else {
            throw NetworkPolicyError.missingAPIKey
        }
        return try await metadataMatcher.manualSearch(query: query, year: year, mediaType: mediaType)
    }

    func acceptCandidate(for item: MediaItem, candidate: MatchCandidate) async -> Bool {
        guard let metadataMatcher else { return false }
        let companions = item.id.flatMap { companionsByItemID[$0] } ?? []
        do {
            let decision = try await metadataMatcher.acceptCandidate(
                for: item,
                candidate: candidate,
                writeTMDBID: settings.writeTMDBID,
                companions: companions
            )
            try await reloadInventoryAndActivity()
            try await reloadMatchesAndPins()
            await buildDryRunPlan(mode: planMode)

            switch decision {
            case .autoAccepted, .pinned:
                tmdbStatusMessage = "Accepted \(candidate.title)."
                return true
            case let .needsReview(_, reason):
                tmdbStatusMessage = reason
                return true
            case .missingAPIKey:
                refreshTMDBKeyStatus()
                errorMessage = "TMDB API v3 key is missing."
                return false
            case let .failed(message):
                errorMessage = message
                return false
            case let .skipped(reason):
                tmdbStatusMessage = reason
                return false
            }
        } catch {
            errorMessage = "Could not accept TMDB match: \(NetworkPolicy.sanitiseError(error))"
            return false
        }
    }

    func pinTMDBID(
        for item: MediaItem,
        mediaType: TMDBMediaType,
        tmdbID: Int,
        seasonOverride: Int? = nil,
        episodeRangeOverride: ClosedRange<Int>? = nil
    ) async -> Bool {
        guard let metadataMatcher else { return false }
        let companions = item.id.flatMap { companionsByItemID[$0] } ?? []
        do {
            let pinned = try await metadataMatcher.pinTMDBID(
                for: item,
                mediaType: mediaType,
                tmdbID: tmdbID,
                seasonOverride: seasonOverride,
                episodeRangeOverride: episodeRangeOverride,
                writeTMDBID: settings.writeTMDBID,
                companions: companions
            )
            tmdbStatusMessage = "Pinned \(pinned.canonicalTitle) (tmdb-\(pinned.tmdbID))."
            try await reloadInventoryAndActivity()
            try await reloadMatchesAndPins()
            await buildDryRunPlan(mode: planMode)
            return true
        } catch {
            errorMessage = "Could not pin TMDB ID \(tmdbID): \(NetworkPolicy.sanitiseError(error))"
            return false
        }
    }

    // MARK: - Plan, Apply & Undo

    func setPlanMode(_ mode: ApplyMode) async {
        planMode = mode
        await buildDryRunPlan(mode: mode)
    }

    func buildDryRunPlan(mode: ApplyMode? = nil) async {
        guard let planRepository else { return }
        let targetMode = mode ?? planMode
        isBuildingPlan = true
        defer { isBuildingPlan = false }

        let allCompanions = companionsByItemID.values.flatMap { $0 }
        let acceptedMatches = acceptedMatchesByItemID()

        var plan = planBuilder.buildPlan(
            items: items,
            companions: allCompanions,
            roots: roots,
            matchesByItemID: acceptedMatches,
            mode: targetMode,
            writeTMDBID: settings.writeTMDBID,
            parentPathByExtraPath: lastParentPathByExtraPath
        )
        plan.isDryRun = true
        plan.status = .draft

        do {
            let persisted = try await planRepository.savePlan(plan)
            self.currentPlan = persisted
            self.planMode = persisted.mode
            self.isDryRun = true
            self.lastPlanReportSummary = "Dry run ready: \(persisted.operationCount) operation(s), \(persisted.collisionCount) collision(s). No files were changed."
        } catch {
            self.errorMessage = "Could not build dry-run plan: \(error.localizedDescription)"
        }
    }

    func togglePlanOperation(_ op: PlanOperation) async {
        guard var plan = currentPlan else { return }
        guard let index = plan.operations.firstIndex(where: { candidate in
            if let opID = op.id, let candidateID = candidate.id {
                return opID == candidateID
            }
            return candidate.sequenceNo == op.sequenceNo && candidate.toPath == op.toPath
        }) else {
            return
        }

        let newSelection = !plan.operations[index].isSelected
        plan.operations[index].isSelected = newSelection
        currentPlan = plan

        if let id = op.id, let planRepository {
            try? await planRepository.updateOperationSelection(id: id, isSelected: newSelection)
        }
    }

    func setAllPlanOperationsSelected(_ selected: Bool) async {
        guard var plan = currentPlan else { return }
        var updatedIDs: [Int64] = []

        for index in plan.operations.indices {
            let op = plan.operations[index]
            let isBlocked = op.collisionStatus == .collision
                || op.collisionStatus == .outsideRoot
                || op.collisionStatus == .excluded
                || op.executionStatus == .applied
            guard !isBlocked else { continue }
            if plan.operations[index].isSelected != selected {
                plan.operations[index].isSelected = selected
                if let id = op.id {
                    updatedIDs.append(id)
                }
            }
        }

        currentPlan = plan

        if let planRepository {
            for id in updatedIDs {
                try? await planRepository.updateOperationSelection(id: id, isSelected: selected)
            }
        }
    }

    func applySelectedPlanOperations() async {
        await performPlanApply(selectedOnly: true)
    }

    func applyAllPlanOperations() async {
        await performPlanApply(selectedOnly: false)
    }

    private func performPlanApply(selectedOnly: Bool) async {
        guard let plan = currentPlan, let planApplier else { return }

        let targetIDs: Set<Int64> = Set(
            plan.operations.compactMap { op in
                let isBlocked = op.collisionStatus == .collision
                    || op.collisionStatus == .outsideRoot
                    || op.collisionStatus == .excluded
                    || op.executionStatus == .applied
                guard !isBlocked else { return nil }
                if selectedOnly && !op.isSelected {
                    return nil
                }
                return op.id
            }
        )

        guard !targetIDs.isEmpty else {
            lastPlanReportSummary = "No eligible operations selected to apply."
            return
        }

        let selectedMediaItemIDs = Set<Int64>(
            plan.operations.compactMap { op -> Int64? in
                guard let id = op.id, targetIDs.contains(id) else { return nil }
                return op.mediaItemID
            }
        )

        isApplyingPlan = true
        defer { isApplyingPlan = false }

        do {
            let report = try await planApplier.apply(
                plan: plan,
                roots: roots,
                selectedOperationIDs: targetIDs,
                dryRun: false
            )

            var summary = "Applied \(report.appliedCount), skipped \(report.skippedCount), failed \(report.failedCount)."
            if let firstError = report.errors.first {
                summary += " Error: \(firstError)"
            } else if let firstSkip = report.skippedReasons.first {
                summary += " Note: \(firstSkip)"
            }

            try await reloadInventoryAndActivity()
            try await reloadMatchesAndPins()

            // Poster downloads are strictly opt-in via settings.downloadPosters (default false).
            if settings.downloadPosters && report.appliedCount > 0 {
                let posterSummary = await downloadPostersForConfirmedItems(
                    limitingToItemIDs: selectedMediaItemIDs
                )
                if let posterSummary {
                    summary += " \(posterSummary)"
                }
                try await reloadActivity()
            }

            self.lastPlanReportSummary = summary
            self.isDryRun = false

            try await reloadPlanAndUndoState()
            try await reloadDuplicates()
        } catch {
            self.errorMessage = "Apply failed: \(error.localizedDescription)"
        }
    }

    private func downloadPostersForConfirmedItems(
        limitingToItemIDs allowedIDs: Set<Int64>
    ) async -> String? {
        guard settings.downloadPosters, let posterDownloader, !allowedIDs.isEmpty else {
            return nil
        }

        let targets: [(item: MediaItem, posterPath: String, destinationRoot: LibraryRoot)] = items.compactMap { item in
            guard item.reviewStatus == .confirmed,
                  item.proposedPath != nil,
                  let itemID = item.id,
                  allowedIDs.contains(itemID) else {
                return nil
            }
            let posterPath: String? = pinnedMatchesByItemID[itemID]?.posterPath
                ?? acceptedMatchRecord(for: itemID)?.posterPath
            guard let posterPath, !posterPath.isEmpty else {
                return nil
            }
            let root: LibraryRoot?
            switch item.classification {
            case .movie:
                root = moviesRoot
            case .tvEpisode:
                root = tvShowsRoot
            default:
                root = nil
            }
            guard let root else { return nil }
            return (item: item, posterPath: posterPath, destinationRoot: root)
        }

        guard !targets.isEmpty else { return nil }

        do {
            let report = try await posterDownloader.downloadPosters(
                targets: targets,
                downloadPostersEnabled: settings.downloadPosters
            )
            if report.skippedDisabled {
                return nil
            }
            return "Posters: \(report.downloadedPaths.count) downloaded, \(report.skippedExistingPaths.count) existing kept"
                + (report.errors.isEmpty ? "." : ", \(report.errors.count) failed.")
        } catch {
            return "Poster download failed: \(NetworkPolicy.sanitiseError(error))"
        }
    }

    func undoLastApply() async {
        guard let undoService else { return }
        isApplyingPlan = true
        defer { isApplyingPlan = false }

        do {
            let report = try await undoService.undoLastApply(roots: roots)
            var summary = "Undo finished: \(report.undoneCount) undone, \(report.skippedCount) skipped, \(report.failedCount) failed."
            if let firstMessage = report.messages.first {
                summary += " \(firstMessage)"
            }
            self.lastPlanReportSummary = summary

            try await reloadInventoryAndActivity()
            try await reloadMatchesAndPins()
            try await reloadPlanAndUndoState()
            try await reloadDuplicates()
        } catch {
            self.errorMessage = "Undo failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Duplicate Detection & Trash

    func startDuplicateScan() {
        guard let duplicateDetector else { return }
        activeHashTask?.cancel()
        isHashingDuplicates = true
        hashProgress = HashProgress(
            stage: .groupingBySize,
            completedFiles: 0,
            totalFiles: 0,
            bytesHashed: 0,
            totalBytesToHash: 0
        )
        duplicateStatusMessage = nil

        let itemsSnapshot = items
        let rootsSnapshot = roots

        activeHashTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isHashingDuplicates = false
                self.activeHashTask = nil
            }

            do {
                let groups = try await duplicateDetector.detectDuplicates(
                    items: itemsSnapshot,
                    roots: rootsSnapshot,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.hashProgress = progress
                        }
                    }
                )
                self.duplicateGroups = groups
                self.duplicateStatusMessage = groups.isEmpty
                    ? "No byte-identical copies found."
                    : "Found \(groups.count) duplicate group(s)."
                try? await self.reloadInventoryAndActivity()
                try? await self.reloadDuplicates()
            } catch is CancellationError {
                self.duplicateStatusMessage = "Duplicate scan cancelled."
                self.hashProgress = nil
                try? await self.reloadInventoryAndActivity()
            } catch {
                self.errorMessage = "Duplicate scan failed: \(error.localizedDescription)"
            }
        }
    }

    func cancelDuplicateScan() {
        activeHashTask?.cancel()
        activeHashTask = nil
        isHashingDuplicates = false
        hashProgress = nil
        duplicateStatusMessage = "Duplicate scan cancelled."
    }

    func setKeeper(groupID: Int64, mediaItemID: Int64) async {
        guard let duplicateRepository else { return }
        do {
            try await duplicateRepository.setKeeper(groupID: groupID, keeperMediaItemID: mediaItemID)
            try await reloadDuplicates()
        } catch {
            self.errorMessage = "Could not update keeper: \(error.localizedDescription)"
        }
    }

    func requestTrashForGroup(_ group: DuplicateGroup) {
        let nonKeepers = group.nonKeeperActiveMembers.compactMap { member -> MediaItem? in
            if let item = member.item {
                return item
            }
            return items.first { $0.id == member.mediaItemID }
        }
        guard !nonKeepers.isEmpty else { return }
        trashErrorMessage = nil
        trashSheetContext = TrashSheetContext(itemsToTrash: nonKeepers, affectedGroups: [group])
    }

    func requestTrashForAllNonKeepers() {
        var seenIDs = Set<Int64>()
        var nonKeepers: [MediaItem] = []
        var affectedGroups: [DuplicateGroup] = []

        for group in duplicateGroups {
            let groupNonKeepers = group.nonKeeperActiveMembers.compactMap { member -> MediaItem? in
                guard seenIDs.insert(member.mediaItemID).inserted else { return nil }
                if let item = member.item {
                    return item
                }
                return items.first { $0.id == member.mediaItemID }
            }
            if !groupNonKeepers.isEmpty {
                nonKeepers.append(contentsOf: groupNonKeepers)
                affectedGroups.append(group)
            }
        }

        guard !nonKeepers.isEmpty else { return }
        trashErrorMessage = nil
        trashSheetContext = TrashSheetContext(itemsToTrash: nonKeepers, affectedGroups: affectedGroups)
    }

    func confirmTrash(typedConfirmationCount: String) async -> Bool {
        guard let context = trashSheetContext, let trashCoordinator else {
            return false
        }

        let ids = context.itemsToTrash.compactMap(\.id)
        isTrashing = true
        trashErrorMessage = nil
        defer { isTrashing = false }

        do {
            let request = TrashBatchRequest(
                mediaItemIDs: ids,
                typedConfirmationCount: typedConfirmationCount
            )
            let result = try await trashCoordinator.moveToTrash(
                request: request,
                groups: context.affectedGroups
            )
            trashSheetContext = nil
            duplicateStatusMessage = "Moved \(result.trashedPaths.count) file(s) to Trash."
            try await reloadInventoryAndActivity()
            try await reloadDuplicates()
            if let selectedItemPath, !items.contains(where: { $0.absolutePath == selectedItemPath }) {
                self.selectedItemPath = nil
            }
            return true
        } catch {
            trashErrorMessage = String(describing: error)
            return false
        }
    }

    // MARK: - Data Loading Helpers

    private func itemsForSection(_ section: SidebarSection) -> [MediaItem] {
        let sourceRootIDs = Set(sourceRoots.compactMap(\.id))
        switch section {
        case .sources:
            return items.filter { item in
                item.coveringRoles.contains(.source) || sourceRootIDs.contains(item.rootID)
            }
        case .movies:
            return items.filter { item in
                item.category == .video && (item.classification == .movie || item.classification == .extra)
            }
        case .tvShows:
            return items.filter { item in
                item.category == .video && item.classification == .tvEpisode
            }
        case .needsReview:
            return items.filter { item in
                item.reviewStatus == .needsReview
            }
        case .plan, .duplicates, .activity:
            return []
        }
    }

    private func upsertRoot(url: URL, role: LibraryRootRole, via repository: LibraryRootRepository) async throws {
        let standardized = url.standardizedFileURL
        let bookmarkData = try bookmarkStore.createBookmark(for: standardized)
        let root = LibraryRoot(
            role: role,
            displayName: standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent,
            path: standardized.path,
            bookmarkData: bookmarkData,
            bookmarkStale: false
        )
        _ = try await repository.upsert(root)
    }

    private func reloadRootsAndSecurityScopes() async throws {
        guard let rootRepository else { return }
        releaseSecurityScopes()

        let storedRoots = try await rootRepository.fetchAll()
        var resolvedRoots: [LibraryRoot] = []

        for var root in storedRoots {
            if let bookmarkData = root.bookmarkData {
                do {
                    let resolution = try bookmarkStore.resolveBookmark(bookmarkData, fallbackPath: root.path)
                    let resolvedURL = resolution.url.standardizedFileURL
                    if bookmarkStore.startAccessing(resolvedURL) {
                        activeScopedURLs.append(resolvedURL)
                    }
                    root.path = resolvedURL.path
                    root.displayName = resolvedURL.lastPathComponent.isEmpty ? resolvedURL.path : resolvedURL.lastPathComponent
                    if resolution.isStale, let id = root.id {
                        if let refreshedData = resolution.refreshedData {
                            try await rootRepository.updateBookmark(id: id, data: refreshedData, isStale: false)
                            root.bookmarkData = refreshedData
                            root.bookmarkStale = false
                        } else {
                            try await rootRepository.updateBookmark(id: id, data: bookmarkData, isStale: true)
                            root.bookmarkStale = true
                        }
                    }
                } catch {
                    if let id = root.id {
                        try? await rootRepository.updateBookmark(id: id, data: bookmarkData, isStale: true)
                    }
                    root.bookmarkStale = true
                }
            }
            resolvedRoots.append(root)
        }

        self.roots = resolvedRoots
    }

    private func reloadInventoryAndActivity() async throws {
        guard let inventoryRepository else { return }
        let fetchedItems = try await inventoryRepository.fetchMediaItems(presentOnly: true)
        let canonicalRoots = self.roots.map { root -> LibraryRoot in
            var resolved = root
            resolved.path = URL(fileURLWithPath: root.path)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            return resolved
        }

        self.items = fetchedItems.map { item in
            var copy = item
            if let match = LibraryRootRepository.preferredRoot(forAbsolutePath: item.absolutePath, among: canonicalRoots) {
                copy.coveringRoles = match.coveringRoles
            }
            return copy
        }

        let fetchedCompanions = try await inventoryRepository.fetchAllCompanionFiles(presentOnly: true)
        var grouped: [Int64: [CompanionFile]] = [:]
        for companion in fetchedCompanions {
            if let itemID = companion.mediaItemID {
                grouped[itemID, default: []].append(companion)
            }
        }
        self.companionsByItemID = grouped

        try await reloadActivity()
    }

    private func reloadMatchesAndPins() async throws {
        guard let inventoryRepository, let pinnedMatchStore else { return }

        let pins = try await pinnedMatchStore.fetchAllPins()
        self.pinnedMatchesByItemID = Dictionary(uniqueKeysWithValues: pins.map { ($0.mediaItemID, $0) })

        var loadedMatches: [Int64: [ItemMatchRecord]] = [:]
        var loadedCandidates: [Int64: [MatchCandidate]] = [:]

        for item in items {
            guard let itemID = item.id,
                  item.category == .video,
                  item.classification == .movie || item.classification == .tvEpisode else {
                continue
            }
            let records = try await inventoryRepository.fetchItemMatches(forMediaItemID: itemID)
            if !records.isEmpty {
                loadedMatches[itemID] = records
            }
            let candidates = records
                .filter { $0.matchStatus == MatchStatus.candidate.rawValue }
                .compactMap { record -> MatchCandidate? in
                    guard let mediaType = TMDBMediaType(rawValue: record.tmdbMediaType) else {
                        return nil
                    }
                    return MatchCandidate(
                        mediaType: mediaType,
                        tmdbID: record.tmdbID,
                        title: record.canonicalTitle,
                        year: record.releaseYear,
                        overview: record.overview,
                        posterPath: record.posterPath,
                        confidence: record.confidence,
                        seasonNumber: record.seasonNumber,
                        episodeNumber: record.episodeNumber,
                        episodeEnd: record.episodeEnd,
                        episodeTitle: record.episodeTitle
                    )
                }
            if !candidates.isEmpty {
                loadedCandidates[itemID] = candidates
            }
        }

        self.itemMatchesByItemID = loadedMatches
        self.candidatesByItemID = loadedCandidates
    }

    private func reloadPlanAndUndoState() async throws {
        if let planRepository {
            let latest = try await planRepository.fetchLatestPlan()
            self.currentPlan = latest
            if let latest {
                self.planMode = latest.mode
                self.isDryRun = latest.isDryRun
            } else {
                self.planMode = ApplyMode(rawValue: settings.defaultApplyMode) ?? .move
                self.isDryRun = true
            }
        }
        if let operationJournal {
            self.canUndo = (try await operationJournal.fetchLatestUndoableBatch()) != nil
        } else {
            self.canUndo = false
        }
    }

    private func reloadDuplicates() async throws {
        guard let duplicateRepository else { return }
        let itemsByID = Dictionary(
            uniqueKeysWithValues: items.compactMap { item in
                item.id.map { ($0, item) }
            }
        )
        self.duplicateGroups = try await duplicateRepository.fetchGroups(itemsByID: itemsByID)
    }

    private func reloadActivity() async throws {
        guard let activityRepository else { return }
        self.activityEntries = try await activityRepository.fetchRecent(limit: 200)
    }

    private func acceptedMatchesByItemID() -> [Int64: ItemMatchRecord] {
        var map: [Int64: ItemMatchRecord] = [:]
        for item in items {
            guard let itemID = item.id, let record = acceptedMatchRecord(for: itemID) else {
                continue
            }
            map[itemID] = record
        }
        return map
    }

    private func acceptedMatchRecord(for itemID: Int64) -> ItemMatchRecord? {
        guard let records = itemMatchesByItemID[itemID] else { return nil }
        return records.first(where: { $0.matchStatus == MatchStatus.pinned.rawValue })
            ?? records.first(where: { $0.matchStatus == MatchStatus.accepted.rawValue })
            ?? records.first(where: { $0.matchStatus == MatchStatus.autoAccepted.rawValue })
    }

    private func logActivity(
        level: ActivityLevel,
        category: ActivityCategory,
        message: String,
        detail: String? = nil
    ) async {
        guard let activityRepository else { return }
        _ = try? await activityRepository.append(
            level: level,
            category: category,
            message: message,
            detail: detail,
            at: Date()
        )
    }

    private func refreshFFprobeAvailability() {
        let located = FFprobeLocator().locate()
        self.ffprobePath = located
        if located != nil {
            self.ffprobeAvailable = true
            self.ffprobeHint = nil
        } else {
            self.ffprobeAvailable = false
            self.ffprobeHint = FFprobeLocator.missingSetupHint
        }
    }

    private static func matchCompanionParentID(
        companion: CompanionFile,
        idByPath: [String: Int64]
    ) -> Int64? {
        let companionURL = URL(fileURLWithPath: companion.absolutePath)
        let directoryPath = companionURL.deletingLastPathComponent().path
        let companionStem = companionURL.deletingPathExtension().lastPathComponent.lowercased()

        let sameDirCandidates = idByPath.filter { path, _ in
            URL(fileURLWithPath: path).deletingLastPathComponent().path == directoryPath
        }
        if let exact = sameDirCandidates.first(where: { path, _ in
            let videoStem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.lowercased()
            return companionStem == videoStem || companionStem.hasPrefix(videoStem + ".") || companionStem.hasPrefix(videoStem + "-")
        }) {
            return exact.value
        }
        if companion.kind == .artwork && sameDirCandidates.count == 1 {
            return sameDirCandidates.first?.value
        }
        return nil
    }

    private static func defaultDatabaseURL() throws -> URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        let directory = appSupport.appendingPathComponent("Shelf", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory.appendingPathComponent("shelf.sqlite", isDirectory: false)
    }
}
