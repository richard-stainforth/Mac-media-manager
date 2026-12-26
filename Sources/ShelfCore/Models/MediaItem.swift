import Foundation

public enum HashStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case unhashed = "unhashed"
    case fastHashed = "fast_hashed"
    case fullHashed = "full_hashed"
    case error = "error"
}

public struct ProbeResult: Sendable, Codable, Equatable, Hashable {
    public var durationSeconds: Double?
    public var width: Int?
    public var height: Int?
    public var resolutionTier: String?
    public var videoCodec: String?
    public var audioCodec: String?

    public init(
        durationSeconds: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        resolutionTier: String? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil
    ) {
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.resolutionTier = resolutionTier
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
    }
}

public struct MediaItem: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var rootID: Int64
    public var absolutePath: String
    public var relativePath: String
    public var filename: String
    public var fileExtension: String
    public var category: FileCategory
    public var classification: VideoClassification?
    public var reviewStatus: ReviewStatus
    public var reviewReason: String?
    public var fileSize: Int64
    public var mtimeNs: Int64
    public var volumeID: String?
    public var fileIdentifier: String?
    public var durationSeconds: Double?
    public var width: Int?
    public var height: Int?
    public var resolutionTier: String?
    public var videoCodec: String?
    public var audioCodec: String?
    public var probeError: String?
    public var parsedTitle: String?
    public var parsedYear: Int?
    public var parsedSeason: Int?
    public var parsedEpisodeStart: Int?
    public var parsedEpisodeEnd: Int?
    public var parsedAbsoluteEp: Int?
    public var parsedAirDate: String?
    public var parsedEpTitleHint: String?
    public var parsedPartIndex: Int?
    public var parsedEdition: String?
    public var parsedTMDBID: Int?
    public var parsedExtraType: ExtraType?
    public var parsedExtraTitle: String?
    public var parsedResolution: String?
    public var parsedSource: String?
    public var parsedVideoCodec: String?
    public var parsedAudioCodec: String?
    public var parsedHDR: String?
    public var parsedReleaseGroup: String?
    public var parentItemID: Int64?
    public var proposedPath: String?
    public var fastHashSHA256: String?
    public var fullHashSHA256: String?
    public var hashStatus: HashStatus
    public var hashSourceSize: Int64?
    public var hashSourceMtimeNs: Int64?
    public var isPresent: Bool
    public var lastSeenAt: Date
    public var createdAt: Date
    public var updatedAt: Date
    /// Transient metadata tracking every overlapping root role covering this file.
    public var coveringRoles: Set<LibraryRootRole>

    public var effectiveResolution: String? {
        resolutionTier ?? parsedResolution
    }

    public var statusBadge: String {
        if category == .packed {
            return "packed — not renamed"
        }
        if category == .music || category == .audiobook || category == .photo {
            return "\(category.rawValue) — untouched"
        }
        if classification == .sample {
            return "sample"
        }
        return reviewStatus.uiLabel
    }

    public var parsedMetadata: ParsedReleaseMetadata {
        ParsedReleaseMetadata(
            displayTitle: parsedTitle,
            year: parsedYear,
            season: parsedSeason,
            episodeRange: parsedEpisodeStart.map { start in start...max(start, parsedEpisodeEnd ?? start) },
            absoluteEpisode: parsedAbsoluteEp,
            airDate: parsedAirDate,
            episodeTitleHint: parsedEpTitleHint,
            partIndex: parsedPartIndex,
            edition: parsedEdition,
            existingTMDBID: parsedTMDBID,
            extraType: parsedExtraType,
            extraTitle: parsedExtraTitle,
            parsedResolution: parsedResolution,
            source: parsedSource,
            videoCodec: parsedVideoCodec,
            audioCodec: parsedAudioCodec,
            hdr: parsedHDR,
            releaseGroup: parsedReleaseGroup,
            needsReview: reviewStatus == .needsReview,
            reviewReason: reviewReason
        )
    }

    public init(
        id: Int64? = nil,
        rootID: Int64,
        absolutePath: String,
        relativePath: String,
        filename: String,
        fileExtension: String,
        category: FileCategory,
        classification: VideoClassification? = nil,
        reviewStatus: ReviewStatus = .pending,
        reviewReason: String? = nil,
        fileSize: Int64,
        mtimeNs: Int64,
        volumeID: String? = nil,
        fileIdentifier: String? = nil,
        durationSeconds: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        resolutionTier: String? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        probeError: String? = nil,
        parsedTitle: String? = nil,
        parsedYear: Int? = nil,
        parsedSeason: Int? = nil,
        parsedEpisodeStart: Int? = nil,
        parsedEpisodeEnd: Int? = nil,
        parsedAbsoluteEp: Int? = nil,
        parsedAirDate: String? = nil,
        parsedEpTitleHint: String? = nil,
        parsedPartIndex: Int? = nil,
        parsedEdition: String? = nil,
        parsedTMDBID: Int? = nil,
        parsedExtraType: ExtraType? = nil,
        parsedExtraTitle: String? = nil,
        parsedResolution: String? = nil,
        parsedSource: String? = nil,
        parsedVideoCodec: String? = nil,
        parsedAudioCodec: String? = nil,
        parsedHDR: String? = nil,
        parsedReleaseGroup: String? = nil,
        parentItemID: Int64? = nil,
        proposedPath: String? = nil,
        fastHashSHA256: String? = nil,
        fullHashSHA256: String? = nil,
        hashStatus: HashStatus = .unhashed,
        hashSourceSize: Int64? = nil,
        hashSourceMtimeNs: Int64? = nil,
        isPresent: Bool = true,
        lastSeenAt: Date = Date(),
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        coveringRoles: Set<LibraryRootRole> = []
    ) {
        self.id = id
        self.rootID = rootID
        self.absolutePath = absolutePath
        self.relativePath = relativePath
        self.filename = filename
        self.fileExtension = fileExtension
        self.category = category
        self.classification = classification
        self.reviewStatus = reviewStatus
        self.reviewReason = reviewReason
        self.fileSize = fileSize
        self.mtimeNs = mtimeNs
        self.volumeID = volumeID
        self.fileIdentifier = fileIdentifier
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.resolutionTier = resolutionTier
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.probeError = probeError
        self.parsedTitle = parsedTitle
        self.parsedYear = parsedYear
        self.parsedSeason = parsedSeason
        self.parsedEpisodeStart = parsedEpisodeStart
        self.parsedEpisodeEnd = parsedEpisodeEnd
        self.parsedAbsoluteEp = parsedAbsoluteEp
        self.parsedAirDate = parsedAirDate
        self.parsedEpTitleHint = parsedEpTitleHint
        self.parsedPartIndex = parsedPartIndex
        self.parsedEdition = parsedEdition
        self.parsedTMDBID = parsedTMDBID
        self.parsedExtraType = parsedExtraType
        self.parsedExtraTitle = parsedExtraTitle
        self.parsedResolution = parsedResolution
        self.parsedSource = parsedSource
        self.parsedVideoCodec = parsedVideoCodec
        self.parsedAudioCodec = parsedAudioCodec
        self.parsedHDR = parsedHDR
        self.parsedReleaseGroup = parsedReleaseGroup
        self.parentItemID = parentItemID
        self.proposedPath = proposedPath
        self.fastHashSHA256 = fastHashSHA256
        self.fullHashSHA256 = fullHashSHA256
        self.hashStatus = hashStatus
        self.hashSourceSize = hashSourceSize
        self.hashSourceMtimeNs = hashSourceMtimeNs
        self.isPresent = isPresent
        self.lastSeenAt = lastSeenAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.coveringRoles = coveringRoles
    }
}
