import Foundation

public enum TMDBMediaType: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case movie = "movie"
    case tv = "tv"
}

public enum MatchStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case autoAccepted = "auto_accepted"
    case candidate = "candidate"
    case accepted = "accepted"
    case rejected = "rejected"
    case pinned = "pinned"
}

// MARK: - TMDB v3 API DTOs

public struct TMDBSearchResponse<Item: Decodable & Sendable>: Sendable, Decodable {
    public let page: Int
    public let results: [Item]
    public let totalResults: Int
    public let totalPages: Int

    enum CodingKeys: String, CodingKey {
        case page
        case results
        case totalResults = "total_results"
        case totalPages = "total_pages"
    }

    public init(page: Int = 1, results: [Item], totalResults: Int? = nil, totalPages: Int = 1) {
        self.page = page
        self.results = results
        self.totalResults = totalResults ?? results.count
        self.totalPages = totalPages
    }
}

public struct TMDBMovieSummary: Sendable, Codable, Equatable, Hashable {
    public let id: Int
    public let title: String
    public let originalTitle: String?
    public let releaseDate: String?
    public let overview: String?
    public let posterPath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case originalTitle = "original_title"
        case releaseDate = "release_date"
        case overview
        case posterPath = "poster_path"
    }

    public var releaseYear: Int? {
        TMDBDateParsing.year(from: releaseDate)
    }

    public init(
        id: Int,
        title: String,
        originalTitle: String? = nil,
        releaseDate: String? = nil,
        overview: String? = nil,
        posterPath: String? = nil
    ) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.releaseDate = releaseDate
        self.overview = overview
        self.posterPath = posterPath
    }
}

public struct TMDBTVSummary: Sendable, Codable, Equatable, Hashable {
    public let id: Int
    public let name: String
    public let originalName: String?
    public let firstAirDate: String?
    public let overview: String?
    public let posterPath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case originalName = "original_name"
        case firstAirDate = "first_air_date"
        case overview
        case posterPath = "poster_path"
    }

    public var firstAirYear: Int? {
        TMDBDateParsing.year(from: firstAirDate)
    }

    public init(
        id: Int,
        name: String,
        originalName: String? = nil,
        firstAirDate: String? = nil,
        overview: String? = nil,
        posterPath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.originalName = originalName
        self.firstAirDate = firstAirDate
        self.overview = overview
        self.posterPath = posterPath
    }
}

public struct TMDBMovieDetails: Sendable, Codable, Equatable, Hashable {
    public let id: Int
    public let title: String
    public let originalTitle: String?
    public let releaseDate: String?
    public let overview: String?
    public let posterPath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case originalTitle = "original_title"
        case releaseDate = "release_date"
        case overview
        case posterPath = "poster_path"
    }

    public var releaseYear: Int? {
        TMDBDateParsing.year(from: releaseDate)
    }

    public init(
        id: Int,
        title: String,
        originalTitle: String? = nil,
        releaseDate: String? = nil,
        overview: String? = nil,
        posterPath: String? = nil
    ) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.releaseDate = releaseDate
        self.overview = overview
        self.posterPath = posterPath
    }
}

public struct TMDBSeasonSummary: Sendable, Codable, Equatable, Hashable {
    public let seasonNumber: Int
    public let name: String?
    public let episodeCount: Int?
    public let airDate: String?

    enum CodingKeys: String, CodingKey {
        case seasonNumber = "season_number"
        case name
        case episodeCount = "episode_count"
        case airDate = "air_date"
    }

    public init(seasonNumber: Int, name: String? = nil, episodeCount: Int? = nil, airDate: String? = nil) {
        self.seasonNumber = seasonNumber
        self.name = name
        self.episodeCount = episodeCount
        self.airDate = airDate
    }
}

public struct TMDBTVDetails: Sendable, Codable, Equatable, Hashable {
    public let id: Int
    public let name: String
    public let originalName: String?
    public let firstAirDate: String?
    public let overview: String?
    public let posterPath: String?
    public let seasons: [TMDBSeasonSummary]?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case originalName = "original_name"
        case firstAirDate = "first_air_date"
        case overview
        case posterPath = "poster_path"
        case seasons
    }

    public var firstAirYear: Int? {
        TMDBDateParsing.year(from: firstAirDate)
    }

    public init(
        id: Int,
        name: String,
        originalName: String? = nil,
        firstAirDate: String? = nil,
        overview: String? = nil,
        posterPath: String? = nil,
        seasons: [TMDBSeasonSummary]? = nil
    ) {
        self.id = id
        self.name = name
        self.originalName = originalName
        self.firstAirDate = firstAirDate
        self.overview = overview
        self.posterPath = posterPath
        self.seasons = seasons
    }
}

public struct TMDBEpisodeSummary: Sendable, Codable, Equatable, Hashable {
    public let id: Int?
    public let seasonNumber: Int
    public let episodeNumber: Int
    public let name: String
    public let airDate: String?
    public let overview: String?

