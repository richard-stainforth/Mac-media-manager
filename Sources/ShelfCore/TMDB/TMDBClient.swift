import Foundation

public struct TMDBClient: Sendable {
    private static let apiAllowedHosts: Set<String> = ["api.themoviedb.org"]
    private static let baseHost = "api.themoviedb.org"
    private static let basePathPrefix = "/3"

    private let httpClient: HTTPClientProtocol
    private let secretStore: SecretStoring
    private let cache: TMDBCache?
    private let rateLimiter: TMDBRateLimiter
    private let now: @Sendable () -> Date

    public init(
        httpClient: HTTPClientProtocol = RestrictedHTTPClient(),
        secretStore: SecretStoring,
        cache: TMDBCache? = nil,
        rateLimiter: TMDBRateLimiter = TMDBRateLimiter(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.httpClient = httpClient
        self.secretStore = secretStore
        self.cache = cache
        self.rateLimiter = rateLimiter
        self.now = now
    }

    public func hasAPIKey() -> Bool {
        guard let raw = try? secretStore.readSecret(for: .tmdbAPIv3Key) else {
            return false
        }
        return !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func searchMovies(query: String, year: Int? = nil) async throws -> [TMDBMovieSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var items: [URLQueryItem] = [URLQueryItem(name: "query", value: trimmed)]
        if let year, (1888...9999).contains(year) {
            items.append(URLQueryItem(name: "year", value: String(year)))
        }

        let response: TMDBSearchResponse<TMDBMovieSummary> = try await fetchJSON(
            endpointPath: "\(Self.basePathPrefix)/search/movie",
            queryItems: items,
            ttl: TMDBCache.searchAndDetailsTTL
        )
        return response.results
    }

    public func searchTV(query: String, year: Int? = nil) async throws -> [TMDBTVSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var items: [URLQueryItem] = [URLQueryItem(name: "query", value: trimmed)]
        if let year, (1888...9999).contains(year) {
            items.append(URLQueryItem(name: "first_air_date_year", value: String(year)))
        }

        let response: TMDBSearchResponse<TMDBTVSummary> = try await fetchJSON(
            endpointPath: "\(Self.basePathPrefix)/search/tv",
            queryItems: items,
            ttl: TMDBCache.searchAndDetailsTTL
        )
        return response.results
    }

    public func movieDetails(id: Int) async throws -> TMDBMovieDetails {
        try await fetchJSON(
            endpointPath: "\(Self.basePathPrefix)/movie/\(id)",
            queryItems: [],
            ttl: TMDBCache.searchAndDetailsTTL
        )
    }

    public func tvDetails(id: Int) async throws -> TMDBTVDetails {
        try await fetchJSON(
            endpointPath: "\(Self.basePathPrefix)/tv/\(id)",
            queryItems: [],
            ttl: TMDBCache.searchAndDetailsTTL
        )
    }

    public func tvSeasonDetails(seriesID: Int, seasonNumber: Int) async throws -> TMDBSeasonDetails {
        try await fetchJSON(
            endpointPath: "\(Self.basePathPrefix)/tv/\(seriesID)/season/\(seasonNumber)",
            queryItems: [],
            ttl: TMDBCache.tvSeasonTTL
        )
    }

    private func requireAPIKey() throws -> String {
        let raw: String?
        do {
            raw = try secretStore.readSecret(for: .tmdbAPIv3Key)
        } catch {
            throw NetworkPolicyError.transportError("Failed to read TMDB API key from secret store.")
        }

        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            throw NetworkPolicyError.missingAPIKey
        }
        return trimmed
    }

    private func buildURL(endpointPath: String, queryItems: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.baseHost
        components.path = endpointPath
        components.queryItems = queryItems.isEmpty ? nil : queryItems

        guard let url = components.url else {
            throw NetworkPolicyError.disallowedHost
        }
        try NetworkPolicy.validate(url, allowedHosts: Self.apiAllowedHosts)
        return url
    }

    private func fetchJSON<T: Decodable & Sendable>(
        endpointPath: String,
        queryItems: [URLQueryItem],
        ttl: TimeInterval
    ) async throws -> T {
        let apiKey = try requireAPIKey()

        let cacheKeyURL = try buildURL(endpointPath: endpointPath, queryItems: queryItems)
        let cacheKey = TMDBCache.sanitisedCacheKey(for: cacheKeyURL)

        if let cache, let cached = try await cache.get(cacheKey: cacheKey), cached.statusCode == 200 {
            return try decodePayload(T.self, from: cached.body, secret: apiKey)
        }

        let requestURL = try buildURL(
            endpointPath: endpointPath,
            queryItems: queryItems + [URLQueryItem(name: "api_key", value: apiKey)]
        )

        let response: HTTPResponse = try await rateLimiter.execute {
            let result: HTTPResponse
            do {
                result = try await self.httpClient.get(
                    url: requestURL,
                    allowedHosts: Self.apiAllowedHosts,
                    redactSecret: apiKey
                )
            } catch {
                throw NetworkPolicy.sanitiseError(error, secret: apiKey)
            }

            if result.statusCode == 200 {
                return result
            }

            let retryAfter = TMDBRateLimiter.parseRetryAfter(
                result.headerValue("Retry-After"),
                now: self.now()
            )
            throw NetworkPolicyError.httpStatus(result.statusCode, retryAfterSeconds: retryAfter)
        }

        let decoded = try decodePayload(T.self, from: response.body, secret: apiKey)

        if let cache {
            try await cache.put(cacheKey: cacheKey, endpoint: cacheKey, response: response, ttl: ttl)
        }

        return decoded
    }

    private func decodePayload<T: Decodable>(_ type: T.Type, from data: Data, secret: String) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let redacted = NetworkPolicy.redact(error.localizedDescription, secret: secret)
            throw NetworkPolicyError.invalidPayload(redacted)
        }
    }
}
