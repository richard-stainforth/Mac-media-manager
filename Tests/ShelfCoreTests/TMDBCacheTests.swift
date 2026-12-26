import Foundation
import Testing
@testable import ShelfCore

@Suite("TMDB SQLite Cache Tests")
struct TMDBCacheTests {
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var currentDate: Date

        init(_ initialDate: Date) {
            self.currentDate = initialDate
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return currentDate
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            currentDate = currentDate.addingTimeInterval(seconds)
        }
    }

    private func makeFixture(in sandbox: TempSandbox) async throws -> (
        connection: SQLiteConnection,
        cache: TMDBCache,
        http: FakeHTTPClient,
        client: TMDBClient,
        clock: TestClock,
        secret: String
    ) {
        let connection = try SQLiteConnection(path: sandbox.path(for: "shelf.sqlite"))
        try await SchemaMigrations.migrate(connection)

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(baseDate)
        let secret = "super-secret-api-key-987654"
        let secretStore = InMemorySecretStore(initialValues: [.tmdbAPIv3Key: secret])
        let cache = TMDBCache(connection: connection, now: { clock.now() })
        let http = FakeHTTPClient()
        let rateLimiter = TMDBRateLimiter(maxTokens: 100, refillPerSecond: 100, now: { clock.now() }, sleep: { _ in })
        let client = TMDBClient(
            httpClient: http,
            secretStore: secretStore,
            cache: cache,
            rateLimiter: rateLimiter,
            now: { clock.now() }
        )
        return (connection, cache, http, client, clock, secret)
    }

    @Test("Caches TMDB response in SQLite, serves before TTL with 0 extra network calls, refreshes after TTL")
    func cacheHitAndExpirationRefresh() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-tmdb-cache")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let firstJSON = #"{"page":1,"results":[{"id":19995,"title":"Avatar","release_date":"2009-12-18"}],"total_results":1,"total_pages":1}"#
        let refreshedJSON = #"{"page":1,"results":[{"id":19995,"title":"Avatar (Updated)","release_date":"2009-12-18"}],"total_results":1,"total_pages":1}"#
        fixture.http.enqueueJSON(firstJSON)
        fixture.http.enqueueJSON(refreshedJSON)

        // 1. First call hits FakeHTTPClient and stores in tmdb_cache.
        let firstResults = try await fixture.client.searchMovies(query: "Avatar", year: 2009)
        #expect(firstResults.count == 1)
        #expect(firstResults[0].title == "Avatar")
        #expect(fixture.http.requestCount == 1)

        // 2. Second identical call before TTL returns cached payload with zero extra network traffic.
        fixture.clock.advance(by: TMDBCache.searchAndDetailsTTL - 10)
        let secondResults = try await fixture.client.searchMovies(query: "Avatar", year: 2009)
        #expect(secondResults.count == 1)
        #expect(secondResults[0].title == "Avatar")
        #expect(fixture.http.requestCount == 1)

        // 3. Advance to exact expiration (`expires_at <= now`) -> refreshes from network.
        fixture.clock.advance(by: 10)
        let thirdResults = try await fixture.client.searchMovies(query: "Avatar", year: 2009)
        #expect(thirdResults.count == 1)
        #expect(thirdResults[0].title == "Avatar (Updated)")
        #expect(fixture.http.requestCount == 2)

        // 4. Verify api_key and secret value are NEVER stored in tmdb_cache.
        let rows = try await fixture.connection.query("SELECT cache_key, endpoint, response_body FROM tmdb_cache;")
        #expect(rows.count == 1)
        for row in rows {
            let cacheKey = row.string("cache_key") ?? ""
            let endpoint = row.string("endpoint") ?? ""
            let bodyText = row.data("response_body").flatMap { String(data: $0, encoding: .utf8) } ?? ""
            #expect(!cacheKey.contains("api_key"))
            #expect(!cacheKey.contains(fixture.secret))
            #expect(!endpoint.contains("api_key"))
            #expect(!endpoint.contains(fixture.secret))
            #expect(!bodyText.contains("api_key"))
            #expect(!bodyText.contains(fixture.secret))
        }
    }

    @Test("Isolates cache entries across distinct queries and purges expired entries cleanly")
    func queryIsolationAndPurgeExpired() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-tmdb-cache-iso")
        defer { sandbox.cleanup() }

        let fixture = try await makeFixture(in: sandbox)
        let matrixJSON = #"{"page":1,"results":[{"id":603,"title":"The Matrix","release_date":"1999-03-31"}],"total_results":1,"total_pages":1}"#
        let duneJSON = #"{"page":1,"results":[{"id":438631,"title":"Dune","release_date":"2021-09-15"}],"total_results":1,"total_pages":1}"#
        fixture.http.enqueueJSON(matrixJSON)
        fixture.http.enqueueJSON(duneJSON)

        let matrix = try await fixture.client.searchMovies(query: "The Matrix", year: 1999)
        let dune = try await fixture.client.searchMovies(query: "Dune", year: 2021)
        #expect(matrix.first?.id == 603)
        #expect(dune.first?.id == 438631)
        #expect(fixture.http.requestCount == 2)

        // Advance past TTL and purge expired entries.
        fixture.clock.advance(by: TMDBCache.searchAndDetailsTTL + 1)
        try await fixture.cache.purgeExpired()

        let remaining = try await fixture.connection.query("SELECT COUNT(*) AS count FROM tmdb_cache;")
        #expect(remaining.first?.int("count") == 0)
    }

    @Test("sanitisedCacheKey strips api_key and orders remaining query parameters deterministically")
    func sanitisedCacheKeyStripsAPIKey() throws {
        let urlA = try #require(URL(string: "https://api.themoviedb.org/3/search/movie?year=2009&api_key=SECRET1&query=Avatar"))
        let urlB = try #require(URL(string: "https://api.themoviedb.org/3/search/movie?query=Avatar&api_key=SECRET2&year=2009"))

        let keyA = TMDBCache.sanitisedCacheKey(for: urlA)
        let keyB = TMDBCache.sanitisedCacheKey(for: urlB)

        #expect(keyA == keyB)
        #expect(!keyA.contains("api_key"))
        #expect(!keyA.contains("SECRET1"))
        #expect(!keyA.contains("SECRET2"))
    }
}
