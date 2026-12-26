import Foundation

public struct ParsedReleaseMetadata: Sendable, Codable, Equatable, Hashable {
    public var displayTitle: String?
    public var year: Int?
    public var season: Int?
    public var episodeStart: Int?
    public var episodeEnd: Int?
    public var absoluteEpisode: Int?
    public var airDate: String?
    public var episodeTitleHint: String?
    public var partIndex: Int?
    public var edition: String?
    public var existingTMDBID: Int?
    public var extraType: ExtraType?
    public var extraTitle: String?
    public var parsedResolution: String?
    public var source: String?
    public var videoCodec: String?
    public var audioCodec: String?
    public var hdr: String?
    public var releaseGroup: String?
    public var needsReview: Bool
    public var reviewReason: String?

    public var episodeRange: ClosedRange<Int>? {
        get {
            guard let start = episodeStart else { return nil }
            let end = max(start, episodeEnd ?? start)
            return start...end
        }
        set {
            episodeStart = newValue?.lowerBound
            episodeEnd = newValue?.upperBound
        }
    }

    public init(
        displayTitle: String? = nil,
        year: Int? = nil,
        season: Int? = nil,
        episodeRange: ClosedRange<Int>? = nil,
        absoluteEpisode: Int? = nil,
        airDate: String? = nil,
        episodeTitleHint: String? = nil,
        partIndex: Int? = nil,
        edition: String? = nil,
        existingTMDBID: Int? = nil,
        extraType: ExtraType? = nil,
        extraTitle: String? = nil,
        parsedResolution: String? = nil,
        source: String? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        hdr: String? = nil,
        releaseGroup: String? = nil,
        needsReview: Bool = false,
        reviewReason: String? = nil
    ) {
        self.displayTitle = displayTitle
        self.year = year
        self.season = season
        self.episodeStart = episodeRange?.lowerBound
        self.episodeEnd = episodeRange?.upperBound
        self.absoluteEpisode = absoluteEpisode
        self.airDate = airDate
        self.episodeTitleHint = episodeTitleHint
        self.partIndex = partIndex
        self.edition = edition
        self.existingTMDBID = existingTMDBID
        self.extraType = extraType
        self.extraTitle = extraTitle
        self.parsedResolution = parsedResolution
        self.source = source
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.hdr = hdr
        self.releaseGroup = releaseGroup
        self.needsReview = needsReview
        self.reviewReason = reviewReason
    }
}

public struct ClassificationResult: Sendable, Equatable {
    public var classification: VideoClassification
    public var reviewStatus: ReviewStatus
    public var metadata: ParsedReleaseMetadata

    public init(
        classification: VideoClassification,
        reviewStatus: ReviewStatus,
        metadata: ParsedReleaseMetadata
    ) {
        self.classification = classification
        self.reviewStatus = reviewStatus
        self.metadata = metadata
    }
}
