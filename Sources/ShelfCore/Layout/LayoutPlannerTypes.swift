import Foundation

public struct MovieLayoutContext: Sendable, Equatable {
    public var title: String
    public var year: Int?
    public var fileExtension: String
    public var tmdbID: Int?
    public var edition: String?
    /// Number of distinct editions/cuts for this film across the library/plan.
    public var distinctEditionCount: Int
    /// Number of distinct versions/editions sharing this movie's folder.
    public var folderVersionCount: Int
    public var partIndex: Int?
    public var resolution: String?
    public var source: String?
    public var videoCodec: String?
    public var needsVersionSuffix: Bool
    public var disambiguateWithSourceOrCodec: Bool

    public init(
        title: String,
        year: Int? = nil,
        fileExtension: String,
        tmdbID: Int? = nil,
        edition: String? = nil,
        distinctEditionCount: Int = 1,
        folderVersionCount: Int = 1,
        partIndex: Int? = nil,
        resolution: String? = nil,
        source: String? = nil,
        videoCodec: String? = nil,
        needsVersionSuffix: Bool = false,
        disambiguateWithSourceOrCodec: Bool = false
    ) {
        self.title = title
        self.year = year
        self.fileExtension = fileExtension
        self.tmdbID = tmdbID
        self.edition = edition
        self.distinctEditionCount = distinctEditionCount
        self.folderVersionCount = folderVersionCount
        self.partIndex = partIndex
        self.resolution = resolution
        self.source = source
        self.videoCodec = videoCodec
        self.needsVersionSuffix = needsVersionSuffix
        self.disambiguateWithSourceOrCodec = disambiguateWithSourceOrCodec
    }
}

public struct ExtraLayoutContext: Sendable, Equatable {
    public var movieFolderPath: String
    public var extraTitle: String
    public var extraType: ExtraType
    public var fileExtension: String
    /// When > 1, extras live in exact Plex subfolders; otherwise inline tight-hyphen suffix.
    public var movieFolderVersionCount: Int

    public init(
        movieFolderPath: String,
        extraTitle: String,
        extraType: ExtraType,
        fileExtension: String,
        movieFolderVersionCount: Int = 1
    ) {
        self.movieFolderPath = movieFolderPath
        self.extraTitle = extraTitle
        self.extraType = extraType
        self.fileExtension = fileExtension
        self.movieFolderVersionCount = movieFolderVersionCount
    }
}

public struct TVEpisodeLayoutContext: Sendable, Equatable {
    public var showTitle: String
    public var showYear: Int?
    public var tmdbID: Int?
    public var season: Int?
    public var episodeRange: ClosedRange<Int>?
    public var airDate: String?
    /// Only populated after a TMDB episode match is accepted. Never pass unverified filename hints.
    public var confirmedEpisodeTitles: [String]?
    public var fileExtension: String
    public var resolution: String?
    public var source: String?
    public var videoCodec: String?
    public var needsVersionSuffix: Bool
    public var disambiguateWithSourceOrCodec: Bool
    /// Join unique confirmed multi-episode titles with " & " when true; omit when false (default).
    public var includeJoinedMultiEpisodeTitle: Bool

    public init(
        showTitle: String,
        showYear: Int? = nil,
        tmdbID: Int? = nil,
        season: Int? = nil,
        episodeRange: ClosedRange<Int>? = nil,
        airDate: String? = nil,
        confirmedEpisodeTitles: [String]? = nil,
        fileExtension: String,
        resolution: String? = nil,
        source: String? = nil,
        videoCodec: String? = nil,
        needsVersionSuffix: Bool = false,
        disambiguateWithSourceOrCodec: Bool = false,
        includeJoinedMultiEpisodeTitle: Bool = false
    ) {
        self.showTitle = showTitle
        self.showYear = showYear
        self.tmdbID = tmdbID
        self.season = season
        self.episodeRange = episodeRange
        self.airDate = airDate
        self.confirmedEpisodeTitles = confirmedEpisodeTitles
        self.fileExtension = fileExtension
        self.resolution = resolution
        self.source = source
        self.videoCodec = videoCodec
        self.needsVersionSuffix = needsVersionSuffix
        self.disambiguateWithSourceOrCodec = disambiguateWithSourceOrCodec
        self.includeJoinedMultiEpisodeTitle = includeJoinedMultiEpisodeTitle
    }
}

public struct LayoutPathResult: Sendable, Equatable {
    public var relativePath: String?
    public var folderRelativePath: String?
    public var needsReview: Bool
    public var reviewReason: String?

    public init(
        relativePath: String?,
        folderRelativePath: String? = nil,
        needsReview: Bool = false,
        reviewReason: String? = nil
    ) {
        self.relativePath = relativePath
        self.folderRelativePath = folderRelativePath
        self.needsReview = needsReview
        self.reviewReason = reviewReason
    }
}
