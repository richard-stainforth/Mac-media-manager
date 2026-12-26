import Foundation
import Testing
@testable import ShelfCore

@Suite("Scanner, Database Repositories & Bookmark Fallback Tests")
struct ScannerTests {
    private let unavailableProbe = FFprobeService(executablePath: nil)

    @Test("Ignores OS metadata files and prunes system and hidden directories")
    func ignoreAndPruneRules() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-ignore")
        defer { sandbox.cleanup() }

        try sandbox.writeFile("source/Avatar (2009).mkv")
        try sandbox.writeFile("source/.DS_Store")
        try sandbox.writeFile("source/Thumbs.db")
        try sandbox.writeFile("source/._Avatar (2009).mkv")

        let prunedDirs = [
            "@eaDir",
            "#recycle",
            ".Trash",
            ".Trashes",
            ".Spotlight-V100",
            ".fseventsd",
            ".TemporaryItems",
            ".DocumentRevisions-V100",
            ".hidden"
        ]
        for dir in prunedDirs {
            try sandbox.writeFile("source/\(dir)/Secret Movie (2020).mkv")
        }

        let scanner = FileScanner(ffprobeService: unavailableProbe)
        let root = LibraryRoot(id: 1, role: .source, displayName: "Source", path: sandbox.path(for: "source"))
        let result = try await scanner.scan(roots: [root], runProbe: false)

