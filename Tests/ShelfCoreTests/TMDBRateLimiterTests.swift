import Foundation
import Testing
@testable import ShelfCore

@Suite("TMDB Rate Limiter Tests")
struct TMDBRateLimiterTests {
    private final class SleepRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var currentTime: Date
        private var _sleeps: [TimeInterval] = []

        init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.currentTime = start
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return currentTime
        }

        func sleep(_ seconds: TimeInterval) {
            lock.lock()
            _sleeps.append(seconds)
            currentTime = currentTime.addingTimeInterval(seconds)
            lock.unlock()
        }

        var sleeps: [TimeInterval] {
            lock.lock()
            defer { lock.unlock() }
            return _sleeps
        }
    }

    @Test("Token-bucket pacing consumes burst tokens immediately and sleeps deterministically thereafter")
    func tokenBucketPacing() async throws {
        let recorder = SleepRecorder()
        let limiter = TMDBRateLimiter(
            maxTokens: 2,
            refillPerSecond: 2.0,
            maxRetries: 2,
            now: { recorder.now() },
            sleep: { seconds in recorder.sleep(seconds) }
        )

        // First two tokens are immediately available.
        try await limiter.acquire()
        try await limiter.acquire()
        #expect(recorder.sleeps.isEmpty)

        // Third and fourth tokens each require 0.5s refill wait.
        try await limiter.acquire()
        try await limiter.acquire()
        #expect(recorder.sleeps.count == 2)
        #expect(abs(recorder.sleeps[0] - 0.5) < 0.0001)
        #expect(abs(recorder.sleeps[1] - 0.5) < 0.0001)
    }

    @Test("Concurrent requests are deterministically paced by the token bucket")
    func concurrentRequestsPaced() async throws {
        let recorder = SleepRecorder()
        let limiter = TMDBRateLimiter(
            maxTokens: 1,
            refillPerSecond: 4.0,
            now: { recorder.now() },
            sleep: { seconds in recorder.sleep(seconds) }
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await limiter.acquire()
                }
            }
            try await group.waitForAll()
        }

        #expect(recorder.sleeps.count == 3)
        let totalSlept = recorder.sleeps.reduce(0, +)
        #expect(abs(totalSlept - 0.75) < 0.0001)
    }

    @Test("HTTP 429 with numeric Retry-After header triggers backoff before retrying and succeeds")
    func retriesAfter429RetryAfterHeader() async throws {
        let recorder = SleepRecorder()
        let limiter = TMDBRateLimiter(
            maxTokens: 10,
            refillPerSecond: 10,
            maxRetries: 3,
            now: { recorder.now() },
            sleep: { seconds in recorder.sleep(seconds) }
        )
        let http = FakeHTTPClient()
        let okJSON = #"{"page":1,"results":[{"id":603,"title":"The Matrix","release_date":"1999-03-31"}],"total_results":1,"total_pages":1}"#
        http.enqueue([
            .response(HTTPResponse(statusCode: 429, headers: ["Retry-After": "3"], body: Data("{}".utf8))),
            .response(HTTPResponse(statusCode: 200, headers: [:], body: Data(okJSON.utf8)))
        ])

        let secretStore = InMemorySecretStore(initialValues: [.tmdbAPIv3Key: "test-key"])
        let client = TMDBClient(
            httpClient: http,
            secretStore: secretStore,
            cache: nil,
            rateLimiter: limiter,
            now: { recorder.now() }
        )

        let results = try await client.searchMovies(query: "The Matrix", year: 1999)
        #expect(results.count == 1)
        #expect(results[0].id == 603)
        #expect(http.requestCount == 2)
        #expect(recorder.sleeps.count == 1)
        #expect(abs(recorder.sleeps[0] - 3.0) < 0.0001)
    }

    @Test("Parses numeric and HTTP-date Retry-After headers safely")
    func parseRetryAfterFormats() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(TMDBRateLimiter.parseRetryAfter("5", now: now) == 5)
        #expect(TMDBRateLimiter.parseRetryAfter("  2.5  ", now: now) == 2.5)
        #expect(TMDBRateLimiter.parseRetryAfter("-4", now: now) == 0)
        #expect(TMDBRateLimiter.parseRetryAfter("", now: now) == nil)
        #expect(TMDBRateLimiter.parseRetryAfter("not-a-header", now: now) == nil)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let headerDate = formatter.string(from: now.addingTimeInterval(12))
        let parsed = TMDBRateLimiter.parseRetryAfter(headerDate, now: now)
        #expect(parsed != nil)
        #expect(abs((parsed ?? 0) - 12.0) < 1.0)
    }
}
