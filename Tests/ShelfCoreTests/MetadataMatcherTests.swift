import Foundation
import Testing
@testable import ShelfCore

@Suite("TMDB Metadata Matcher & Pinning Tests")
struct MetadataMatcherTests {
    private struct Harness {
        let sandbox: TempSandbox
        let connection: SQLiteConnection
        let rootRepo: LibraryRootRepository
        let inventoryRepo: MediaInventoryRepository
        let pinnedStore: PinnedMatchStore
        let activityRepo: ActivityRepository
        let http: FakeHTTPClient
        let secretStore: InMemorySecretStore
        let matcher: MetadataMatcher
        let sourceRoot: LibraryRoot
    }

    private func makeHarness(apiKey: String? = "test-tmdb-key") async throws -> Harness {
        let sandbox = try TempSandbox(prefix: "shelf-matcher")
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)

        let rootRepo = LibraryRootRepository(connection: connection)
        let inventoryRepo = MediaInventoryRepository(connection: connection)
        let pinnedStore = PinnedMatchStore(connection: connection)
        let activityRepo = ActivityRepository(connection: connection)

        let sourceRoot = try await rootRepo.upsert(
            LibraryRoot(role: .source, displayName: "Source", path: sandbox.path(for: "source"))
        )

        var initialSecrets: [SecretStoreAccount: String] = [:]
        if let apiKey {
            initialSecrets[.tmdbAPIv3Key] = apiKey
        }
        let secretStore = InMemorySecretStore(initialValues: initialSecrets)
        let http = FakeHTTPClient()
        let rateLimiter = TMDBRateLimiter(maxTokens: 100, refillPerSecond: 100, sleep: { _ in })
        let client = TMDBClient(httpClient: http, secretStore: secretStore, cache: nil, rateLimiter: rateLimiter)
        let matcher = MetadataMatcher(
            client: client,
            pinnedStore: pinnedStore,
            inventoryRepository: inventoryRepo,
            activityRepository: activityRepo
        )
        return Harness(
            sandbox: sandbox,
            connection: connection,
            rootRepo: rootRepo,
            inventoryRepo: inventoryRepo,
            pinnedStore: pinnedStore,
            activityRepo: activityRepo,
            http: http,
            secretStore: secretStore,
            matcher: matcher,
            sourceRoot: sourceRoot
        )
    }

    private func insertMovie(
        harness: Harness,
        filename: String,
        title: String,
        year: Int?,
        reviewStatus: ReviewStatus = .ready
    ) async throws -> MediaItem {
        let path = harness.sandbox.path(for: "source/\(filename)")
        let item = MediaItem(
            rootID: try #require(harness.sourceRoot.id),
            absolutePath: path,
            relativePath: filename,
            filename: filename,
            fileExtension: "mkv",
            category: .video,
            classification: .movie,
            reviewStatus: reviewStatus,
            fileSize: 60_000_000,
            mtimeNs: 1000,
            parsedTitle: title,
            parsedYear: year,
            proposedPath: year.map { "\(title) (\($0))/\(title) (\($0)).mkv" }
        )
        return try await harness.inventoryRepo.upsertMediaItems([item])[0]
    }

    private func insertTVEpisode(
        harness: Harness,
        filename: String,
        title: String,
        year: Int?,
        season: Int,
        epStart: Int,
        epEnd: Int? = nil
    ) async throws -> MediaItem {
        let path = harness.sandbox.path(for: "source/\(filename)")
        let item = MediaItem(
            rootID: try #require(harness.sourceRoot.id),
            absolutePath: path,
            relativePath: filename,
            filename: filename,
            fileExtension: "mkv",
            category: .video,
            classification: .tvEpisode,
            reviewStatus: .ready,
            fileSize: 60_000_000,
            mtimeNs: 1000,
            parsedTitle: title,
            parsedYear: year,
            parsedSeason: season,
            parsedEpisodeStart: epStart,
            parsedEpisodeEnd: epEnd ?? epStart
        )
        return try await harness.inventoryRepo.upsertMediaItems([item])[0]
    }

    @Test("Single exact normalised title and exact year auto-accepts and honours writeTMDBID")
    func singleExactHitAutoAccepts() async throws {
        let harness = try await makeHarness()
        defer { harness.sandbox.cleanup() }

        let item = try await insertMovie(harness: harness, filename: "Spider Man Homecoming (2017).mkv", title: "Spider Man Homecoming", year: 2017)
        harness.http.enqueuePath(
            "/3/search/movie",
            json: #"{"page":1,"results":[{"id":315635,"title":"Spider-Man: Homecoming","release_date":"2017-07-05","overview":"Peter Parker"}],"total_results":1,"total_pages":1}"#
        )

        let decisionWithID = try await harness.matcher.matchItem(item, writeTMDBID: true)
        guard case let .autoAccepted(candidate) = decisionWithID else {
            Issue.record("Expected autoAccepted, got \(decisionWithID)")
            return
        }
        #expect(candidate.tmdbID == 315635)

        let storedWithID = try await harness.inventoryRepo.fetchMediaItem(byID: try #require(item.id))
        #expect(storedWithID?.reviewStatus == .confirmed)
        #expect(storedWithID?.proposedPath?.contains("{tmdb-315635}") == true)

        // When writeTMDBID is false, {tmdb-id} is omitted from folder and filename.
        let decisionWithoutID = try await harness.matcher.matchItem(item, writeTMDBID: false)
        guard case .autoAccepted = decisionWithoutID else {
            Issue.record("Expected autoAccepted, got \(decisionWithoutID)")
            return
        }
        let storedWithoutID = try await harness.inventoryRepo.fetchMediaItem(byID: try #require(item.id))
        #expect(storedWithoutID?.reviewStatus == .confirmed)
        #expect(storedWithoutID?.proposedPath?.contains("{tmdb-") == false)
    }

    @Test("Two exact same-year hits stay needs-review instead of guessing")
    func twoSameYearHitsStayNeedsReview() async throws {
        let harness = try await makeHarness()
        defer { harness.sandbox.cleanup() }

        let item = try await insertMovie(harness: harness, filename: "Crash (2004).mkv", title: "Crash", year: 2004)
        harness.http.enqueuePath(
            "/3/search/movie",
            json: #"{"page":1,"results":[{"id":1640,"title":"Crash","release_date":"2004-05-06"},{"id":9999,"title":"Crash","release_date":"2004-11-12"}],"total_results":2,"total_pages":1}"#
        )

        let decision = try await harness.matcher.matchItem(item)
        guard case let .needsReview(candidates, _) = decision else {
            Issue.record("Expected needsReview, got \(decision)")
            return
        }
        #expect(candidates.count == 2)

        let stored = try await harness.inventoryRepo.fetchMediaItem(byID: try #require(item.id))
        #expect(stored?.reviewStatus == .needsReview)

        let matchRows = try await harness.inventoryRepo.fetchItemMatches(forMediaItemID: try #require(item.id))
        #expect(matchRows.count == 2)
        #expect(matchRows.allSatisfy { $0.matchStatus == MatchStatus.candidate.rawValue })
    }

    @Test("Missing year stays needs-review even when only one exact title hit is returned")
    func missingYearStaysNeedsReview() async throws {
        let harness = try await makeHarness()
        defer { harness.sandbox.cleanup() }

        let item = try await insertMovie(harness: harness, filename: "Inception.mkv", title: "Inception", year: nil, reviewStatus: .needsReview)
        harness.http.enqueuePath(
            "/3/search/movie",
            json: #"{"page":1,"results":[{"id":27205,"title":"Inception","release_date":"2010-07-16"}],"total_results":1,"total_pages":1}"#
        )

        let decision = try await harness.matcher.matchItem(item)
        guard case let .needsReview(candidates, reason) = decision else {
            Issue.record("Expected needsReview, got \(decision)")
            return
        }
        #expect(candidates.count == 1)
        #expect(reason.lowercased().contains("year"))

        let stored = try await harness.inventoryRepo.fetchMediaItem(byID: try #require(item.id))
        #expect(stored?.reviewStatus == .needsReview)
    }

    @Test("Pinned TMDB ID overrides parser across re-scans including episode_end even with missing API key")
    func pinnedMatchOverridesAcrossRescansWithoutAPIKey() async throws {
        let harness = try await makeHarness(apiKey: "initial-key")
        defer { harness.sandbox.cleanup() }

        let item = try await insertTVEpisode(
            harness: harness,
            filename: "Wrong.Show.S09E99.mkv",
            title: "Wrong Show",
            year: 2020,
            season: 9,
            epStart: 99,
            epEnd: 99
        )
        harness.http.enqueueRoute(
            matching: { $0.path == "/3/tv/4613" },
            steps: [.response(HTTPResponse(statusCode: 200, body: Data(#"{"id":4613,"name":"Band of Brothers","first_air_date":"2001-09-09"}"#.utf8)))]
        )
        harness.http.enqueueRoute(
            matching: { $0.path == "/3/tv/4613/season/1" },
            steps: [.response(HTTPResponse(statusCode: 200, body: Data(#"{"season_number":1,"episodes":[{"season_number":1,"episode_number":1,"name":"Currahee"},{"season_number":1,"episode_number":2,"name":"Day of Days"}]}"#.utf8)))]
        )

        let pin = try await harness.matcher.pinTMDBID(
            for: item,
            mediaType: .tv,
            tmdbID: 4613,
            seasonOverride: 1,
            episodeRangeOverride: 1...2,
            writeTMDBID: true
        )
        #expect(pin.episodeNumber == 1)
        #expect(pin.episodeEnd == 2)
        #expect(pin.episodeTitle == "Currahee & Day of Days")

        let storedPin = try await harness.pinnedStore.fetchPin(forMediaItemID: try #require(item.id))
        #expect(storedPin?.episodeEnd == 2)

        // Delete API key and reset HTTP counter; re-matching must still apply the pin with zero network traffic.
        try harness.secretStore.deleteSecret(for: .tmdbAPIv3Key)
        harness.http.resetCounts()

        let rescanDecision = try await harness.matcher.matchItem(item, writeTMDBID: true)
        guard case let .pinned(reappliedPin) = rescanDecision else {
            Issue.record("Expected pinned decision, got \(rescanDecision)")
            return
        }
        #expect(harness.http.requestCount == 0)
        #expect(reappliedPin.tmdbID == 4613)
        #expect(reappliedPin.episodeEnd == 2)

        let storedItem = try await harness.inventoryRepo.fetchMediaItem(byID: try #require(item.id))
        #expect(storedItem?.reviewStatus == .confirmed)
        #expect(storedItem?.proposedPath == "Band of Brothers (2001) {tmdb-4613}/Season 01/Band of Brothers (2001) - s01e01-e02.mkv")
        #expect(reappliedPin.episodeTitle == "Currahee & Day of Days")
    }

    @Test("Missing API key degrades cleanly without any network traffic")
    func missingAPIKeyNoNetworkTraffic() async throws {
        let harness = try await makeHarness(apiKey: nil)
        defer { harness.sandbox.cleanup() }

        let item = try await insertMovie(harness: harness, filename: "Avatar (2009).mkv", title: "Avatar", year: 2009)
        let decision = try await harness.matcher.matchItem(item)

        #expect(decision == .missingAPIKey)
        #expect(harness.http.requestCount == 0)
    }

    @Test("Unaccepted TV match omits episode title and stays needs-review; accepted TV match emits canonical title, year, show-folder tmdb-id only, and episode title")
    func tvMatchAcceptedVsUnacceptedPaths() async throws {
        let harness = try await makeHarness()
        defer { harness.sandbox.cleanup() }

        // 1. Unaccepted TV match (two identical candidates).
        let unaccepted = try await insertTVEpisode(
            harness: harness,
            filename: "The.Office.2005.S01E01.mkv",
            title: "The Office",
            year: 2005,
            season: 1,
            epStart: 1
        )
        harness.http.enqueueRoute(
            matching: { $0.path == "/3/search/tv" && ($0.query?.contains("Office") == true) },
            steps: [.response(HTTPResponse(
                statusCode: 200,
                body: Data(#"{"page":1,"results":[{"id":2316,"name":"The Office","first_air_date":"2005-03-24"},{"id":9999,"name":"The Office","first_air_date":"2005-06-01"}],"total_results":2,"total_pages":1}"#.utf8)
            ))]
        )

        let unacceptedDecision = try await harness.matcher.matchItem(unaccepted, writeTMDBID: true)
        guard case .needsReview = unacceptedDecision else {
            Issue.record("Expected needsReview, got \(unacceptedDecision)")
            return
        }
        let storedUnaccepted = try await harness.inventoryRepo.fetchMediaItem(byID: try #require(unaccepted.id))
        #expect(storedUnaccepted?.reviewStatus == .needsReview)
        #expect(storedUnaccepted?.proposedPath == "The Office (2005)/Season 01/The Office (2005) - s01e01.mkv")
        #expect(storedUnaccepted?.proposedPath?.contains("{tmdb-") == false)

        // 2. Accepted TV match (single exact show hit + season episode title lookup).
        let accepted = try await insertTVEpisode(
            harness: harness,
            filename: "breaking.bad.2008.S01E01.mkv",
            title: "breaking bad",
            year: 2008,
            season: 1,
            epStart: 1
        )
        harness.http.enqueueRoute(
            matching: { $0.path == "/3/search/tv" && ($0.query?.contains("breaking") == true) },
            steps: [.response(HTTPResponse(
                statusCode: 200,
                body: Data(#"{"page":1,"results":[{"id":1396,"name":"Breaking Bad","first_air_date":"2008-01-20"}],"total_results":1,"total_pages":1}"#.utf8)
            ))]
        )
        harness.http.enqueuePath(
            "/3/tv/1396/season/1",
            json: #"{"season_number":1,"episodes":[{"season_number":1,"episode_number":1,"name":"Pilot"}]}"#
        )

        let acceptedDecision = try await harness.matcher.matchItem(accepted, writeTMDBID: true)
        guard case let .autoAccepted(candidate) = acceptedDecision else {
            Issue.record("Expected autoAccepted, got \(acceptedDecision)")
            return
        }
        #expect(candidate.episodeTitle == "Pilot")

        let storedAccepted = try await harness.inventoryRepo.fetchMediaItem(byID: try #require(accepted.id))
        #expect(storedAccepted?.reviewStatus == .confirmed)
        let expectedPath = "Breaking Bad (2008) {tmdb-1396}/Season 01/Breaking Bad (2008) - s01e01 - Pilot.mkv"
        #expect(storedAccepted?.proposedPath == expectedPath)
        // Verify {tmdb-1396} appears ONLY once (on the show folder, not on Season or episode filename).
        #expect(expectedPath.components(separatedBy: "{tmdb-1396}").count - 1 == 1)
    }
}
