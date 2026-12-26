import Foundation

public enum MetadataMatcherError: Error, Sendable, Equatable, CustomStringConvertible {
    case missingMediaItemID

    public var description: String {
        switch self {
        case .missingMediaItemID:
            return "Media item must be persisted with an ID before pinning a TMDB match."
        }
    }
}

public struct MetadataMatcher: Sendable {
    private static let maxStoredCandidates = 10

    private let client: TMDBClient
    private let pinnedStore: PinnedMatchStore
    private let inventoryRepository: MediaInventoryRepository
    private let activityRepository: ActivityRepository?

    public init(
        client: TMDBClient,
        pinnedStore: PinnedMatchStore,
        inventoryRepository: MediaInventoryRepository,
        activityRepository: ActivityRepository? = nil
    ) {
        self.client = client
        self.pinnedStore = pinnedStore
        self.inventoryRepository = inventoryRepository
        self.activityRepository = activityRepository
    }

    /// Conservative title normalisation preserving digits and subtitle words so sequels and remakes stay distinct.
    public static func normaliseTitle(_ title: String) -> String {
        let folded = title
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .replacingOccurrences(of: "&", with: " and ")

        var cleaned = String()
        cleaned.reserveCapacity(folded.count + 4)

        var lastWasSpace = true
        for scalar in folded.unicodeScalars {
            if scalar == " " || scalar.properties.isWhitespace {
                if !lastWasSpace {
                    cleaned.append(" ")
                    lastWasSpace = true
                }
            } else if isAlphanumericScalar(scalar) {
                cleaned.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else {
                // Convert punctuation (`:`, `-`, `_`, `.`, apostrophes, etc.) to a single separator space.
                if !lastWasSpace {
                    cleaned.append(" ")
                    lastWasSpace = true
                }
            }
        }

        if cleaned.hasSuffix(" ") {
            cleaned.removeLast()
        }
        return cleaned
    }

    public func matchItem(
        _ item: MediaItem,
        writeTMDBID: Bool = true,
        companions: [CompanionFile] = []
    ) async throws -> MatchDecision {
        try Task.checkCancellation()

        // Pinned matches take absolute precedence even when no API key is configured.
        if let itemID = item.id, let pin = try await pinnedStore.fetchPin(forMediaItemID: itemID) {
            let pathBuilder = PlexPathBuilder(writeTMDBID: writeTMDBID)
            let pathResult = proposedPath(for: item, pin: pin, pathBuilder: pathBuilder)
            let updatedStatus: ReviewStatus = pathResult.needsReview ? .needsReview : .confirmed
            let updatedReason: String? = pathResult.needsReview ? pathResult.reviewReason : nil
            let proposedPath = pathResult.relativePath ?? item.proposedPath

            try await persistPinnedRecord(itemID: itemID, pin: pin)
            try await inventoryRepository.updateMediaItemMatchState(
                id: itemID,
                reviewStatus: updatedStatus,
                reviewReason: updatedReason,
                proposedPath: proposedPath
            )
            try await updateCompanionProposedPaths(
                companions: companions,
                videoProposedPath: proposedPath,
                pathBuilder: pathBuilder
            )
            return .pinned(pin)
        }

        guard item.category == .video,
              let classification = item.classification,
              classification == .movie || classification == .tvEpisode else {
            return .skipped(reason: "Only movie and TV episode items are matched against TMDB.")
        }

        if !client.hasAPIKey() {
            return .missingAPIKey
        }

        guard let parsedTitle = item.parsedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parsedTitle.isEmpty else {
            let reason = "No parsed title available for TMDB lookup."
            if let itemID = item.id {
                try await inventoryRepository.updateMediaItemMatchState(
                    id: itemID,
                    reviewStatus: .needsReview,
                    reviewReason: reason,
                    proposedPath: item.proposedPath
                )
            }
            return .needsReview(candidates: [], reason: reason)
        }

        do {
            switch classification {
            case .movie:
                return try await matchMovie(
                    item: item,
                    parsedTitle: parsedTitle,
                    writeTMDBID: writeTMDBID,
                    companions: companions
                )
            case .tvEpisode:
                return try await matchTVEpisode(
                    item: item,
                    parsedTitle: parsedTitle,
                    writeTMDBID: writeTMDBID,
                    companions: companions
                )
            case .extra, .sample, .shortClip, .unknown:
                return .skipped(reason: "Item classification is not eligible for TMDB matching.")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch NetworkPolicyError.missingAPIKey {
            return .missingAPIKey
        } catch {
            let sanitised = NetworkPolicy.sanitiseError(error)
            let message = String(describing: sanitised)
            await logActivity(level: .error, message: "TMDB lookup failed for '\(parsedTitle)'.", detail: message)
            return .failed(message: message)
        }
    }

    public func acceptCandidate(
        for item: MediaItem,
        candidate: MatchCandidate,
        writeTMDBID: Bool = true,
        companions: [CompanionFile] = []
    ) async throws -> MatchDecision {
        try Task.checkCancellation()
        let pathBuilder = PlexPathBuilder(writeTMDBID: writeTMDBID)

        switch candidate.mediaType {
        case .movie:
            let resolvedYear = candidate.year ?? item.parsedYear
            let pathResult = pathBuilder.moviePath(context: MovieLayoutContext(
                title: candidate.title,
                year: resolvedYear,
                fileExtension: item.fileExtension,
                tmdbID: candidate.tmdbID,
                edition: item.parsedEdition,
                partIndex: item.parsedPartIndex,
                resolution: item.effectiveResolution,
                source: item.parsedSource,
                videoCodec: item.videoCodec ?? item.parsedVideoCodec
            ))
            let accepted = MatchCandidate(
                mediaType: .movie,
                tmdbID: candidate.tmdbID,
                title: candidate.title,
                year: resolvedYear,
                overview: candidate.overview,
                posterPath: candidate.posterPath,
                confidence: max(candidate.confidence, 1.0)
            )

            let finalStatus: ReviewStatus = pathResult.needsReview ? .needsReview : .confirmed
            let finalReason: String? = pathResult.needsReview ? pathResult.reviewReason : nil
            let proposedPath = pathResult.relativePath ?? item.proposedPath

            if let itemID = item.id {
                try await inventoryRepository.deleteItemMatches(forMediaItemID: itemID, matchStatus: MatchStatus.candidate.rawValue)
                try await inventoryRepository.deleteItemMatches(forMediaItemID: itemID, matchStatus: MatchStatus.autoAccepted.rawValue)
                _ = try await inventoryRepository.upsertItemMatches([
                    makeItemMatchRecord(
                        mediaItemID: itemID,
                        candidate: accepted,
                        status: pathResult.needsReview ? .candidate : .accepted,
                        rankOrder: 0
                    )
                ])
                try await inventoryRepository.updateMediaItemMatchState(
                    id: itemID,
                    reviewStatus: finalStatus,
                    reviewReason: finalReason,
                    proposedPath: proposedPath
                )
                try await updateCompanionProposedPaths(
                    companions: companions,
                    videoProposedPath: proposedPath,
                    pathBuilder: pathBuilder
                )
            }

            if pathResult.needsReview {
                return .needsReview(candidates: [accepted], reason: finalReason ?? "Movie metadata incomplete.")
            }

            await logActivity(level: .info, message: "Accepted TMDB movie match: \(accepted.title) (\(accepted.year ?? 0)).")
            return .autoAccepted(accepted)

        case .tv:
            return try await resolveAndPersistTVMatch(
                item: item,
                seriesID: candidate.tmdbID,
                showTitle: candidate.title,
                showYear: candidate.year ?? item.parsedYear,
                overview: candidate.overview,
                posterPath: candidate.posterPath,
                confidence: max(candidate.confidence, 1.0),
                seasonOverride: candidate.seasonNumber,
                episodeRangeOverride: candidate.episodeNumber.map { start in start...max(start, candidate.episodeEnd ?? start) },
                preResolvedEpisodeTitle: candidate.episodeTitle,
                acceptedStatus: .accepted,
                writeTMDBID: writeTMDBID,
                companions: companions
            )
        }
    }

    public func pinTMDBID(
        for item: MediaItem,
        mediaType: TMDBMediaType,
        tmdbID: Int,
        seasonOverride: Int? = nil,
        episodeRangeOverride: ClosedRange<Int>? = nil,
        writeTMDBID: Bool = true,
        companions: [CompanionFile] = []
    ) async throws -> PinnedMatch {
        try Task.checkCancellation()
        guard let itemID = item.id else {
            throw MetadataMatcherError.missingMediaItemID
        }

        let pathBuilder = PlexPathBuilder(writeTMDBID: writeTMDBID)
        let now = Date()

        let pinDraft: PinnedMatch
        let overview: String?
        let pathResult: LayoutPathResult

        switch mediaType {
        case .movie:
            let details = try await client.movieDetails(id: tmdbID)
            let year = details.releaseYear ?? item.parsedYear
            pinDraft = PinnedMatch(
                mediaItemID: itemID,
                tmdbMediaType: .movie,
                tmdbID: details.id,
                canonicalTitle: details.title,
                releaseYear: year,
                posterPath: details.posterPath,
                pinnedAt: now,
                updatedAt: now
            )
            overview = details.overview
            pathResult = pathBuilder.moviePath(context: MovieLayoutContext(
                title: details.title,
                year: year,
                fileExtension: item.fileExtension,
                tmdbID: details.id,
                edition: item.parsedEdition,
                partIndex: item.parsedPartIndex,
                resolution: item.effectiveResolution,
                source: item.parsedSource,
                videoCodec: item.videoCodec ?? item.parsedVideoCodec
            ))

        case .tv:
            let details = try await client.tvDetails(id: tmdbID)
            let year = details.firstAirYear ?? item.parsedYear
            let season = seasonOverride ?? item.parsedSeason
            let episodeRange = episodeRangeOverride ?? item.parsedMetadata.episodeRange
            let resolution = try await lookupTVEpisodeTitles(
                seriesID: details.id,
                season: season,
                episodeRange: episodeRange,
                airDate: item.parsedAirDate
            )

            pinDraft = PinnedMatch(
                mediaItemID: itemID,
                tmdbMediaType: .tv,
                tmdbID: details.id,
                canonicalTitle: details.name,
                releaseYear: year,
                seasonNumber: season,
                episodeNumber: episodeRange?.lowerBound ?? resolution.resolvedEpisodeNumber,
                episodeEnd: episodeRange?.upperBound ?? resolution.resolvedEpisodeNumber,
                episodeTitle: resolution.displayTitle,
                posterPath: details.posterPath,
                pinnedAt: now,
                updatedAt: now
            )
            overview = details.overview
            pathResult = pathBuilder.tvEpisodePath(context: TVEpisodeLayoutContext(
                showTitle: details.name,
                showYear: year,
                tmdbID: details.id,
                season: season,
                episodeRange: episodeRange,
                airDate: episodeRange == nil ? item.parsedAirDate : nil,
                confirmedEpisodeTitles: resolution.confirmedTitles,
                fileExtension: item.fileExtension,
                resolution: item.effectiveResolution,
                source: item.parsedSource,
                videoCodec: item.videoCodec ?? item.parsedVideoCodec
            ))
        }

        let persistedPin = try await pinnedStore.pin(pinDraft)
        try await persistPinnedRecord(itemID: itemID, pin: persistedPin, overview: overview)

        let reviewStatus: ReviewStatus = pathResult.needsReview ? .needsReview : .confirmed
        let reviewReason: String? = pathResult.needsReview ? pathResult.reviewReason : nil
        let proposedPath = pathResult.relativePath ?? item.proposedPath

        try await inventoryRepository.updateMediaItemMatchState(
            id: itemID,
            reviewStatus: reviewStatus,
            reviewReason: reviewReason,
            proposedPath: proposedPath
        )
        try await updateCompanionProposedPaths(
            companions: companions,
            videoProposedPath: proposedPath,
            pathBuilder: pathBuilder
        )

        await logActivity(
            level: .info,
            message: "Pinned TMDB \(mediaType.rawValue) ID \(persistedPin.tmdbID): \(persistedPin.canonicalTitle)."
        )
        return persistedPin
    }

    public func manualSearch(
        query: String,
        year: Int? = nil,
        mediaType: TMDBMediaType
    ) async throws -> [MatchCandidate] {
        try Task.checkCancellation()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let normalisedQuery = Self.normaliseTitle(trimmed)

        switch mediaType {
        case .movie:
            let results = try await client.searchMovies(query: trimmed, year: year)
            return rankCandidates(results.map { summary in
                MatchCandidate(
                    mediaType: .movie,
                    tmdbID: summary.id,
                    title: summary.title,
                    year: summary.releaseYear,
                    overview: summary.overview,
                    posterPath: summary.posterPath,
                    confidence: computeConfidence(
                        candidateTitle: summary.title,
                        candidateYear: summary.releaseYear,
                        normalisedQuery: normalisedQuery,
                        queryYear: year
                    )
                )
            })

        case .tv:
            let results = try await client.searchTV(query: trimmed, year: year)
            return rankCandidates(results.map { summary in
                MatchCandidate(
                    mediaType: .tv,
                    tmdbID: summary.id,
                    title: summary.name,
                    year: summary.firstAirYear,
                    overview: summary.overview,
                    posterPath: summary.posterPath,
                    confidence: computeConfidence(
                        candidateTitle: summary.name,
                        candidateYear: summary.firstAirYear,
                        normalisedQuery: normalisedQuery,
                        queryYear: year
                    )
                )
            })
        }
    }

    public func matchAllInventory(writeTMDBID: Bool = true) async throws -> [Int64: MatchDecision] {
        let items = try await inventoryRepository.fetchMediaItems(presentOnly: true)
        let companions = try await inventoryRepository.fetchAllCompanionFiles(presentOnly: true)
        let companionsByItem = Dictionary(grouping: companions.filter { $0.mediaItemID != nil }) { $0.mediaItemID! }

        var decisions: [Int64: MatchDecision] = [:]
        for item in items {
            try Task.checkCancellation()
            guard let itemID = item.id else { continue }
            let decision = try await matchItem(
                item,
                writeTMDBID: writeTMDBID,
                companions: companionsByItem[itemID] ?? []
            )
            decisions[itemID] = decision
        }
        return decisions
    }

    // MARK: - Internal Matching Flows

    private func matchMovie(
        item: MediaItem,
        parsedTitle: String,
        writeTMDBID: Bool,
        companions: [CompanionFile]
    ) async throws -> MatchDecision {
        let results = try await client.searchMovies(query: parsedTitle, year: item.parsedYear)
        let normalisedQuery = Self.normaliseTitle(parsedTitle)

        let candidates = rankCandidates(results.map { summary in
            MatchCandidate(
                mediaType: .movie,
                tmdbID: summary.id,
                title: summary.title,
                year: summary.releaseYear,
                overview: summary.overview,
                posterPath: summary.posterPath,
                confidence: computeConfidence(
                    candidateTitle: summary.title,
                    candidateYear: summary.releaseYear,
                    normalisedQuery: normalisedQuery,
                    queryYear: item.parsedYear
                )
            )
        })

        let exactHits: [MatchCandidate]
        if let localYear = item.parsedYear {
            exactHits = candidates.filter {
                Self.normaliseTitle($0.title) == normalisedQuery && $0.year == localYear
            }
        } else {
            exactHits = []
        }

        if item.parsedYear != nil, exactHits.count == 1 {
            let match = exactHits[0]
            let pathBuilder = PlexPathBuilder(writeTMDBID: writeTMDBID)
            let pathResult = pathBuilder.moviePath(context: MovieLayoutContext(
                title: match.title,
                year: match.year,
                fileExtension: item.fileExtension,
                tmdbID: match.tmdbID,
                edition: item.parsedEdition,
                partIndex: item.parsedPartIndex,
                resolution: item.effectiveResolution,
                source: item.parsedSource,
                videoCodec: item.videoCodec ?? item.parsedVideoCodec
            ))

            if let itemID = item.id {
                try await inventoryRepository.deleteItemMatches(forMediaItemID: itemID, matchStatus: MatchStatus.candidate.rawValue)
                try await inventoryRepository.deleteItemMatches(forMediaItemID: itemID, matchStatus: MatchStatus.autoAccepted.rawValue)
                _ = try await inventoryRepository.upsertItemMatches([
                    makeItemMatchRecord(
                        mediaItemID: itemID,
                        candidate: match,
                        status: .autoAccepted,
                        rankOrder: 0
                    )
                ])
                try await inventoryRepository.updateMediaItemMatchState(
                    id: itemID,
                    reviewStatus: pathResult.needsReview ? .needsReview : .confirmed,
                    reviewReason: pathResult.needsReview ? pathResult.reviewReason : nil,
                    proposedPath: pathResult.relativePath ?? item.proposedPath
                )
                try await updateCompanionProposedPaths(
                    companions: companions,
                    videoProposedPath: pathResult.relativePath,
                    pathBuilder: pathBuilder
                )
            }

            await logActivity(level: .info, message: "Auto-accepted TMDB movie: \(match.title) (\(match.year ?? 0)).")
            return .autoAccepted(match)
        }

        let reason: String
        if item.parsedYear == nil {
            reason = "Release year is missing locally; manual confirmation required."
        } else if exactHits.count >= 2 {
            reason = "Multiple exact TMDB matches found; manual review required."
        } else {
            reason = "No exact TMDB title and year match found."
        }

        let topCandidates = Array(candidates.prefix(Self.maxStoredCandidates))
        if let itemID = item.id {
            try await replaceCandidates(forMediaItemID: itemID, candidates: topCandidates)
            try await inventoryRepository.updateMediaItemMatchState(
                id: itemID,
                reviewStatus: .needsReview,
                reviewReason: reason,
                proposedPath: item.proposedPath
            )
        }

        await logActivity(level: .warning, message: "TMDB review required for '\(parsedTitle)'.", detail: reason)
        return .needsReview(candidates: topCandidates, reason: reason)
    }

    private func matchTVEpisode(
        item: MediaItem,
        parsedTitle: String,
        writeTMDBID: Bool,
        companions: [CompanionFile]
    ) async throws -> MatchDecision {
        let results = try await client.searchTV(query: parsedTitle, year: item.parsedYear)
        let normalisedQuery = Self.normaliseTitle(parsedTitle)

        let candidates = rankCandidates(results.map { summary in
            MatchCandidate(
                mediaType: .tv,
                tmdbID: summary.id,
                title: summary.name,
                year: summary.firstAirYear,
                overview: summary.overview,
                posterPath: summary.posterPath,
                confidence: computeConfidence(
                    candidateTitle: summary.name,
                    candidateYear: summary.firstAirYear,
                    normalisedQuery: normalisedQuery,
                    queryYear: item.parsedYear
                )
            )
        })

        let exactHits: [MatchCandidate]
        if let localYear = item.parsedYear {
            exactHits = candidates.filter {
                Self.normaliseTitle($0.title) == normalisedQuery && $0.year == localYear
            }
        } else {
            exactHits = []
        }

        if item.parsedYear != nil, exactHits.count == 1 {
            let show = exactHits[0]
            return try await resolveAndPersistTVMatch(
                item: item,
                seriesID: show.tmdbID,
                showTitle: show.title,
                showYear: show.year,
                overview: show.overview,
                posterPath: show.posterPath,
                confidence: show.confidence,
                seasonOverride: nil,
                episodeRangeOverride: nil,
                preResolvedEpisodeTitle: nil,
                acceptedStatus: .autoAccepted,
                writeTMDBID: writeTMDBID,
                companions: companions
            )
        }

        let reason: String
        if item.parsedYear == nil {
            reason = "First-air year is missing locally; manual confirmation required."
        } else if exactHits.count >= 2 {
            reason = "Multiple exact TMDB TV matches found; manual review required."
        } else {
            reason = "No exact TMDB TV title and first-air year match found."
        }

        let topCandidates = Array(candidates.prefix(Self.maxStoredCandidates))
        let pathBuilder = PlexPathBuilder(writeTMDBID: writeTMDBID)
        let fallbackPath = buildUnconfirmedTVPath(item: item, showTitle: parsedTitle, showYear: item.parsedYear, pathBuilder: pathBuilder)

        if let itemID = item.id {
            try await replaceCandidates(forMediaItemID: itemID, candidates: topCandidates)
            try await inventoryRepository.updateMediaItemMatchState(
                id: itemID,
                reviewStatus: .needsReview,
                reviewReason: reason,
                proposedPath: fallbackPath ?? item.proposedPath
            )
        }

        await logActivity(level: .warning, message: "TMDB TV review required for '\(parsedTitle)'.", detail: reason)
        return .needsReview(candidates: topCandidates, reason: reason)
    }

    private func resolveAndPersistTVMatch(
        item: MediaItem,
        seriesID: Int,
        showTitle: String,
        showYear: Int?,
        overview: String?,
        posterPath: String?,
        confidence: Double,
        seasonOverride: Int?,
        episodeRangeOverride: ClosedRange<Int>?,
        preResolvedEpisodeTitle: String?,
        acceptedStatus: MatchStatus,
        writeTMDBID: Bool,
        companions: [CompanionFile]
    ) async throws -> MatchDecision {
        let season = seasonOverride ?? item.parsedSeason
        let episodeRange = episodeRangeOverride ?? item.parsedMetadata.episodeRange
        let airDate = item.parsedAirDate

        let resolution: EpisodeLookupResult
        if let preResolvedEpisodeTitle, !preResolvedEpisodeTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           episodeRange == nil || episodeRange?.lowerBound == episodeRange?.upperBound {
            resolution = EpisodeLookupResult(
                confirmedTitles: [preResolvedEpisodeTitle],
                displayTitle: preResolvedEpisodeTitle,
                resolvedEpisodeNumber: episodeRange?.lowerBound,
                failureReason: nil
            )
        } else {
            resolution = try await lookupTVEpisodeTitles(
                seriesID: seriesID,
                season: season,
                episodeRange: episodeRange,
                airDate: airDate
            )
        }

        let pathBuilder = PlexPathBuilder(writeTMDBID: writeTMDBID)
        let pathResult = pathBuilder.tvEpisodePath(context: TVEpisodeLayoutContext(
            showTitle: showTitle,
            showYear: showYear,
            tmdbID: seriesID,
            season: season,
            episodeRange: episodeRange,
            airDate: episodeRange == nil ? airDate : nil,
            confirmedEpisodeTitles: resolution.confirmedTitles,
            fileExtension: item.fileExtension,
            resolution: item.effectiveResolution,
            source: item.parsedSource,
            videoCodec: item.videoCodec ?? item.parsedVideoCodec
        ))

        let resolvedCandidate = MatchCandidate(
            mediaType: .tv,
            tmdbID: seriesID,
            title: showTitle,
            year: showYear,
            overview: overview,
            posterPath: posterPath,
            confidence: confidence,
            seasonNumber: season,
            episodeNumber: episodeRange?.lowerBound ?? resolution.resolvedEpisodeNumber,
            episodeEnd: episodeRange?.upperBound ?? resolution.resolvedEpisodeNumber,
            episodeTitle: resolution.displayTitle
        )

        let fullyConfirmed = resolution.confirmedTitles != nil && !pathResult.needsReview
        let finalReason = fullyConfirmed ? nil : (resolution.failureReason ?? pathResult.reviewReason ?? "Episode title could not be confirmed on TMDB.")
        let proposedPath = pathResult.relativePath ?? item.proposedPath

        if let itemID = item.id {
            try await inventoryRepository.deleteItemMatches(forMediaItemID: itemID, matchStatus: MatchStatus.candidate.rawValue)
            try await inventoryRepository.deleteItemMatches(forMediaItemID: itemID, matchStatus: MatchStatus.autoAccepted.rawValue)
            _ = try await inventoryRepository.upsertItemMatches([
                makeItemMatchRecord(
                    mediaItemID: itemID,
                    candidate: resolvedCandidate,
                    status: fullyConfirmed ? acceptedStatus : .candidate,
                    rankOrder: 0
                )
            ])
            try await inventoryRepository.updateMediaItemMatchState(
                id: itemID,
                reviewStatus: fullyConfirmed ? .confirmed : .needsReview,
                reviewReason: finalReason,
                proposedPath: proposedPath
            )
            try await updateCompanionProposedPaths(
                companions: companions,
                videoProposedPath: proposedPath,
                pathBuilder: pathBuilder
            )
        }

        if fullyConfirmed {
            await logActivity(level: .info, message: "Matched TMDB TV episode: \(showTitle) (\(showYear ?? 0)).")
            return .autoAccepted(resolvedCandidate)
        } else {
            await logActivity(level: .warning, message: "TV episode needs review for '\(showTitle)'.", detail: finalReason)
            return .needsReview(candidates: [resolvedCandidate], reason: finalReason ?? "Episode lookup incomplete.")
        }
    }

    private struct EpisodeLookupResult {
        let confirmedTitles: [String]?
        let displayTitle: String?
        let resolvedEpisodeNumber: Int?
        let failureReason: String?
    }

    private func lookupTVEpisodeTitles(
        seriesID: Int,
        season: Int?,
        episodeRange: ClosedRange<Int>?,
        airDate: String?
    ) async throws -> EpisodeLookupResult {
        guard let season, season >= 0 else {
            return EpisodeLookupResult(
                confirmedTitles: nil,
                displayTitle: nil,
                resolvedEpisodeNumber: nil,
                failureReason: "Season number is unknown; episode title omitted."
            )
        }

        guard episodeRange != nil || airDate != nil else {
            return EpisodeLookupResult(
                confirmedTitles: nil,
                displayTitle: nil,
                resolvedEpisodeNumber: nil,
                failureReason: "Episode number and air date are missing; episode title omitted."
            )
        }

        let seasonDetails: TMDBSeasonDetails
        do {
            seasonDetails = try await client.tvSeasonDetails(seriesID: seriesID, seasonNumber: season)
        } catch NetworkPolicyError.httpStatus(404, _) {
            return EpisodeLookupResult(
                confirmedTitles: nil,
                displayTitle: nil,
                resolvedEpisodeNumber: nil,
                failureReason: "Season \(season) was not found on TMDB."
            )
        }

        if let range = episodeRange {
            var names: [String] = []
            names.reserveCapacity(range.count)
            for epNumber in range {
                guard let match = seasonDetails.episodes.first(where: {
                    $0.seasonNumber == season && $0.episodeNumber == epNumber
                }) else {
                    return EpisodeLookupResult(
                        confirmedTitles: nil,
                        displayTitle: nil,
                        resolvedEpisodeNumber: nil,
                        failureReason: "Episode s\(padTwo(season))e\(padTwo(epNumber)) was not found on TMDB."
                    )
                }
                let trimmed = match.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    return EpisodeLookupResult(
                        confirmedTitles: nil,
                        displayTitle: nil,
                        resolvedEpisodeNumber: nil,
                        failureReason: "Episode s\(padTwo(season))e\(padTwo(epNumber)) has no title on TMDB."
                    )
                }
                names.append(trimmed)
            }

            let uniqueNames = deduplicatedPreservingOrder(names)
            let joined = uniqueNames.joined(separator: " & ")
            return EpisodeLookupResult(
                confirmedTitles: names,
                displayTitle: joined.isEmpty ? nil : joined,
                resolvedEpisodeNumber: range.lowerBound,
                failureReason: nil
            )
        }

        if let airDate {
            guard let match = seasonDetails.episodes.first(where: { $0.airDate == airDate }) else {
                return EpisodeLookupResult(
                    confirmedTitles: nil,
                    displayTitle: nil,
                    resolvedEpisodeNumber: nil,
                    failureReason: "No episode aired on \(airDate) in Season \(season) on TMDB."
                )
            }
            let trimmed = match.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return EpisodeLookupResult(
                    confirmedTitles: nil,
                    displayTitle: nil,
                    resolvedEpisodeNumber: match.episodeNumber,
                    failureReason: "Episode aired on \(airDate) has no title on TMDB."
                )
            }
            return EpisodeLookupResult(
                confirmedTitles: [trimmed],
                displayTitle: trimmed,
                resolvedEpisodeNumber: match.episodeNumber,
                failureReason: nil
            )
        }

        return EpisodeLookupResult(
            confirmedTitles: nil,
            displayTitle: nil,
            resolvedEpisodeNumber: nil,
            failureReason: "Unable to resolve episode title."
        )
    }

    private func proposedPath(
        for item: MediaItem,
        pin: PinnedMatch,
        pathBuilder: PlexPathBuilder
    ) -> LayoutPathResult {
        switch pin.tmdbMediaType {
        case .movie:
            return pathBuilder.moviePath(context: MovieLayoutContext(
                title: pin.canonicalTitle,
                year: pin.releaseYear ?? item.parsedYear,
                fileExtension: item.fileExtension,
                tmdbID: pin.tmdbID,
                edition: item.parsedEdition,
                partIndex: item.parsedPartIndex,
                resolution: item.effectiveResolution,
                source: item.parsedSource,
                videoCodec: item.videoCodec ?? item.parsedVideoCodec
            ))

        case .tv:
            let season = pin.seasonNumber ?? item.parsedSeason
            let episodeRange: ClosedRange<Int>?
            if let start = pin.episodeNumber {
                episodeRange = start...max(start, pin.episodeEnd ?? start)
            } else {
                episodeRange = item.parsedMetadata.episodeRange
            }
            let confirmedTitles: [String]?
            if let title = pin.episodeTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                if let range = episodeRange, range.count > 1 {
                    let parts = title.components(separatedBy: " & ").map { $0.trimmingCharacters(in: .whitespaces) }
                    confirmedTitles = parts.count == range.count ? parts : Array(repeating: title, count: range.count)
                } else {
                    confirmedTitles = [title]
                }
            } else {
                confirmedTitles = nil
            }

            return pathBuilder.tvEpisodePath(context: TVEpisodeLayoutContext(
                showTitle: pin.canonicalTitle,
                showYear: pin.releaseYear ?? item.parsedYear,
                tmdbID: pin.tmdbID,
                season: season,
                episodeRange: episodeRange,
                airDate: episodeRange == nil ? item.parsedAirDate : nil,
                confirmedEpisodeTitles: confirmedTitles,
                fileExtension: item.fileExtension,
                resolution: item.effectiveResolution,
                source: item.parsedSource,
                videoCodec: item.videoCodec ?? item.parsedVideoCodec
            ))
        }
    }