    enum CodingKeys: String, CodingKey {
        case id
        case seasonNumber = "season_number"
        case episodeNumber = "episode_number"
        case name
        case airDate = "air_date"
        case overview
    }

    public init(
        id: Int? = nil,
        seasonNumber: Int,
        episodeNumber: Int,
        name: String,
        airDate: String? = nil,
        overview: String? = nil
    ) {
        self.id = id
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.name = name
        self.airDate = airDate
        self.overview = overview
    }
}

public struct TMDBSeasonDetails: Sendable, Codable, Equatable, Hashable {
    public let id: Int?
    public let seasonNumber: Int
    public let name: String?
    public let episodes: [TMDBEpisodeSummary]

    enum CodingKeys: String, CodingKey {
        case id
        case seasonNumber = "season_number"
        case name
        case episodes
    }

    public init(
        id: Int? = nil,
        seasonNumber: Int,
        name: String? = nil,
        episodes: [TMDBEpisodeSummary]
    ) {
        self.id = id
        self.seasonNumber = seasonNumber
        self.name = name
        self.episodes = episodes
    }
}

public enum TMDBDateParsing {
    public static func year(from dateString: String?) -> Int? {
        guard let dateString, dateString.count >= 4 else { return nil }
        let prefix = dateString.prefix(4)
        guard prefix.allSatisfy({ $0.isASCII && $0.isNumber }),
              let year = Int(prefix),
              year >= 1888 else {
            return nil
        }
        return year
    }
}

// MARK: - Domain Models

public struct MatchCandidate: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: String { "\(mediaType.rawValue)-\(tmdbID)" }
    public let mediaType: TMDBMediaType
    public let tmdbID: Int
    public let title: String
    public let year: Int?
    public let overview: String?
    public let posterPath: String?
    public let confidence: Double
    public let seasonNumber: Int?
    public let episodeNumber: Int?
    public let episodeEnd: Int?
    public let episodeTitle: String?

    public var thumbnailURL: URL? {
        validatedImageURL(size: "w185")
    }

    public var posterURL: URL? {
        validatedImageURL(size: "w780")
    }

    private func validatedImageURL(size: String) -> URL? {
        guard let posterPath,
              posterPath.hasPrefix("/"),
              !posterPath.hasPrefix("//"),
              !posterPath.contains(".."),
              !posterPath.contains("://"),
              !posterPath.contains("\\"),
              !posterPath.contains("?"),
              !posterPath.contains("#"),
              !posterPath.unicodeScalars.contains(where: { $0.properties.isWhitespace }),
              let url = URL(string: "https://image.tmdb.org/t/p/\(size)\(posterPath)"),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "image.tmdb.org" else {
            return nil
        }
        return url
    }

    public init(
        mediaType: TMDBMediaType,
        tmdbID: Int,
        title: String,
        year: Int? = nil,
        overview: String? = nil,
        posterPath: String? = nil,
        confidence: Double = 0.0,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        episodeEnd: Int? = nil,
        episodeTitle: String? = nil
    ) {
        self.mediaType = mediaType
        self.tmdbID = tmdbID
        self.title = title
        self.year = year
        self.overview = overview
        self.posterPath = posterPath
        self.confidence = confidence
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.episodeEnd = episodeEnd
        self.episodeTitle = episodeTitle
    }
}

public struct PinnedMatch: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var mediaItemID: Int64
    public var tmdbMediaType: TMDBMediaType
    public var tmdbID: Int
    public var canonicalTitle: String
    public var releaseYear: Int?
    public var seasonNumber: Int?
    public var episodeNumber: Int?
    public var episodeEnd: Int?
    public var episodeTitle: String?
    public var posterPath: String?
    public var pinnedAt: Date
    public var updatedAt: Date

    public init(
        id: Int64? = nil,
        mediaItemID: Int64,
        tmdbMediaType: TMDBMediaType,
        tmdbID: Int,
        canonicalTitle: String,
        releaseYear: Int? = nil,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        episodeEnd: Int? = nil,
        episodeTitle: String? = nil,
        posterPath: String? = nil,
        pinnedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.mediaItemID = mediaItemID
        self.tmdbMediaType = tmdbMediaType
        self.tmdbID = tmdbID
        self.canonicalTitle = canonicalTitle
        self.releaseYear = releaseYear
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.episodeEnd = episodeEnd
        self.episodeTitle = episodeTitle
        self.posterPath = posterPath
        self.pinnedAt = pinnedAt
        self.updatedAt = updatedAt
    }
}

public enum MatchDecision: Sendable, Equatable {
    case autoAccepted(MatchCandidate)
    case pinned(PinnedMatch)
    case needsReview(candidates: [MatchCandidate], reason: String)
    case missingAPIKey
    case skipped(reason: String)
    case failed(message: String)
}
