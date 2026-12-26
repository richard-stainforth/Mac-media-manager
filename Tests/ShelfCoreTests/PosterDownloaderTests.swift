import Foundation
import Testing
@testable import ShelfCore

@Suite("Poster Downloader Tests")
struct PosterDownloaderTests {
    private func makeFixture(in sandbox: TempSandbox) async throws -> (
        connection: SQLiteConnection,
        journal: OperationJournal,
        activityRepo: ActivityRepository,
        moviesRoot: LibraryRoot,
        tvRoot: LibraryRoot,
        http: FakeHTTPClient,
        downloader: PosterDownloader
    ) {
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)
        let rootRepo = LibraryRootRepository(connection: connection)
        let journal = OperationJournal(connection: connection)
        let activityRepo = ActivityRepository(connection: connection)

        let moviesPath = try sandbox.createDirectory("Movies").path
        let tvPath = try sandbox.createDirectory("TV").path
        let moviesRoot = try await rootRepo.upsert(LibraryRoot(role: .moviesDestination, displayName: "Movies", path: moviesPath))
        let tvRoot = try await rootRepo.upsert(LibraryRoot(role: .tvShowsDestination, displayName: "TV", path: tvPath))

        let http = FakeHTTPClient()
        let downloader = PosterDownloader(
            httpClient: http,
            journal: journal,
            activityRepository: activityRepo
        )
        return (connection, journal, activityRepo, moviesRoot, tvRoot, http, downloader)
    }

    private func makeMovieItem(rootID: Int64, proposedPath: String, reviewStatus: ReviewStatus) -> MediaItem {
        MediaItem(
            rootID: rootID,
            absolutePath: "/virtual/\(proposedPath)",
            relativePath: proposedPath,
            filename: URL(fileURLWithPath: proposedPath).lastPathComponent,
            fileExtension: "mkv",
            category: .video,
            classification: .movie,
            reviewStatus: reviewStatus,
            fileSize: 1000,
            mtimeNs: 1000,
            proposedPath: proposedPath
        )
    }

    @Test("Default-off setting issues zero network requests and writes zero files")
    func disabledByDefaultNoNetworkOrWrites() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-poster-off")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let movie = makeMovieItem(
            rootID: try #require(fixture.moviesRoot.id),
            proposedPath: "Avatar (2009) {tmdb-19995}/Avatar (2009) {tmdb-19995}.mkv",
            reviewStatus: .confirmed
        )

        let report = try await fixture.downloader.downloadPosters(
            targets: [(item: movie, posterPath: "/avatar.jpg", destinationRoot: fixture.moviesRoot)],
            downloadPostersEnabled: AppSettings().downloadPosters
        )

        #expect(AppSettings().downloadPosters == false)
        #expect(report.skippedDisabled == true)
        #expect(report.downloadedPaths.isEmpty)
        #expect(fixture.http.requestCount == 0)
        #expect(!FileManager.default.fileExists(atPath: sandbox.path(for: "Movies/Avatar (2009) {tmdb-19995}/poster.jpg")))
    }

    @Test("Downloads valid JPEG to confirmed movie and TV show folders (never Season subfolder)")
    func downloadsToConfirmedFolders() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-poster-ok")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        fixture.http.setDefaultHandler { _ in
            .response(HTTPResponse(statusCode: 200, body: FakeHTTPClient.validJPEGData))
        }

        let movie = makeMovieItem(
            rootID: try #require(fixture.moviesRoot.id),
            proposedPath: "Avatar (2009) {tmdb-19995}/Avatar (2009) {tmdb-19995}.mkv",
            reviewStatus: .confirmed
        )
        let episode = MediaItem(
            rootID: try #require(fixture.tvRoot.id),
            absolutePath: "/virtual/bb.mkv",
            relativePath: "bb.mkv",
            filename: "bb.mkv",
            fileExtension: "mkv",
            category: .video,
            classification: .tvEpisode,
            reviewStatus: .confirmed,
            fileSize: 1000,
            mtimeNs: 1000,
            proposedPath: "Breaking Bad (2008) {tmdb-1396}/Season 01/Breaking Bad (2008) - s01e01 - Pilot.mkv"
        )

        let report = try await fixture.downloader.downloadPosters(
            targets: [
                (item: movie, posterPath: "/avatar.jpg", destinationRoot: fixture.moviesRoot),
                (item: episode, posterPath: "/bb.jpg", destinationRoot: fixture.tvRoot)
            ],
            downloadPostersEnabled: true
        )

        let moviePosterPath = sandbox.path(for: "Movies/Avatar (2009) {tmdb-19995}/poster.jpg")
        let showPosterPath = sandbox.path(for: "TV/Breaking Bad (2008) {tmdb-1396}/poster.jpg")
        let seasonPosterPath = sandbox.path(for: "TV/Breaking Bad (2008) {tmdb-1396}/Season 01/poster.jpg")

        #expect(report.downloadedPaths.count == 2)
        #expect(report.errors.isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: moviePosterPath)) == FakeHTTPClient.validJPEGData)
        #expect(try Data(contentsOf: URL(fileURLWithPath: showPosterPath)) == FakeHTTPClient.validJPEGData)
        #expect(!FileManager.default.fileExists(atPath: seasonPosterPath))
    }

    @Test("Strictly preserves pre-existing poster.jpg byte-for-byte without overwriting")
    func skipsExistingPosterUntouched() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-poster-exists")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let originalBytes = Data([0xFF, 0xD8, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF, 0xD9])
        let posterURL = try sandbox.writeFile("Movies/Dune (2021) {tmdb-438631}/poster.jpg", contents: originalBytes)

        let movie = makeMovieItem(
            rootID: try #require(fixture.moviesRoot.id),
            proposedPath: "Dune (2021) {tmdb-438631}/Dune (2021) {tmdb-438631}.mkv",
            reviewStatus: .confirmed
        )

        let report = try await fixture.downloader.downloadPosters(
            targets: [(item: movie, posterPath: "/dune.jpg", destinationRoot: fixture.moviesRoot)],
            downloadPostersEnabled: true
        )

        #expect(report.downloadedPaths.isEmpty)
        #expect(report.skippedExistingPaths == [posterURL.path])
        #expect(fixture.http.requestCount == 0)
        #expect(try Data(contentsOf: posterURL) == originalBytes)
    }

    @Test("Skips unconfirmed and needs-review items without issuing network requests")
    func skipsUnconfirmedItems() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-poster-unconfirmed")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let movie = makeMovieItem(
            rootID: try #require(fixture.moviesRoot.id),
            proposedPath: "Unknown (2022)/Unknown (2022).mkv",
            reviewStatus: .needsReview
        )

        let report = try await fixture.downloader.downloadPosters(
            targets: [(item: movie, posterPath: "/unknown.jpg", destinationRoot: fixture.moviesRoot)],
            downloadPostersEnabled: true
        )

        #expect(report.skippedUnconfirmedCount == 1)
        #expect(report.downloadedPaths.isEmpty)
        #expect(fixture.http.requestCount == 0)
    }

    @Test("Rejects non-image.tmdb.org URLs including api.themoviedb.org and third-party hosts")
    func rejectsNonImageHost() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-poster-host")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let folderPath = try sandbox.createDirectory("Movies/Test (2020)").path
        let rejectedURLs = [
            "https://api.themoviedb.org/t/p/w780/poster.jpg",
            "https://evil.example.com/poster.jpg",
            "http://image.tmdb.org/t/p/w780/poster.jpg"
        ]

        for raw in rejectedURLs {
            let url = try #require(URL(string: raw))
            await #expect(throws: NetworkPolicyError.disallowedHost) {
                _ = try await fixture.downloader.downloadPoster(
                    from: url,
                    intoTitleFolder: folderPath,
                    destinationRootPath: fixture.moviesRoot.path,
                    isConfirmed: true,
                    downloadPostersEnabled: true
                )
            }
        }
        #expect(fixture.http.requestCount == 0)
    }

    @Test("Records poster_download in journal and Undo leaves poster.jpg on disk marked skippedDownload")
    func journalsPosterDownloadAndUndoSkipsDeletion() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-poster-undo")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        fixture.http.enqueue([.response(HTTPResponse(statusCode: 200, body: FakeHTTPClient.validJPEGData))])

        let movie = makeMovieItem(
            rootID: try #require(fixture.moviesRoot.id),
            proposedPath: "Arrival (2016) {tmdb-329865}/Arrival (2016) {tmdb-329865}.mkv",
            reviewStatus: .confirmed
        )

        let report = try await fixture.downloader.downloadPosters(
            targets: [(item: movie, posterPath: "/arrival.jpg", destinationRoot: fixture.moviesRoot)],
            downloadPostersEnabled: true
        )
        let posterPath = try #require(report.downloadedPaths.first)
        #expect(FileManager.default.fileExists(atPath: posterPath))

        let latestBatch = try #require(await fixture.journal.fetchLatestUndoableBatch())
        #expect(latestBatch.batch.mode == .posterDownload)
        #expect(latestBatch.entries.count == 1)
        #expect(latestBatch.entries[0].opKind == .posterDownload)
        #expect(latestBatch.entries[0].toPath == posterPath)

        let undoService = UndoService(
            journal: fixture.journal,
            activityRepository: fixture.activityRepo
        )
        let undoReport = try await undoService.undoLastApply()
        #expect(undoReport.skippedCount == 1)
        #expect(undoReport.undoneCount == 0)
        #expect(undoReport.entryStatuses == [.skippedDownload])
        #expect(FileManager.default.fileExists(atPath: posterPath))

        let entriesAfter = try await fixture.journal.fetchEntries(forBatchID: try #require(latestBatch.batch.id))
        #expect(entriesAfter[0].undoStatus == .skippedDownload)

        let activities = try await fixture.activityRepo.fetchRecent(limit: 20)
        #expect(activities.contains { $0.category == .undo && $0.detail == posterPath })
    }
}