    private func buildUnconfirmedTVPath(
        item: MediaItem,
        showTitle: String,
        showYear: Int?,
        pathBuilder: PlexPathBuilder
    ) -> String? {
        guard showYear != nil, item.parsedSeason != nil else { return nil }
        return pathBuilder.tvEpisodePath(context: TVEpisodeLayoutContext(
            showTitle: showTitle,
            showYear: showYear,
            tmdbID: nil,
            season: item.parsedSeason,
            episodeRange: item.parsedMetadata.episodeRange,
            airDate: item.parsedMetadata.episodeRange == nil ? item.parsedAirDate : nil,
            confirmedEpisodeTitles: nil,
            fileExtension: item.fileExtension,
            resolution: item.effectiveResolution,
            source: item.parsedSource,
            videoCodec: item.videoCodec ?? item.parsedVideoCodec
        )).relativePath
    }

    // MARK: - Persistence & Helpers

    private func replaceCandidates(forMediaItemID mediaItemID: Int64, candidates: [MatchCandidate]) async throws {
        try await inventoryRepository.deleteItemMatches(
            forMediaItemID: mediaItemID,
            matchStatus: MatchStatus.candidate.rawValue
        )
        try await inventoryRepository.deleteItemMatches(
            forMediaItemID: mediaItemID,
            matchStatus: MatchStatus.autoAccepted.rawValue
        )
        guard !candidates.isEmpty else { return }
        let records = candidates.enumerated().map { index, candidate in
            makeItemMatchRecord(
                mediaItemID: mediaItemID,
                candidate: candidate,
                status: .candidate,
                rankOrder: index
            )
        }
        _ = try await inventoryRepository.upsertItemMatches(records)
    }

