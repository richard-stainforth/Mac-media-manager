import Foundation

/// Classifies video files according to the strict precedence rules in `SPEC.md` §4.
public struct VideoClassifier: Sendable {
    public let minimumFeatureSizeBytes: Int64
    public let parser: ReleaseParser

    public init(
        minimumFeatureSizeBytes: Int64 = AppSettings.defaultMinimumFeatureSizeBytes,
        parser: ReleaseParser = ReleaseParser()
    ) {
        self.minimumFeatureSizeBytes = minimumFeatureSizeBytes
        self.parser = parser
    }

    public func classify(
        filename: String,
        parentDirectoryName: String? = nil,
        fileSize: Int64,
        probe: ProbeResult? = nil
    ) -> ClassificationResult {
        let (stem, _) = ReleaseTokenRules.splitFilename(filename, knownExtensions: ReleaseTokenRules.videoExtensions)
        var metadata = parser.parse(filename: filename, parentDirectoryName: parentDirectoryName)

        // 1. Sample (strict highest precedence, including files smaller than minimumFeatureSizeBytes).
        if ReleaseTokenRules.isSampleParentDirectory(parentDirectoryName)
            || ReleaseTokenRules.containsSampleToken(in: stem) {
            metadata.reviewReason = "Sample file excluded from library move."
            return ClassificationResult(classification: .sample, reviewStatus: .flagged, metadata: metadata)
        }

        // 2. Extra (inline tight-hyphen suffix or exact Plex extra subfolder).
        if metadata.extraType != nil {
            return ClassificationResult(classification: .extra, reviewStatus: .ready, metadata: metadata)
        }

        // 3. Ambiguous / anime absolute episode without a season token.
        let startsWithFansubBracket = stem.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[")
            && metadata.releaseGroup != nil
        if (metadata.absoluteEpisode != nil && metadata.season == nil)
            || (startsWithFansubBracket && metadata.season == nil && metadata.airDate == nil && metadata.year == nil) {
            metadata.season = nil
            metadata.needsReview = true
            metadata.reviewReason = metadata.reviewReason ?? "Absolute episode numbering has no season token."
            return ClassificationResult(classification: .unknown, reviewStatus: .needsReview, metadata: metadata)
        }

        // 4. TV episode (standard SxxExx, multi-episode, alternate 1x02, or daily YYYY-MM-DD).
        //    Small-fixture guard: structured episodes are never downgraded solely because of size or duration.
        if metadata.season != nil && metadata.episodeRange != nil {
            let status: ReviewStatus = metadata.needsReview ? .needsReview : .ready
            return ClassificationResult(classification: .tvEpisode, reviewStatus: status, metadata: metadata)
        }
        if metadata.airDate != nil {
            if metadata.season == nil {
                metadata.needsReview = true
                metadata.reviewReason = metadata.reviewReason ?? "Daily episode season number is unknown."
            }
            let status: ReviewStatus = metadata.needsReview ? .needsReview : .ready
            return ClassificationResult(classification: .tvEpisode, reviewStatus: status, metadata: metadata)
        }

        // 5. Camera / untitled / short clips when there are no year, episode, extra, edition, or TMDB markers.
        let hasStructuredMovieMarker = metadata.year != nil
            || metadata.existingTMDBID != nil
            || metadata.edition != nil
        let hasReleaseMetadata = metadata.parsedResolution != nil
            || metadata.source != nil
            || metadata.videoCodec != nil
            || metadata.audioCodec != nil
            || metadata.hdr != nil

        if !hasStructuredMovieMarker {
            let trimmedStem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
            let isCameraStem = ReleaseTokenRules.cameraStem.matches(trimmedStem)
            let isUntitledStem = ReleaseTokenRules.untitledStem.matches(trimmedStem)
            let isBelowSize = fileSize < minimumFeatureSizeBytes
            let isShortDuration = (probe?.durationSeconds).map { $0 < 60.0 } ?? false
            let titleHasLetters = metadata.displayTitle.map { ReleaseTokenRules.hasAsciiLetter.matches($0) } ?? false

            if isCameraStem {
                metadata.reviewReason = "Camera clip excluded from library move."
                return ClassificationResult(classification: .shortClip, reviewStatus: .flagged, metadata: metadata)
            }
            if isUntitledStem && (isBelowSize || isShortDuration) {
                metadata.reviewReason = "Untitled clip is shorter than a feature."
                return ClassificationResult(classification: .shortClip, reviewStatus: .flagged, metadata: metadata)
            }
            if !hasReleaseMetadata && isShortDuration {
                metadata.reviewReason = "Probed duration is under 60 seconds with no movie or episode markers."
                return ClassificationResult(classification: .shortClip, reviewStatus: .flagged, metadata: metadata)
            }
            if !titleHasLetters {
                if isBelowSize || isShortDuration {
                    metadata.reviewReason = "Unrecognisable short clip excluded from library move."
                    return ClassificationResult(classification: .shortClip, reviewStatus: .flagged, metadata: metadata)
                }
                metadata.needsReview = true
                metadata.reviewReason = "Unrecognisable filename."
                return ClassificationResult(classification: .unknown, reviewStatus: .needsReview, metadata: metadata)
            }
        }

        // 6. Movie (canonical, scene/dot/bracket, split-part, or yearless feature-like movie).
        if metadata.displayTitle != nil {
            if metadata.year != nil {
                let status: ReviewStatus = metadata.needsReview ? .needsReview : .ready
                return ClassificationResult(classification: .movie, reviewStatus: status, metadata: metadata)
            }
            metadata.needsReview = true
            metadata.reviewReason = metadata.reviewReason ?? "Release year is missing."
            return ClassificationResult(classification: .movie, reviewStatus: .needsReview, metadata: metadata)
        }

        metadata.needsReview = true
        metadata.reviewReason = metadata.reviewReason ?? "Unrecognisable filename."
        return ClassificationResult(classification: .unknown, reviewStatus: .needsReview, metadata: metadata)
    }
}