        #expect(result.items.count == 1)
        #expect(result.items[0].filename == "Avatar (2009).mkv")
        #expect(result.skippedIgnoredCount == 3)
        #expect(result.ffprobeAvailable == false)
        #expect(result.ffprobeHint == FFprobeLocator.missingSetupHint)
    }

    @Test("Classifies packed archives, music, audiobooks, and photos as untouched with nil proposedPath")
    func nonVideoTaxonomyBuckets() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-taxonomy")
        defer { sandbox.cleanup() }

        for ext in ["iso", "img", "rar", "zip"] {
            try sandbox.writeFile("source/archive.\(ext)")
        }
        for ext in ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "aiff", "alac", "wma"] {
            try sandbox.writeFile("source/track.\(ext)")
        }
        for ext in ["m4b", "aa", "aax"] {
            try sandbox.writeFile("source/book.\(ext)")
        }
        for ext in ["jpg", "jpeg", "png", "heic", "heif", "gif", "tiff", "tif", "webp", "raw", "cr2", "nef", "arw", "dng"] {
            try sandbox.writeFile("source/photo.\(ext)")
        }
        try sandbox.writeFile("source/readme.txt")

        let scanner = FileScanner(ffprobeService: unavailableProbe)
        let root = LibraryRoot(id: 1, role: .source, displayName: "Source", path: sandbox.path(for: "source"))
        let result = try await scanner.scan(roots: [root], runProbe: false)

        let packed = result.items.filter { $0.category == .packed }
        #expect(packed.count == 4)
        for item in packed {
            #expect(item.statusBadge == "packed — not renamed")
            #expect(item.reviewReason == "packed — not renamed")
            #expect(item.proposedPath == nil)
        }

        let music = result.items.filter { $0.category == .music }
        #expect(music.count == 10)
        for item in music {
            #expect(item.statusBadge == "music — untouched")
            #expect(item.proposedPath == nil)
        }

        let audiobooks = result.items.filter { $0.category == .audiobook }
        #expect(audiobooks.count == 3)
        for item in audiobooks {
            #expect(item.statusBadge == "audiobook — untouched")
            #expect(item.proposedPath == nil)
        }

        let photos = result.items.filter { $0.category == .photo }
        #expect(photos.count == 14)
        for item in photos {
            #expect(item.statusBadge == "photo — untouched")
            #expect(item.proposedPath == nil)
        }

        // Unrecognised `.txt` file is ignored completely.
        #expect(result.items.contains { $0.filename == "readme.txt" } == false)
    }

    @Test("Artwork binds to video folder while standalone poster.jpg stays photo")
    func artworkVsStandalonePhoto() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-artwork")
        defer { sandbox.cleanup() }

        try sandbox.writeFile("source/Avatar (2009)/Avatar (2009).mkv")
        try sandbox.writeFile("source/Avatar (2009)/poster.jpg")
        try sandbox.writeFile("source/Avatar (2009)/fanart.jpg")
        try sandbox.writeFile("source/Avatar (2009)/folder.jpg")
        try sandbox.writeFile("source/Avatar (2009)/Avatar (2009).nfo")
        try sandbox.writeFile("source/Avatar (2009)/Avatar (2009).en.sub")
        try sandbox.writeFile("source/Avatar (2009)/Avatar (2009).en.idx")
        try sandbox.writeFile("source/Photos/poster.jpg")

        let scanner = FileScanner(ffprobeService: unavailableProbe)
        let root = LibraryRoot(id: 1, role: .source, displayName: "Source", path: sandbox.path(for: "source"))
        let result = try await scanner.scan(roots: [root], runProbe: false)

        let artwork = result.companions.filter { $0.kind == .artwork }
        #expect(Set(artwork.map(\.filename)) == Set(["poster.jpg", "fanart.jpg", "folder.jpg"]))
        for entry in artwork {
            #expect(entry.proposedPath == "Avatar (2009)/\(entry.filename)")
            #expect(entry.needsReview == false)
        }

        let standalone = result.items.first { $0.relativePath == "Photos/poster.jpg" }
        #expect(standalone != nil)
        #expect(standalone?.category == .photo)
        #expect(standalone?.proposedPath == nil)

        let nfo = result.companions.first { $0.kind == .nfo }
        #expect(nfo?.filename == "Avatar (2009).nfo")
        #expect(nfo?.proposedPath == "Avatar (2009)/Avatar (2009).nfo")

        let vobsubSub = result.companions.first { $0.kind == .vobsubSub }
        let vobsubIdx = result.companions.first { $0.kind == .vobsubIdx }
        #expect(vobsubSub != nil)
        #expect(vobsubIdx != nil)
        #expect(vobsubSub?.pairKey != nil)
        #expect(vobsubSub?.pairKey == vobsubIdx?.pairKey)
        #expect(vobsubSub?.proposedPath == "Avatar (2009)/Avatar (2009).en.sub")
        #expect(vobsubIdx?.proposedPath == "Avatar (2009)/Avatar (2009).en.idx")
    }

    @Test("Skips symlink cycles and symlinks escaping root")
    func symlinkSafety() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-symlinks")
        defer { sandbox.cleanup() }

        try sandbox.writeFile("root/Movies/Avatar (2009).mkv")
        try sandbox.writeFile("outside/Secret (2022).mkv")
        try sandbox.createSymlink("root/Movies/loop", destinationPath: sandbox.path(for: "root"))
        try sandbox.createSymlink("root/Movies/escape_dir", destinationPath: sandbox.path(for: "outside"))
        try sandbox.createSymlink("root/Movies/escape_file.mkv", destinationPath: sandbox.path(for: "outside/Secret (2022).mkv"))

        let scanner = FileScanner(ffprobeService: unavailableProbe)
        let root = LibraryRoot(id: 1, role: .source, displayName: "Source", path: sandbox.path(for: "root"))
        let result = try await scanner.scan(roots: [root], runProbe: false)

        #expect(result.items.count == 1)
        #expect(result.items[0].filename == "Avatar (2009).mkv")
    }

    @Test("Overlapping roots deduplicate files and prefer destination root")
    func overlappingRootsDedupe() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-overlap")
        defer { sandbox.cleanup() }

        try sandbox.writeFile("shared/Avatar (2009).mkv")
        let sharedPath = sandbox.path(for: "shared")

        let sourceRoot = LibraryRoot(id: 1, role: .source, displayName: "Source", path: sharedPath)
        let moviesDest = LibraryRoot(id: 2, role: .moviesDestination, displayName: "Movies", path: sharedPath)

        let scanner = FileScanner(ffprobeService: unavailableProbe)
        let result = try await scanner.scan(roots: [sourceRoot, moviesDest], runProbe: false)

        #expect(result.items.count == 1)
        #expect(result.items[0].rootID == 2)
        #expect(result.items[0].coveringRoles == Set([.source, .moviesDestination]))
    }

    @Test("SQLite migrations and all 4 Phase 1 repositories round-trip")
    func sqliteRepositoriesRoundTrip() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-sqlite")
        defer { sandbox.cleanup() }

        let dbPath = sandbox.path(for: "shelf.sqlite")
        let connection = try SQLiteConnection(path: dbPath)
        try await SchemaMigrations.migrate(connection)
        // Re-running migrations should be idempotent.
        try await SchemaMigrations.migrate(connection)

        let tableRows = try await connection.query(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name;"
        )
        let tableNames = Set(tableRows.compactMap { $0.string("name") })
        let expectedTables: Set<String> = [
            "settings", "library_roots", "media_items", "companion_files",
            "tmdb_cache", "pinned_matches", "item_matches", "plans",
            "plan_operations", "journal_batches", "journal_entries",
            "duplicate_groups", "duplicate_members", "activity_log"
        ]
        #expect(tableNames == expectedTables)

        // LibraryRootRepository: allows same path under distinct roles, rejects duplicate (role, path).
        let rootRepo = LibraryRootRepository(connection: connection)
        let sharedPath = sandbox.path(for: "library")
        let source = try await rootRepo.upsert(
            LibraryRoot(role: .source, displayName: "Source", path: sharedPath, bookmarkData: Data("src".utf8))
        )
        let moviesDest = try await rootRepo.upsert(
            LibraryRoot(role: .moviesDestination, displayName: "Movies", path: sharedPath, bookmarkData: Data("mov".utf8))
        )
        #expect(source.id != nil)
        #expect(moviesDest.id != nil)
        #expect(source.id != moviesDest.id)

        let fetchedRoots = try await rootRepo.fetchAll()
        #expect(fetchedRoots.count == 2)

        let preferred = LibraryRootRepository.preferredRoot(
            forAbsolutePath: "\(sharedPath)/Avatar (2009).mkv",
            among: fetchedRoots
        )
        #expect(preferred?.preferred.id == moviesDest.id)
        #expect(preferred?.coveringRoles == Set([.source, .moviesDestination]))

        let nowISO = "2026-12-26T10:00:00.000Z"
        var duplicateRejected = false
        do {
            try await connection.execute(
                """
                INSERT INTO library_roots (role, display_name, path, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?);
                """,
                bindings: [.text("source"), .text("Dup"), .text(sharedPath), .text(nowISO), .text(nowISO)]
            )
        } catch {
            duplicateRejected = true
        }
        #expect(duplicateRejected == true)

        // MediaInventoryRepository: upsert, hash preservation, invalidation on size/mtime change, and missing marking.
        let inventoryRepo = MediaInventoryRepository(connection: connection)
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_001_000)

        let initialItem = MediaItem(
            rootID: moviesDest.id!,
            absolutePath: "\(sharedPath)/Avatar (2009).mkv",
            relativePath: "Avatar (2009).mkv",
            filename: "Avatar (2009).mkv",
            fileExtension: "mkv",
            category: .video,
            classification: .movie,
            reviewStatus: .ready,
            fileSize: 1024,
            mtimeNs: 123_456,
            parsedTitle: "Avatar",
            parsedYear: 2009,
            fastHashSHA256: "fast-abc",
            fullHashSHA256: "full-xyz",
            hashStatus: .fullHashed,
            hashSourceSize: 1024,
            hashSourceMtimeNs: 123_456,
            lastSeenAt: t1,
            createdAt: t1,
            updatedAt: t1
        )
        let savedItems = try await inventoryRepo.upsertMediaItems([initialItem])
        #expect(savedItems.count == 1)
        let itemID = savedItems[0].id!

        // Rescan with unchanged size & mtime and unhashed status preserves existing hashes.
        var unchangedRescan = initialItem
        unchangedRescan.fastHashSHA256 = nil
        unchangedRescan.fullHashSHA256 = nil
        unchangedRescan.hashStatus = .unhashed
        unchangedRescan.hashSourceSize = nil
        unchangedRescan.hashSourceMtimeNs = nil
        unchangedRescan.lastSeenAt = t2
        unchangedRescan.updatedAt = t2

        let preserved = try await inventoryRepo.upsertMediaItems([unchangedRescan])
        #expect(preserved[0].fastHashSHA256 == "fast-abc")
        #expect(preserved[0].fullHashSHA256 == "full-xyz")
        #expect(preserved[0].hashStatus == .fullHashed)

        // Rescan with changed file size invalidates cached hashes.
        var changedRescan = unchangedRescan
        changedRescan.fileSize = 2048
        let invalidated = try await inventoryRepo.upsertMediaItems([changedRescan])
        #expect(invalidated[0].fastHashSHA256 == nil)
        #expect(invalidated[0].fullHashSHA256 == nil)
        #expect(invalidated[0].hashStatus == .unhashed)

        // Companion file round-trip + markMissingNotSeen.
        let companion = CompanionFile(
            rootID: moviesDest.id!,
            mediaItemID: itemID,
            absolutePath: "\(sharedPath)/Avatar (2009).en.srt",
            filename: "Avatar (2009).en.srt",
            fileExtension: "srt",
            kind: .subtitle,
            languageCode: "en",
            fileSize: 512,
            mtimeNs: 111,
            lastSeenAt: t1,
            createdAt: t1,
            updatedAt: t1
        )
        _ = try await inventoryRepo.upsertCompanionFiles([companion])
        try await inventoryRepo.markMissingNotSeen(inRootIDs: [moviesDest.id!], since: t2)

        let presentItems = try await inventoryRepo.fetchMediaItems(presentOnly: true)
        #expect(presentItems.count == 1)
        let presentCompanions = try await inventoryRepo.fetchCompanionFiles(forMediaItemID: itemID, presentOnly: true)
        #expect(presentCompanions.isEmpty)
        let allCompanions = try await inventoryRepo.fetchAllCompanionFiles(presentOnly: false)
        #expect(allCompanions.count == 1)
        #expect(allCompanions[0].isPresent == false)

        // SettingsRepository: default 52_428_800 and secret key rejection.
        let settingsRepo = SettingsRepository(connection: connection)
        let defaults = try await settingsRepo.load()
        #expect(defaults.minimumFeatureSizeBytes == 52_428_800)
        #expect(defaults.writeTMDBID == true)
        #expect(defaults.downloadPosters == false)
        #expect(defaults.defaultApplyMode == "move")

        await #expect(throws: SettingsRepositoryError.secretKeyDisallowed(key: "tmdb_api_key")) {
            try await settingsRepo.setValue("should-not-save", forKey: "tmdb_api_key")
        }

        let updatedSettings = AppSettings(
            minimumFeatureSizeBytes: 100_000_000,
            writeTMDBID: false,
            downloadPosters: true,
            defaultApplyMode: "copy"
        )
        try await settingsRepo.save(updatedSettings)
        #expect(try await settingsRepo.load() == updatedSettings)

        // ActivityRepository: append and fetchRecent descending order.
        let activityRepo = ActivityRepository(connection: connection)
        let older = try await activityRepo.append(
            level: .info,
            category: .scan,
            message: "First scan",
            detail: "1 file",
            at: t1
        )
        let newer = try await activityRepo.append(
            level: .warning,
            category: .probe,
            message: "ffprobe missing",
            at: t2
        )
        let recent = try await activityRepo.fetchRecent(limit: 10)
        #expect(recent.count == 2)
        #expect(recent[0].id == newer.id)
        #expect(recent[1].id == older.id)
        #expect(recent[1].detail == "1 file")

        await connection.close()
    }

    @Test("PlainPathBookmarkStore round-trips URLs and falls back cleanly")
    func plainPathBookmarkStoreRoundTrip() throws {
        let sandbox = try TempSandbox(prefix: "shelf-bookmark")
        defer { sandbox.cleanup() }

        let folder = try sandbox.createDirectory("Movies")
        let store = PlainPathBookmarkStore()

        let data = try store.createBookmark(for: folder)
        let resolved = try store.resolveBookmark(data, fallbackPath: nil)
        #expect(resolved.url.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(resolved.isStale == false)

        let fallback = try store.resolveBookmark(Data(), fallbackPath: folder.path)
        #expect(fallback.url.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(fallback.isStale == true)

        #expect(throws: BookmarkError.invalidBookmarkData) {
            try store.resolveBookmark(Data(), fallbackPath: nil)
        }
        #expect(store.startAccessing(resolved.url) == true)
        store.stopAccessing(resolved.url)
    }

    @Test("Nested overlapping roots prefer destination root and FileScanner links extras to parent movie")
    func nestedOverlapAndExtraLinking() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-nested-extra")
        defer { sandbox.cleanup() }

        let outerSource = try sandbox.createDirectory("Library")
        let nestedMovies = try sandbox.createDirectory("Library/Movies")
        let feature = try sandbox.writeFile(
            "Library/Movies/Avatar (2009)/Avatar (2009).mkv",
            contents: Data("feature".utf8)
        )
        let inlineExtra = try sandbox.writeFile(
            "Library/Movies/Avatar (2009)/Making Of-featurette.mkv",
            contents: Data("inline".utf8)
        )
        let subfolderExtra = try sandbox.writeFile(
            "Library/Movies/Avatar (2009)/Trailers/Theatrical Trailer.mkv",
            contents: Data("trailer".utf8)
        )

        let roots = [
            LibraryRoot(id: 1, role: .source, displayName: "Library", path: outerSource.path),
            LibraryRoot(id: 2, role: .moviesDestination, displayName: "Movies", path: nestedMovies.path)
        ]

        let scanner = FileScanner(ffprobeService: FFprobeService(executablePath: nil))
        let result = try await scanner.scan(roots: roots, runProbe: false)

        let featurePath = feature.resolvingSymlinksInPath().standardizedFileURL.path
        let inlinePath = inlineExtra.resolvingSymlinksInPath().standardizedFileURL.path
        let subfolderPath = subfolderExtra.resolvingSymlinksInPath().standardizedFileURL.path

        #expect(result.items.count == 3)
        let scannedFeature = result.items.first { $0.absolutePath == featurePath }
        #expect(scannedFeature?.rootID == 2)
        #expect(scannedFeature?.coveringRoles == Set([.source, .moviesDestination]))

        #expect(result.parentPathByExtraPath[inlinePath] == featurePath)
        #expect(result.parentPathByExtraPath[subfolderPath] == featurePath)
    }
}