    private func persistPinnedRecord(itemID: Int64, pin: PinnedMatch, overview: String? = nil) async throws {
        try await inventoryRepository.deleteItemMatches(
            forMediaItemID: itemID,
            matchStatus: MatchStatus.candidate.rawValue
        )
        try await inventoryRepository.deleteItemMatches(
            forMediaItemID: itemID,
            matchStatus: MatchStatus.autoAccepted.rawValue
        )
        let record = ItemMatchRecord(
            mediaItemID: itemID,
            tmdbMediaType: pin.tmdbMediaType.rawValue,
            tmdbID: pin.tmdbID,
            canonicalTitle: pin.canonicalTitle,
            releaseYear: pin.releaseYear,
            overview: overview,
            posterPath: pin.posterPath,
            seasonNumber: pin.seasonNumber,
            episodeNumber: pin.episodeNumber,
            episodeEnd: pin.episodeEnd,
            episodeTitle: pin.episodeTitle,
            matchStatus: MatchStatus.pinned.rawValue,
            confidence: 1.0,
            rankOrder: 0,
            matchedAt: pin.updatedAt
        )
        _ = try await inventoryRepository.upsertItemMatches([record])
    }

    private func makeItemMatchRecord(
        mediaItemID: Int64,
        candidate: MatchCandidate,
        status: MatchStatus,
        rankOrder: Int
    ) -> ItemMatchRecord {
        ItemMatchRecord(
            mediaItemID: mediaItemID,
            tmdbMediaType: candidate.mediaType.rawValue,
            tmdbID: candidate.tmdbID,
            canonicalTitle: candidate.title,
            releaseYear: candidate.year,
            overview: candidate.overview,
            posterPath: candidate.posterPath,
            seasonNumber: candidate.seasonNumber,
            episodeNumber: candidate.episodeNumber,
            episodeEnd: candidate.episodeEnd,
            episodeTitle: candidate.episodeTitle,
            matchStatus: status.rawValue,
            confidence: candidate.confidence,
            rankOrder: rankOrder,
            matchedAt: Date()
        )
    }

