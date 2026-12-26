import Foundation
import Testing
@testable import ShelfCore

@Suite("Plan Builder & Persistence Tests")
struct PlanBuilderTests {
    private func makeRoots(in sandbox: TempSandbox, sameRoot: Bool = false) async throws -> (
        connection: SQLiteConnection,
        planRepo: PlanRepository,
        sourceRoot: LibraryRoot,
        moviesRoot: LibraryRoot,
        tvRoot: LibraryRoot
    ) {
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)
        let rootRepo = LibraryRootRepository(connection: connection)
        let planRepo = PlanRepository(connection: connection)

        let moviesURL = try sandbox.createDirectory("Movies")
        let tvURL = try sandbox.createDirectory("TV")
        let sourceURL = sameRoot ? moviesURL : try sandbox.createDirectory("Source")

        let sourceRoot = try await rootRepo.upsert(LibraryRoot(role: .source, displayName: "Source", path: sourceURL.path))
        let moviesRoot = try await rootRepo.upsert(LibraryRoot(role: .moviesDestination, displayName: "Movies", path: moviesURL.path))
        let tvRoot = try await rootRepo.upsert(LibraryRoot(role: .tvShowsDestination, displayName: "TV", path: tvURL.path))
        return (connection, planRepo, sourceRoot, moviesRoot, tvRoot)
    }

    private func makeVideoItem(
        id: Int64,
        root: LibraryRoot,
        absolutePath: String,
        classification: VideoClassification,
        reviewStatus: ReviewStatus = .confirmed,
        title: String? = nil,
        year: Int? = nil,
        tmdbID: Int? = nil,
        edition: String? = nil,
        resolution: String? = nil,
        source: String? = nil,
        codec: String? = nil,
        extraType: ExtraType? = nil,
        extraTitle: String? = nil,
        parentItemID: Int64? = nil
    ) -> MediaItem {
        let url = URL(fileURLWithPath: absolutePath)
        return MediaItem(
            id: id,
            rootID: root.id ?? 1,
            absolutePath: absolutePath,
            relativePath: url.lastPathComponent,
            filename: url.lastPathComponent,
            fileExtension: url.pathExtension.lowercased(),
            category: .video,
            classification: classification,
            reviewStatus: reviewStatus,
            fileSize: 60_000_000,
            mtimeNs: 1000,
            resolutionTier: resolution,
            videoCodec: codec,
            parsedTitle: title,
            parsedYear: year,
            parsedEdition: edition,
            parsedTMDBID: tmdbID,
            parsedExtraType: extraType,
            parsedExtraTitle: extraTitle,
            parsedResolution: resolution,
            parsedSource: source,
            parsedVideoCodec: codec,
            parentItemID: parentItemID
        )
    }

    @Test("Dry-run plan writes zero files or directories and persists cleanly in PlanRepository")
    func dryRunWritesNothingAndPersists() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-dry")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let srcFile = try sandbox.writeFile("Source/Avatar (2009).mkv", contents: Data("movie".utf8))
        let draft = makeVideoItem(
            id: 1,
            root: env.sourceRoot,
            absolutePath: srcFile.path,
            classification: .movie,
            title: "Avatar",
            year: 2009,
            tmdbID: 19995
        )
        let item = try await MediaInventoryRepository(connection: env.connection).upsertMediaItems([draft])[0]

        let builder = PlanBuilder()
        let plan = builder.buildPlan(items: [item], roots: [env.sourceRoot, env.moviesRoot, env.tvRoot], mode: .move)

        #expect(plan.isDryRun == true)
        #expect(plan.operations.contains { $0.opKind == .createDirectory })
        #expect(plan.operations.contains { $0.opKind == .move })

        // Verify zero filesystem writes occurred in destination.
        let destContents = try FileManager.default.contentsOfDirectory(atPath: env.moviesRoot.path)
        #expect(destContents.isEmpty)
        #expect(FileManager.default.fileExists(atPath: srcFile.path))

        // Persist and reload from plans + plan_operations.
        let saved = try await env.planRepo.savePlan(plan)
        let savedID = try #require(saved.id)
        let reloaded = try #require(await env.planRepo.fetchPlan(id: savedID))
        let latest = try #require(await env.planRepo.fetchLatestPlan())

        #expect(reloaded.isDryRun == true)
        #expect(reloaded.operationCount == plan.operations.count)
        #expect(reloaded.operations.count == plan.operations.count)
        #expect(latest.id == savedID)
    }

    @Test("Move mode emits move ops while Copy mode emits copy ops")
    func moveVsCopyOperations() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-modes")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let srcFile = try sandbox.writeFile("Source/Dune (2021).mkv")
        let item = makeVideoItem(
            id: 1,
            root: env.sourceRoot,
            absolutePath: srcFile.path,
            classification: .movie,
            title: "Dune",
            year: 2021
        )

        let builder = PlanBuilder()
        let movePlan = builder.buildPlan(items: [item], roots: [env.sourceRoot, env.moviesRoot], mode: .move)
        let copyPlan = builder.buildPlan(items: [item], roots: [env.sourceRoot, env.moviesRoot], mode: .copy)

        #expect(movePlan.operations.filter { $0.opKind == .move }.count == 1)
        #expect(movePlan.operations.filter { $0.opKind == .copy }.isEmpty)
        #expect(copyPlan.operations.filter { $0.opKind == .copy }.count == 1)
        #expect(copyPlan.operations.filter { $0.opKind == .move }.isEmpty)
        #expect(copyPlan.operations.first { $0.opKind == .copy }?.fromPath == srcFile.path)
    }

    @Test("Bundles subtitles (including VobSub .sub+.idx), artwork, and .nfo alongside parent video")
    func bundlesCompanionsIncludingVobSub() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-companions")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let movieURL = try sandbox.writeFile("Source/The Matrix (1999).mkv")
        let srtURL = try sandbox.writeFile("Source/The Matrix (1999).en.srt")
        let subURL = try sandbox.writeFile("Source/The Matrix (1999).en.sub")
        let idxURL = try sandbox.writeFile("Source/The Matrix (1999).en.idx")
        let artURL = try sandbox.writeFile("Source/poster.jpg")
        let nfoURL = try sandbox.writeFile("Source/The Matrix (1999).nfo")

        let movie = makeVideoItem(
            id: 1,
            root: env.sourceRoot,
            absolutePath: movieURL.path,
            classification: .movie,
            title: "The Matrix",
            year: 1999,
            tmdbID: 603
        )
        let companions = [
            CompanionFile(id: 10, rootID: env.sourceRoot.id!, mediaItemID: 1, absolutePath: srtURL.path, filename: srtURL.lastPathComponent, fileExtension: "srt", kind: .subtitle, languageCode: "en", fileSize: 10, mtimeNs: 1),
            CompanionFile(id: 11, rootID: env.sourceRoot.id!, mediaItemID: 1, absolutePath: subURL.path, filename: subURL.lastPathComponent, fileExtension: "sub", kind: .vobsubSub, languageCode: "en", pairKey: "matrix-en", fileSize: 10, mtimeNs: 1),
            CompanionFile(id: 12, rootID: env.sourceRoot.id!, mediaItemID: 1, absolutePath: idxURL.path, filename: idxURL.lastPathComponent, fileExtension: "idx", kind: .vobsubIdx, languageCode: "en", pairKey: "matrix-en", fileSize: 10, mtimeNs: 1),
            CompanionFile(id: 13, rootID: env.sourceRoot.id!, mediaItemID: 1, absolutePath: artURL.path, filename: artURL.lastPathComponent, fileExtension: "jpg", kind: .artwork, fileSize: 10, mtimeNs: 1),
            CompanionFile(id: 14, rootID: env.sourceRoot.id!, mediaItemID: 1, absolutePath: nfoURL.path, filename: nfoURL.lastPathComponent, fileExtension: "nfo", kind: .nfo, fileSize: 10, mtimeNs: 1)
        ]

        let plan = PlanBuilder().buildPlan(
            items: [movie],
            companions: companions,
            roots: [env.sourceRoot, env.moviesRoot],
            mode: .move
        )

        let fileOps = plan.operations.filter { $0.opKind == .move }
        #expect(fileOps.count == 6)

        let targets = Set(fileOps.map(\.toPath))
        let folder = sandbox.path(for: "Movies/The Matrix (1999) {tmdb-603}")
        #expect(targets.contains("\(folder)/The Matrix (1999) {tmdb-603}.mkv"))
        #expect(targets.contains("\(folder)/The Matrix (1999) {tmdb-603}.en.srt"))
        #expect(targets.contains("\(folder)/The Matrix (1999) {tmdb-603}.en.sub"))
        #expect(targets.contains("\(folder)/The Matrix (1999) {tmdb-603}.en.idx"))
        #expect(targets.contains("\(folder)/poster.jpg"))
        #expect(targets.contains("\(folder)/The Matrix (1999).nfo"))
    }

    @Test("Uses inline extras for single-version movie and exact Plex subfolders for multi-version movie")
    func inlineVsSubfolderExtras() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-extras")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let m1080 = try sandbox.writeFile("Source/Movie (2020) 1080p.mkv")
        let m2160 = try sandbox.writeFile("Source/Movie (2020) 2160p.mkv")
        let extraFile = try sandbox.writeFile("Source/Making Of-featurette.mkv")

        let item1080 = makeVideoItem(id: 1, root: env.sourceRoot, absolutePath: m1080.path, classification: .movie, title: "Movie", year: 2020, resolution: "1080p")
        let item2160 = makeVideoItem(id: 2, root: env.sourceRoot, absolutePath: m2160.path, classification: .movie, title: "Movie", year: 2020, resolution: "2160p")
        let extra = makeVideoItem(id: 3, root: env.sourceRoot, absolutePath: extraFile.path, classification: .extra, extraType: .featurette, extraTitle: "Making Of", parentItemID: 1)

        let singlePlan = PlanBuilder().buildPlan(items: [item1080, extra], roots: [env.sourceRoot, env.moviesRoot], mode: .move)
        let singleExtraOp = try #require(singlePlan.operations.first { $0.mediaItemID == 3 })
        #expect(singleExtraOp.toPath == sandbox.path(for: "Movies/Movie (2020)/Making Of-featurette.mkv"))

        let multiPlan = PlanBuilder().buildPlan(items: [item1080, item2160, extra], roots: [env.sourceRoot, env.moviesRoot], mode: .move)
        let multiExtraOp = try #require(multiPlan.operations.first { $0.mediaItemID == 3 })
        #expect(multiExtraOp.toPath == sandbox.path(for: "Movies/Movie (2020)/Featurettes/Making Of.mkv"))
    }

    @Test("Adds version suffixes for 1080p/2160p and source/codec fallback when resolutions match")
    func versionSuffixDisambiguation() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-versions")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let f1080 = try sandbox.writeFile("Source/Alien (1979) 1080p.mkv")
        let f2160 = try sandbox.writeFile("Source/Alien (1979) 2160p.mkv")

        let a1080 = makeVideoItem(id: 1, root: env.sourceRoot, absolutePath: f1080.path, classification: .movie, title: "Alien", year: 1979, resolution: "1080p")
        let a2160 = makeVideoItem(id: 2, root: env.sourceRoot, absolutePath: f2160.path, classification: .movie, title: "Alien", year: 1979, resolution: "2160p")

        let resPlan = PlanBuilder().buildPlan(items: [a1080, a2160], roots: [env.sourceRoot, env.moviesRoot], mode: .move)
        let resPaths = Set(resPlan.operations.filter { $0.opKind == .move }.map { URL(fileURLWithPath: $0.toPath).lastPathComponent })
        #expect(resPaths == ["Alien (1979) - 1080p.mkv", "Alien (1979) - 2160p.mkv"])

        // Same resolution falls back to source/codec disambiguation.
        let bluray = try sandbox.writeFile("Source/Heat (1995) 1080p BluRay x264.mkv")
        let webdl = try sandbox.writeFile("Source/Heat (1995) 1080p WEB-DL x265.mkv")
        let h1 = makeVideoItem(id: 3, root: env.sourceRoot, absolutePath: bluray.path, classification: .movie, title: "Heat", year: 1995, resolution: "1080p", source: "BluRay", codec: "x264")
        let h2 = makeVideoItem(id: 4, root: env.sourceRoot, absolutePath: webdl.path, classification: .movie, title: "Heat", year: 1995, resolution: "1080p", source: "WEB-DL", codec: "x265")

        let tiePlan = PlanBuilder().buildPlan(items: [h1, h2], roots: [env.sourceRoot, env.moviesRoot], mode: .move)
        let tieOps = tiePlan.operations.filter { $0.opKind == .move }
        #expect(tieOps.count == 2)
        #expect(tieOps[0].toPath != tieOps[1].toPath)
        #expect(tieOps.contains { $0.toPath.contains("BluRay") })
        #expect(tieOps.contains { $0.toPath.contains("WEB-DL") })
    }

    @Test("Flags pre-existing destination file as collision and deselects it")
    func preExistingCollisionFlagged() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-collision")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let srcFile = try sandbox.writeFile("Source/Avatar (2009).mkv", contents: Data("new".utf8))
        _ = try sandbox.writeFile("Movies/Avatar (2009)/Avatar (2009).mkv", contents: Data("existing".utf8))

        let item = makeVideoItem(id: 1, root: env.sourceRoot, absolutePath: srcFile.path, classification: .movie, title: "Avatar", year: 2009)
        let plan = PlanBuilder().buildPlan(items: [item], roots: [env.sourceRoot, env.moviesRoot], mode: .move)

        let op = try #require(plan.operations.first { $0.fromPath == srcFile.path })
        #expect(op.collisionStatus == .collision)
        #expect(op.isSelected == false)
        #expect(plan.collisionCount == 1)
    }

    @Test("Same source and destination root produces zero self-move ops and empty diff on re-plan")
    func sameSourceAndDestinationIdempotent() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-same-root")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox, sameRoot: true)
        let messyFile = try sandbox.writeFile("Movies/Avatar.2009.1080p.mkv")
        let messyItem = makeVideoItem(id: 1, root: env.moviesRoot, absolutePath: messyFile.path, classification: .movie, title: "Avatar", year: 2009, resolution: "1080p")

        let initialPlan = PlanBuilder().buildPlan(items: [messyItem], roots: [env.sourceRoot, env.moviesRoot], mode: .move)
        let fileOps = initialPlan.operations.filter { $0.opKind == .move || $0.opKind == .rename }
        #expect(fileOps.count == 1)
        #expect(fileOps[0].fromPath != fileOps[0].toPath)

        // Already canonical item yields an empty diff.
        let canonicalFile = try sandbox.writeFile("Movies/Dune (2021)/Dune (2021).mkv")
        let canonicalItem = makeVideoItem(id: 2, root: env.moviesRoot, absolutePath: canonicalFile.path, classification: .movie, title: "Dune", year: 2021)
        let replan = PlanBuilder().buildPlan(items: [canonicalItem], roots: [env.sourceRoot, env.moviesRoot], mode: .move)
        #expect(replan.operations.isEmpty)
    }

    @Test("Excludes samples, packed archives, music, audiobooks, photos, and needs-review items")
    func excludesIneligibleItems() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-plan-exclude")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let sample = MediaItem(rootID: env.sourceRoot.id!, absolutePath: try sandbox.writeFile("Source/sample.mkv").path, relativePath: "sample.mkv", filename: "sample.mkv", fileExtension: "mkv", category: .video, classification: .sample, reviewStatus: .flagged, fileSize: 100, mtimeNs: 1)
        let packed = MediaItem(rootID: env.sourceRoot.id!, absolutePath: try sandbox.writeFile("Source/archive.iso").path, relativePath: "archive.iso", filename: "archive.iso", fileExtension: "iso", category: .packed, reviewStatus: .ignored, fileSize: 100, mtimeNs: 1)
        let music = MediaItem(rootID: env.sourceRoot.id!, absolutePath: try sandbox.writeFile("Source/song.mp3").path, relativePath: "song.mp3", filename: "song.mp3", fileExtension: "mp3", category: .music, reviewStatus: .ignored, fileSize: 100, mtimeNs: 1)
        let audiobook = MediaItem(rootID: env.sourceRoot.id!, absolutePath: try sandbox.writeFile("Source/book.m4b").path, relativePath: "book.m4b", filename: "book.m4b", fileExtension: "m4b", category: .audiobook, reviewStatus: .ignored, fileSize: 100, mtimeNs: 1)
        let photo = MediaItem(rootID: env.sourceRoot.id!, absolutePath: try sandbox.writeFile("Source/photo.jpg").path, relativePath: "photo.jpg", filename: "photo.jpg", fileExtension: "jpg", category: .photo, reviewStatus: .ignored, fileSize: 100, mtimeNs: 1)
        let needsReview = makeVideoItem(id: 6, root: env.sourceRoot, absolutePath: try sandbox.writeFile("Source/Inception.mkv").path, classification: .movie, reviewStatus: .needsReview, title: "Inception", year: nil)

        let plan = PlanBuilder().buildPlan(
            items: [sample, packed, music, audiobook, photo, needsReview],
            roots: [env.sourceRoot, env.moviesRoot, env.tvRoot],
            mode: .move
        )
        #expect(plan.operations.isEmpty)
    }

    @Test("Replacing destination root preserves plan_operations foreign key and clears stale items")
    func replaceDestinationRootPreservesPlanHistoryAndClearsStaleItems() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-replace-root")
        defer { sandbox.cleanup() }

        let env = try await makeRoots(in: sandbox)
        let rootRepo = LibraryRootRepository(connection: env.connection)
        let inventoryRepo = MediaInventoryRepository(connection: env.connection)
        let planRepo = PlanRepository(connection: env.connection)

        let existingDestFile = try sandbox.writeFile("Movies/Old (2000)/Old (2000).mkv")
        let staleItem = makeVideoItem(
            id: 1,
            root: env.moviesRoot,
            absolutePath: existingDestFile.path,
            classification: .movie,
            title: "Old",
            year: 2000
        )
        _ = try await inventoryRepo.upsertMediaItems([staleItem])

        let srcFile = try sandbox.writeFile("Source/Avatar (2009).mkv")
        let srcItem = makeVideoItem(
            id: 2,
            root: env.sourceRoot,
            absolutePath: srcFile.path,
            classification: .movie,
            title: "Avatar",
            year: 2009
        )
        let savedSrc = try await inventoryRepo.upsertMediaItems([srcItem])[0]

        let plan = PlanBuilder().buildPlan(
            items: [savedSrc],
            roots: [env.sourceRoot, env.moviesRoot],
            mode: .move
        )
        _ = try await planRepo.savePlan(plan)

        let newMoviesDir = sandbox.path(for: "Movies-New")
        let moviesID = try #require(env.moviesRoot.id)
        let replacement = LibraryRoot(
            id: moviesID,
            role: .moviesDestination,
            displayName: "Movies-New",
            path: newMoviesDir
        )
        let updated = try await rootRepo.replaceRoot(id: moviesID, with: replacement)
        #expect(updated.id == moviesID)
        #expect(updated.path == newMoviesDir)

        let allRemaining = try await inventoryRepo.fetchMediaItems()
        let remainingForMoviesRoot = allRemaining.filter { $0.rootID == moviesID }
        #expect(remainingForMoviesRoot.isEmpty)

        let remainingForSourceRoot = allRemaining.filter { $0.rootID == env.sourceRoot.id! }
        #expect(remainingForSourceRoot.count == 1)
    }
}