    private func updateCompanionProposedPaths(
        companions: [CompanionFile],
        videoProposedPath: String?,
        pathBuilder: PlexPathBuilder
    ) async throws {
        guard let videoProposedPath else { return }
        for companion in companions {
            guard let companionID = companion.id else { continue }
            let nextPath: String?
            switch companion.kind {
            case .subtitle, .vobsubSub, .vobsubIdx:
                nextPath = pathBuilder.subtitlePath(
                    videoProposedPath: videoProposedPath,
                    languageTag: companion.languageCode ?? "und",
                    fileExtension: companion.fileExtension
                )
            case .artwork, .nfo:
                nextPath = pathBuilder.companionPath(
                    videoProposedPath: videoProposedPath,
                    filename: companion.filename,
                    kind: companion.kind
                )
            }
            if let nextPath {
                try await inventoryRepository.updateCompanionProposedPath(
                    id: companionID,
                    proposedPath: nextPath,
                    needsReview: companion.needsReview
                )
            }
        }
    }

    private func computeConfidence(
        candidateTitle: String,
        candidateYear: Int?,
        normalisedQuery: String,
        queryYear: Int?
    ) -> Double {
        let normalisedCandidate = Self.normaliseTitle(candidateTitle)
        let titleExact = (!normalisedQuery.isEmpty && normalisedCandidate == normalisedQuery)
        let yearExact = (queryYear != nil && candidateYear == queryYear)

        if titleExact && yearExact {
            return 1.0
        }
        if titleExact && queryYear == nil {
            return 0.75
        }
        if titleExact {
            return 0.5
        }
        if !normalisedQuery.isEmpty && (normalisedCandidate.contains(normalisedQuery) || normalisedQuery.contains(normalisedCandidate)) {
            return yearExact ? 0.6 : 0.35
        }
        return yearExact ? 0.3 : 0.1
    }

    private func rankCandidates(_ candidates: [MatchCandidate]) -> [MatchCandidate] {
        candidates.enumerated().sorted { lhs, rhs in
            if lhs.element.confidence != rhs.element.confidence {
                return lhs.element.confidence > rhs.element.confidence
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func logActivity(level: ActivityLevel, message: String, detail: String? = nil) async {
        guard let activityRepository else { return }
        _ = try? await activityRepository.append(level: level, category: .tmdb, message: message, detail: detail)
    }

    private func padTwo(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    private func deduplicatedPreservingOrder(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        return result
    }

    private static func isAlphanumericScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }
}
