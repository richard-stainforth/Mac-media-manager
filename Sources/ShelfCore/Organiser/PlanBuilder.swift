import Foundation

/// Builds a strictly read-only dry-run `OrganisePlan` from scanned media items, companions,
/// configured library roots, and accepted/auto-accepted/pinned TMDB matches.
public struct PlanBuilder: Sendable {
    private let fileSystem: FileSystemProtocol
    private let volumeProvider: VolumeProvider
    private let pathBuilder: PlexPathBuilder?
    private let subtitleParser: SubtitleLanguageParser

    private static let acceptedMatchStatuses: Set<String> = [
        MatchStatus.autoAccepted.rawValue,
        MatchStatus.accepted.rawValue,
        MatchStatus.pinned.rawValue
    ]

    public init(
        fileSystem: FileSystemProtocol = LocalFileSystem(),
        volumeProvider: VolumeProvider = LocalVolumeProvider(),
        pathBuilder: PlexPathBuilder? = nil
    ) {
        self.fileSystem = fileSystem
        self.volumeProvider = volumeProvider
        self.pathBuilder = pathBuilder
        self.subtitleParser = SubtitleLanguageParser()
    }

    public func buildPlan(
        items: [MediaItem],
        companions: [CompanionFile] = [],
        roots: [LibraryRoot],
        matchesByItemID: [Int64: ItemMatchRecord] = [:],
        mode: ApplyMode = .move,
        writeTMDBID: Bool = true,
        parentPathByExtraPath: [String: String] = [:]
    ) -> OrganisePlan {
        let activePathBuilder = pathBuilder ?? PlexPathBuilder(writeTMDBID: writeTMDBID)
        let moviesRoot = roots.first(where: { $0.role == .moviesDestination })
        let tvRoot = roots.first(where: { $0.role == .tvShowsDestination })

        let eligibleItems = items.filter { item in
            guard item.isPresent, item.category == .video else { return false }
            guard item.classification == .movie || item.classification == .tvEpisode || item.classification == .extra else {
                return false
            }
            return item.reviewStatus == .ready || item.reviewStatus == .confirmed
        }

        // Lookup helpers across all present video items (so extras/companions resolve parents reliably).
        let allVideosByID: [Int64: MediaItem] = Dictionary(
            uniqueKeysWithValues: items.compactMap { item in
                guard item.isPresent, item.category == .video, let id = item.id else { return nil }
                return (id, item)
            }
        )
        let allVideosByCanonicalPath: [String: MediaItem] = Dictionary(
            uniqueKeysWithValues: items.compactMap { item in
                guard item.isPresent, item.category == .video else { return nil }
                return (fileSystem.canonicalPath(forPath: item.absolutePath), item)
            }
        )

        var resolvedTargets: [PlannedFileCandidate] = []
        var destinationRelByCanonicalVideoPath: [String: String] = [:]
        var destinationRelByVideoID: [Int64: String] = [:]
        var destinationRootByCanonicalVideoPath: [String: LibraryRoot] = [:]
        var destinationRootByVideoID: [Int64: LibraryRoot] = [:]
        var movieFolderRelByCanonicalPath: [String: String] = [:]
        var movieFolderVersionCountByCanonicalPath: [String: Int] = [:]

        // 1. Movies — group to assign multi-cut `{edition-...}` folders and multi-version suffixes.
        let eligibleMovies = eligibleItems.filter { $0.classification == .movie }
        if let moviesRoot {
            var movieGroups: [MovieGroupKey: [ResolvedMovieInput]] = [:]
            var ungroupedMovies: [MediaItem] = []

            for item in eligibleMovies {
                let match = Self.acceptedMatch(for: item, matchesByItemID: matchesByItemID, expectedType: "movie")
                let title = (match?.canonicalTitle ?? item.parsedTitle)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let year = match?.releaseYear ?? item.parsedYear
                let tmdbID = match?.tmdbID ?? item.parsedTMDBID

                guard let title, !title.isEmpty, let year else {
                    ungroupedMovies.append(item)
                    continue
                }

                let key = MovieGroupKey(
                    normalizedTitle: Self.normaliseGroupTitle(title),
                    year: year
                )
                movieGroups[key, default: []].append(
                    ResolvedMovieInput(
                        item: item,
                        title: title,
                        year: year,
                        tmdbID: tmdbID,
                        matchUsed: match != nil
                    )
                )
            }

            for (_, group) in movieGroups.sorted(by: { $0.key < $1.key }) {
                let distinctEditions = Set(group.map {
                    ($0.item.parsedEdition ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                })
                let distinctEditionCount = max(1, distinctEditions.count)

                var folderBuckets: [String: [ResolvedMovieInput]] = [:]
                for entry in group {
                    let normalizedEdition = (entry.item.parsedEdition ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    let bucketKey = distinctEditionCount > 1 ? normalizedEdition : ""
                    folderBuckets[bucketKey, default: []].append(entry)
                }

                for (_, bucket) in folderBuckets.sorted(by: { $0.key < $1.key }) {
                    let signatures = bucket.map { Self.versionSignature(for: $0.item) }
                    let uniqueVersionCount = max(1, Set(signatures).count)
                    let needsVersionSuffix = uniqueVersionCount > 1

                    var countsByResolution: [String: Set<VersionSignature>] = [:]
                    for (entry, sig) in zip(bucket, signatures) {
                        let resKey = (entry.item.effectiveResolution ?? "").lowercased()
                        countsByResolution[resKey, default: []].insert(sig)
                    }

                    for entry in bucket {
                        let item = entry.item
                        let resKey = (item.effectiveResolution ?? "").lowercased()
                        let disambiguate = needsVersionSuffix && (countsByResolution[resKey]?.count ?? 0) > 1
                        let result = activePathBuilder.moviePath(
                            context: MovieLayoutContext(
                                title: entry.title,
                                year: entry.year,
                                fileExtension: item.fileExtension,
                                tmdbID: entry.tmdbID,
                                edition: item.parsedEdition,
                                distinctEditionCount: distinctEditionCount,
                                folderVersionCount: uniqueVersionCount,
                                partIndex: item.parsedPartIndex,
                                resolution: item.effectiveResolution,
                                source: item.parsedSource,
                                videoCodec: item.videoCodec ?? item.parsedVideoCodec,
                                needsVersionSuffix: needsVersionSuffix,
                                disambiguateWithSourceOrCodec: disambiguate
                            )
                        )

                        guard let relPath = result.relativePath else { continue }
                        let canonFrom = fileSystem.canonicalPath(forPath: item.absolutePath)
                        if let folderRel = result.folderRelativePath {
                            movieFolderRelByCanonicalPath[canonFrom] = folderRel
                        }
                        movieFolderVersionCountByCanonicalPath[canonFrom] = uniqueVersionCount
                        destinationRelByCanonicalVideoPath[canonFrom] = relPath
                        destinationRootByCanonicalVideoPath[canonFrom] = moviesRoot
                        if let id = item.id {
                            destinationRelByVideoID[id] = relPath
                            destinationRootByVideoID[id] = moviesRoot
                        }

                        let reason = entry.matchUsed
                            ? "Organise movie using confirmed TMDB match"
                            : (needsVersionSuffix ? "Organise movie version into Plex layout" : "Organise movie into Plex layout")
                        resolvedTargets.append(
                            PlannedFileCandidate(
                                mediaItemID: item.id,
                                companionFileID: nil,
                                destinationRoot: moviesRoot,
                                fromPath: item.absolutePath,
                                relativePath: relPath,
                                reason: reason
                            )
                        )
                    }
                }
            }

            // Fallback to precomputed proposedPath only when title/year were absent on the item.
            for item in ungroupedMovies {
                guard let fallbackRel = Self.nonEmptyTrimmed(item.proposedPath) else { continue }
                let canonFrom = fileSystem.canonicalPath(forPath: item.absolutePath)
                let folderRel = OrganiserPathUtilities.parentDirectory(of: fallbackRel)
                if folderRel != "." && folderRel != "/" {
                    movieFolderRelByCanonicalPath[canonFrom] = folderRel
                }
                movieFolderVersionCountByCanonicalPath[canonFrom] = 1
                destinationRelByCanonicalVideoPath[canonFrom] = fallbackRel
                destinationRootByCanonicalVideoPath[canonFrom] = moviesRoot
                if let id = item.id {
                    destinationRelByVideoID[id] = fallbackRel
                    destinationRootByVideoID[id] = moviesRoot
                }
                resolvedTargets.append(
                    PlannedFileCandidate(
                        mediaItemID: item.id,
                        companionFileID: nil,
                        destinationRoot: moviesRoot,
                        fromPath: item.absolutePath,
                        relativePath: fallbackRel,
                        reason: "Organise movie using proposed path"
                    )
                )
            }
        }

        // 2. Extras — inline tight-hyphen suffix for single-version movie folders, exact Plex subfolder for multi-version.
        let eligibleExtras = eligibleItems.filter { $0.classification == .extra }
        if let moviesRoot {
            let moviesByCanonicalDir = Dictionary(
                grouping: items.filter { $0.isPresent && $0.category == .video && $0.classification == .movie },
                by: { fileSystem.canonicalPath(forPath: OrganiserPathUtilities.parentDirectory(of: $0.absolutePath)) }
            )
            var canonicalParentMap: [String: String] = [:]
            for (extraPath, parentPath) in parentPathByExtraPath {
                canonicalParentMap[fileSystem.canonicalPath(forPath: extraPath)] = fileSystem.canonicalPath(forPath: parentPath)
            }

            for extra in eligibleExtras {
                let canonExtra = fileSystem.canonicalPath(forPath: extra.absolutePath)
                let parentCanonPath = Self.resolveParentMovieCanonicalPath(
                    for: extra,
                    canonExtraPath: canonExtra,
                    canonicalParentMap: canonicalParentMap,
                    allVideosByID: allVideosByID,
                    allVideosByCanonicalPath: allVideosByCanonicalPath,
                    moviesByCanonicalDir: moviesByCanonicalDir,
                    fileSystem: fileSystem
                )

                if let parentCanonPath,
                   let movieFolderRel = movieFolderRelByCanonicalPath[parentCanonPath],
                   let extraType = extra.parsedExtraType {
                    let rawTitle = extra.parsedExtraTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let extraTitle = (rawTitle?.isEmpty == false ? rawTitle! : FileTaxonomy.fileStem(forFilename: extra.filename))
                    let folderVersionCount = movieFolderVersionCountByCanonicalPath[parentCanonPath] ?? 1
                    let result = activePathBuilder.extraPath(
                        context: ExtraLayoutContext(
                            movieFolderPath: movieFolderRel,
                            extraTitle: extraTitle,
                            extraType: extraType,
                            fileExtension: extra.fileExtension,
                            movieFolderVersionCount: folderVersionCount
                        )
                    )
                    if let relPath = result.relativePath {
                        destinationRelByCanonicalVideoPath[canonExtra] = relPath
                        destinationRootByCanonicalVideoPath[canonExtra] = moviesRoot
                        if let id = extra.id {
                            destinationRelByVideoID[id] = relPath
                            destinationRootByVideoID[id] = moviesRoot
                        }
                        resolvedTargets.append(
                            PlannedFileCandidate(
                                mediaItemID: extra.id,
                                companionFileID: nil,
                                destinationRoot: moviesRoot,
                                fromPath: extra.absolutePath,
                                relativePath: relPath,
                                reason: folderVersionCount > 1
                                    ? "Organise extra into \(extraType.subfolderName) subfolder"
                                    : "Organise inline movie extra"
                            )
                        )
                    }
                } else if parentCanonPath == nil,
                          let fallbackRel = Self.nonEmptyTrimmed(extra.proposedPath) {
                    destinationRelByCanonicalVideoPath[canonExtra] = fallbackRel
                    destinationRootByCanonicalVideoPath[canonExtra] = moviesRoot
                    if let id = extra.id {
                        destinationRelByVideoID[id] = fallbackRel
                        destinationRootByVideoID[id] = moviesRoot
                    }
                    resolvedTargets.append(
                        PlannedFileCandidate(
                            mediaItemID: extra.id,
                            companionFileID: nil,
                            destinationRoot: moviesRoot,
                            fromPath: extra.absolutePath,
                            relativePath: fallbackRel,
                            reason: "Organise extra using proposed path"
                        )
                    )
                }
            }
        }

        // 3. TV Episodes — group by show/year/season/episode/airDate for multi-version suffixes.
        let eligibleEpisodes = eligibleItems.filter { $0.classification == .tvEpisode }
        if let tvRoot {
            var tvGroups: [TVGroupKey: [ResolvedTVInput]] = [:]
            var ungroupedEpisodes: [MediaItem] = []

            for item in eligibleEpisodes {
                let match = Self.acceptedMatch(for: item, matchesByItemID: matchesByItemID, expectedType: "tv")
                let showTitle = (match?.canonicalTitle ?? item.parsedTitle)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let showYear = match?.releaseYear ?? item.parsedYear
                let season = match?.seasonNumber ?? item.parsedSeason
                let epStart = match?.episodeNumber ?? item.parsedEpisodeStart
                let epEnd = match?.episodeEnd ?? item.parsedEpisodeEnd
                let tmdbID = match?.tmdbID ?? item.parsedTMDBID

                guard let showTitle, !showTitle.isEmpty else {
                    ungroupedEpisodes.append(item)
                    continue
                }

                let key = TVGroupKey(
                    normalizedShowTitle: Self.normaliseGroupTitle(showTitle),
                    year: showYear,
                    season: season,
                    episodeStart: epStart,
                    episodeEnd: epEnd,
                    airDate: item.parsedAirDate
                )
                tvGroups[key, default: []].append(
                    ResolvedTVInput(
                        item: item,
                        showTitle: showTitle,
                        showYear: showYear,
                        tmdbID: tmdbID,
                        season: season,
                        episodeStart: epStart,
                        episodeEnd: epEnd,
                        confirmedEpisodeTitle: match?.episodeTitle,
                        matchUsed: match != nil
                    )
                )
            }

            for (_, group) in tvGroups.sorted(by: { $0.key < $1.key }) {
                let signatures = group.map { Self.versionSignature(for: $0.item) }
                let uniqueVersionCount = max(1, Set(signatures).count)
                let needsVersionSuffix = uniqueVersionCount > 1

                var countsByResolution: [String: Set<VersionSignature>] = [:]
                for (entry, sig) in zip(group, signatures) {
                    let resKey = (entry.item.effectiveResolution ?? "").lowercased()
                    countsByResolution[resKey, default: []].insert(sig)
                }

                for entry in group {
                    let item = entry.item
                    let episodeRange: ClosedRange<Int>? = entry.episodeStart.map { start in
                        start...max(start, entry.episodeEnd ?? start)
                    }
                    let confirmedTitles: [String]? = Self.confirmedEpisodeTitles(
                        from: entry.confirmedEpisodeTitle,
                        episodeRange: episodeRange
                    )
                    let resKey = (item.effectiveResolution ?? "").lowercased()
                    let disambiguate = needsVersionSuffix && (countsByResolution[resKey]?.count ?? 0) > 1
                    let result = activePathBuilder.tvEpisodePath(
                        context: TVEpisodeLayoutContext(
                            showTitle: entry.showTitle,
                            showYear: entry.showYear,
                            tmdbID: entry.tmdbID,
                            season: entry.season,
                            episodeRange: episodeRange,
                            airDate: item.parsedAirDate,
                            confirmedEpisodeTitles: confirmedTitles,
                            fileExtension: item.fileExtension,
                            resolution: item.effectiveResolution,
                            source: item.parsedSource,
                            videoCodec: item.videoCodec ?? item.parsedVideoCodec,
                            needsVersionSuffix: needsVersionSuffix,
                            disambiguateWithSourceOrCodec: disambiguate
                        )
                    )

                    guard let relPath = result.relativePath else {
                        if !entry.matchUsed, let fallbackRel = Self.nonEmptyTrimmed(item.proposedPath) {
                            let canonFrom = fileSystem.canonicalPath(forPath: item.absolutePath)
                            destinationRelByCanonicalVideoPath[canonFrom] = fallbackRel
                            destinationRootByCanonicalVideoPath[canonFrom] = tvRoot
                            if let id = item.id {
                                destinationRelByVideoID[id] = fallbackRel
                                destinationRootByVideoID[id] = tvRoot
                            }
                            resolvedTargets.append(
                                PlannedFileCandidate(
                                    mediaItemID: item.id,
                                    companionFileID: nil,
                                    destinationRoot: tvRoot,
                                    fromPath: item.absolutePath,
                                    relativePath: fallbackRel,
                                    reason: "Organise TV episode using proposed path"
                                )
                            )
                        }
                        continue
                    }

                    let canonFrom = fileSystem.canonicalPath(forPath: item.absolutePath)
                    destinationRelByCanonicalVideoPath[canonFrom] = relPath
                    destinationRootByCanonicalVideoPath[canonFrom] = tvRoot
                    if let id = item.id {
                        destinationRelByVideoID[id] = relPath
                        destinationRootByVideoID[id] = tvRoot
                    }

                    let reason = entry.matchUsed
                        ? "Organise TV episode using confirmed TMDB match"
                        : (needsVersionSuffix ? "Organise TV episode version into Plex layout" : "Organise TV episode into Plex layout")
                    resolvedTargets.append(
                        PlannedFileCandidate(
                            mediaItemID: item.id,
                            companionFileID: nil,
                            destinationRoot: tvRoot,
                            fromPath: item.absolutePath,
                            relativePath: relPath,
                            reason: reason
                        )
                    )
                }
            }

            for item in ungroupedEpisodes {
                guard let fallbackRel = Self.nonEmptyTrimmed(item.proposedPath) else { continue }
                let canonFrom = fileSystem.canonicalPath(forPath: item.absolutePath)
                destinationRelByCanonicalVideoPath[canonFrom] = fallbackRel
                destinationRootByCanonicalVideoPath[canonFrom] = tvRoot
                if let id = item.id {
                    destinationRelByVideoID[id] = fallbackRel
                    destinationRootByVideoID[id] = tvRoot
                }
                resolvedTargets.append(
                    PlannedFileCandidate(
                        mediaItemID: item.id,
                        companionFileID: nil,
                        destinationRoot: tvRoot,
                        fromPath: item.absolutePath,
                        relativePath: fallbackRel,
                        reason: "Organise TV episode using proposed path"
                    )
                )
            }
        }

        // 4. Companions — bundle subtitles (incl. VobSub `.sub` + `.idx`), artwork, and `.nfo` alongside their video.
        let presentCompanions = companions.filter(\.isPresent)
        var languageByPairKey: [String: String] = [:]
        for companion in presentCompanions {
            if let pairKey = companion.pairKey,
               let lang = Self.nonEmptyTrimmed(companion.languageCode),
               lang != "und" {
                languageByPairKey[pairKey] = lang
            }
        }

        let eligibleVideosByCanonicalDir = Dictionary(
            grouping: eligibleItems,
            by: { fileSystem.canonicalPath(forPath: OrganiserPathUtilities.parentDirectory(of: $0.absolutePath)) }
        )

        for companion in presentCompanions {
            let videoLink = Self.resolveCompanionVideo(
                companion: companion,
                allVideosByID: allVideosByID,
                eligibleVideosByCanonicalDir: eligibleVideosByCanonicalDir,
                destinationRelByVideoID: destinationRelByVideoID,
                destinationRelByCanonicalVideoPath: destinationRelByCanonicalVideoPath,
                destinationRootByVideoID: destinationRootByVideoID,
                destinationRootByCanonicalVideoPath: destinationRootByCanonicalVideoPath,
                fileSystem: fileSystem
            )

            guard let videoLink else { continue }
            let relPath: String?
            let reason: String

            switch companion.kind {
            case .subtitle, .vobsubSub, .vobsubIdx:
                let explicitLang = Self.nonEmptyTrimmed(companion.languageCode)
                let pairLang = companion.pairKey.flatMap { languageByPairKey[$0] }
                let resolvedLang: String
                if let explicitLang, explicitLang != "und" {
                    resolvedLang = explicitLang
                } else if let pairLang {
                    resolvedLang = pairLang
                } else {
                    let videoStem = videoLink.video.map { FileTaxonomy.fileStem(forFilename: $0.filename) }
                    resolvedLang = subtitleParser.parse(filename: companion.filename, videoStem: videoStem).combinedTag
                }
                relPath = activePathBuilder.subtitlePath(
                    videoProposedPath: videoLink.destinationRel,
                    languageTag: resolvedLang,
                    fileExtension: companion.fileExtension
                )
                reason = (companion.kind == .vobsubSub || companion.kind == .vobsubIdx)
                    ? "Keep VobSub subtitle pair with video"
                    : "Keep subtitle with video"

            case .artwork:
                if videoLink.isShowRootArtwork,
                   let showFolder = Self.showFolderRelativePath(from: videoLink.destinationRel) {
                    relPath = "\(showFolder)/\(companion.filename)"
                } else {
                    relPath = activePathBuilder.companionPath(
                        videoProposedPath: videoLink.destinationRel,
                        filename: companion.filename,
                        kind: .artwork
                    )
                }
                reason = "Keep companion artwork with title"

            case .nfo:
                relPath = activePathBuilder.companionPath(
                    videoProposedPath: videoLink.destinationRel,
                    filename: companion.filename,
                    kind: .nfo
                )
                reason = "Keep NFO metadata file with video"
            }

            guard let relPath else { continue }
            resolvedTargets.append(
                PlannedFileCandidate(
                    mediaItemID: companion.mediaItemID ?? videoLink.video?.id,
                    companionFileID: companion.id,
                    destinationRoot: videoLink.destinationRoot,
                    fromPath: companion.absolutePath,
                    relativePath: relPath,
                    reason: reason
                )
            )
        }

        // 5. Preflight containment, no-ops, case-only renames, intra-plan collisions, disk collisions, and directories.
        resolvedTargets.sort { lhs, rhs in
            if lhs.relativePath != rhs.relativePath {
                return lhs.relativePath < rhs.relativePath
            }
            return lhs.fromPath < rhs.fromPath
        }

        var claimedTargets: Set<String> = []
        var fileOperations: [PlanOperation] = []
        var directoriesToCreate: [String: Int64] = [:]

        for candidate in resolvedTargets {
            let destRoot = candidate.destinationRoot
            let destRootID = destRoot.id ?? 0
            let destRootPath = OrganiserPathUtilities.stripTrailingSlashes(destRoot.path)

            if candidate.relativePath.hasPrefix("/") {
                fileOperations.append(
                    PlanOperation(
                        sequenceNo: 0,
                        opKind: mode == .copy ? .copy : .move,
                        mediaItemID: candidate.mediaItemID,
                        companionFileID: candidate.companionFileID,
                        destinationRootID: destRootID,
                        fromPath: candidate.fromPath,
                        toPath: candidate.relativePath,
                        reason: candidate.reason,
                        isSelected: false,
                        collisionStatus: .outsideRoot,
                        collisionDetail: "Proposed relative path is absolute and outside destination root."
                    )
                )
                continue
            }

            let rawToPath = OrganiserPathUtilities.join(base: destRootPath, relative: candidate.relativePath)

            // Containment check (resolves symlinks and `..` segments before checking root boundary).
            guard fileSystem.isPath(rawToPath, containedWithin: destRootPath) else {
                fileOperations.append(
                    PlanOperation(
                        sequenceNo: 0,
                        opKind: mode == .copy ? .copy : .move,
                        mediaItemID: candidate.mediaItemID,
                        companionFileID: candidate.companionFileID,
                        destinationRootID: destRootID,
                        fromPath: candidate.fromPath,
                        toPath: rawToPath,
                        reason: candidate.reason,
                        isSelected: false,
                        collisionStatus: .outsideRoot,
                        collisionDetail: "Destination path escapes configured root '\(destRootPath)'."
                    )
                )
                continue
            }

            let toPath = rawToPath
            let fromPath = candidate.fromPath
            let fromDir = OrganiserPathUtilities.parentDirectory(of: fromPath)
            let toDir = OrganiserPathUtilities.parentDirectory(of: toPath)
            let fromName = OrganiserPathUtilities.lastComponent(of: fromPath)
            let toName = OrganiserPathUtilities.lastComponent(of: toPath)
            let canonFromDir = fileSystem.canonicalPath(forPath: fromDir)
            let canonToDir = fileSystem.canonicalPath(forPath: toDir)
            let canonRoot = fileSystem.canonicalPath(forPath: destRootPath)
            let canonFrom = fileSystem.canonicalPath(forPath: fromPath)
            let canonTo = fileSystem.canonicalPath(forPath: toPath)

            // Exact no-op check (idempotent re-plan returns an empty diff).
            let exactSameCanonical = (canonFrom == canonTo)
            let fromRelUnderRoot = OrganiserPathUtilities.relativePath(of: fromPath, fromRoot: destRootPath)
            let fromRelUnderCanonRoot = OrganiserPathUtilities.relativePath(of: fromPath, fromRoot: canonRoot)
            let caseDiffersInsideSameRoot =
                (canonFromDir == canonToDir)
                && (fromName != toName
                    || (fromPath.lowercased() == toPath.lowercased() && fromPath != toPath)
                    || (fromRelUnderRoot.lowercased() == candidate.relativePath.lowercased() && fromRelUnderRoot != candidate.relativePath)
                    || (fromRelUnderCanonRoot.lowercased() == candidate.relativePath.lowercased() && fromRelUnderCanonRoot != candidate.relativePath))

            if exactSameCanonical && !caseDiffersInsideSameRoot {
                continue
            }

            let isCaseOnlyChange =
                (canonFromDir.lowercased() == canonToDir.lowercased()
                    && fromName.lowercased() == toName.lowercased()
                    && fromName != toName)
                || (exactSameCanonical && caseDiffersInsideSameRoot)

            // Determine operation kind.
            let opKind: PlanOperationKind
            let opReason: String
            switch mode {
            case .copy:
                opKind = .copy
                opReason = candidate.reason
            case .move:
                let fromVol = try? volumeProvider.volumeID(forPath: fromPath)
                let toVol = try? volumeProvider.volumeID(forPath: toPath)
                if let fromVol, let toVol, fromVol != toVol {
                    opKind = .move
                    opReason = "\(candidate.reason) (cross-volume: copy, verify, remove source)"
                } else if canonFromDir == canonToDir || isCaseOnlyChange {
                    opKind = .rename
                    opReason = isCaseOnlyChange ? "\(candidate.reason) (case-only rename)" : candidate.reason
                } else {
                    opKind = .move
                    opReason = candidate.reason
                }
            }

            // Intra-plan target conflict & pre-existing disk collision checks.
            let claimKey = "\(canonToDir)/\(toName)"
            var collisionStatus: CollisionStatus = isCaseOnlyChange ? .caseOnlyRename : .none
            var collisionDetail: String? = isCaseOnlyChange ? "Case-only rename of the same file." : nil
            var isSelected = true

            if !claimedTargets.insert(claimKey).inserted {
                collisionStatus = .collision
                collisionDetail = "Another planned operation already targets this destination path."
                isSelected = false
            } else if let destID = fileSystem.lstatIdentity(atPath: toPath) {
                let srcID = fileSystem.lstatIdentity(atPath: fromPath)
                let sameIdentity = srcID.map { $0.device == destID.device && $0.inode == destID.inode } ?? false
                if sameIdentity && isCaseOnlyChange && mode == .move {
                    collisionStatus = .caseOnlyRename
                    collisionDetail = "Case-only rename of the same file."
                    isSelected = true
                } else if sameIdentity && mode == .copy {
                    collisionStatus = .collision
                    collisionDetail = "Destination already points to the same source file."
                    isSelected = false
                } else {
                    collisionStatus = .collision
                    collisionDetail = "Destination file already exists."
                    isSelected = false
                }
            }

            // Emit missing parent directory creation ops only for executable non-conflicting ops.
            if collisionStatus == .none || collisionStatus == .caseOnlyRename {
                var dirCursor = OrganiserPathUtilities.stripTrailingSlashes(toDir)
                while dirCursor != destRootPath
                    && dirCursor != canonRoot
                    && dirCursor != "/"
                    && fileSystem.isPath(dirCursor, containedWithin: destRootPath)
                    && !fileSystem.fileExists(atPath: dirCursor) {
                    directoriesToCreate[dirCursor] = destRootID
                    let parent = OrganiserPathUtilities.parentDirectory(of: dirCursor)
                    if parent == dirCursor { break }
                    dirCursor = parent
                }
            }

            fileOperations.append(
                PlanOperation(
                    sequenceNo: 0,
                    opKind: opKind,
                    mediaItemID: candidate.mediaItemID,
                    companionFileID: candidate.companionFileID,
                    destinationRootID: destRootID,
                    fromPath: fromPath,
                    toPath: toPath,
                    reason: opReason,
                    isSelected: isSelected,
                    collisionStatus: collisionStatus,
                    collisionDetail: collisionDetail
                )
            )
        }

        // Order: createDirectory ops first (shallowest to deepest), then file ops.
        let sortedDirs = directoriesToCreate.sorted { lhs, rhs in
            let leftDepth = OrganiserPathUtilities.componentCount(of: lhs.key)
            let rightDepth = OrganiserPathUtilities.componentCount(of: rhs.key)
            if leftDepth != rightDepth {
                return leftDepth < rightDepth
            }
            return lhs.key < rhs.key
        }

        var orderedOperations: [PlanOperation] = []
        orderedOperations.reserveCapacity(sortedDirs.count + fileOperations.count)
        var sequenceNo = 1

        for (dirPath, rootID) in sortedDirs {
            orderedOperations.append(
                PlanOperation(
                    sequenceNo: sequenceNo,
                    opKind: .createDirectory,
                    destinationRootID: rootID,
                    fromPath: nil,
                    toPath: dirPath,
                    reason: "Create destination folder",
                    isSelected: true,
                    collisionStatus: .none
                )
            )
            sequenceNo += 1
        }

        for var op in fileOperations {
            op.sequenceNo = sequenceNo
            orderedOperations.append(op)
            sequenceNo += 1
        }

        return OrganisePlan(
            mode: mode,
            isDryRun: true,
            status: .draft,
            operations: orderedOperations
        )
    }

    // MARK: - Helpers

    private static func acceptedMatch(
        for item: MediaItem,
        matchesByItemID: [Int64: ItemMatchRecord],
        expectedType: String
    ) -> ItemMatchRecord? {
        guard let id = item.id,
              let match = matchesByItemID[id],
              acceptedMatchStatuses.contains(match.matchStatus),
              match.tmdbMediaType == expectedType else {
            return nil
        }
        return match
    }

    private static func confirmedEpisodeTitles(from rawTitle: String?, episodeRange: ClosedRange<Int>?) -> [String]? {
        guard let trimmed = nonEmptyTrimmed(rawTitle), let episodeRange else {
            return nil
        }
        if episodeRange.lowerBound == episodeRange.upperBound {
            return [trimmed]
        }
        let expectedCount = episodeRange.upperBound - episodeRange.lowerBound + 1
        let parts = trimmed.components(separatedBy: " & ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.count == expectedCount ? parts : nil
    }

    private static func resolveParentMovieCanonicalPath(
        for extra: MediaItem,
        canonExtraPath: String,
        canonicalParentMap: [String: String],
        allVideosByID: [Int64: MediaItem],
        allVideosByCanonicalPath: [String: MediaItem],
        moviesByCanonicalDir: [String: [MediaItem]],
        fileSystem: FileSystemProtocol
    ) -> String? {
        if let mapped = canonicalParentMap[canonExtraPath],
           allVideosByCanonicalPath[mapped]?.classification == .movie {
            return mapped
        }
        if let parentID = extra.parentItemID,
           let parent = allVideosByID[parentID],
           parent.classification == .movie {
            return fileSystem.canonicalPath(forPath: parent.absolutePath)
        }

        let extraDir = OrganiserPathUtilities.parentDirectory(of: extra.absolutePath)
        let extraDirName = OrganiserPathUtilities.lastComponent(of: extraDir)
        let searchDir = ExtraType.fromSubfolderName(extraDirName) != nil
            ? OrganiserPathUtilities.parentDirectory(of: extraDir)
            : extraDir
        let canonSearchDir = fileSystem.canonicalPath(forPath: searchDir)
        guard let candidates = moviesByCanonicalDir[canonSearchDir], !candidates.isEmpty else {
            return nil
        }

        let distinctKeys = Set(candidates.compactMap { movie -> MovieGroupKey? in
            guard let title = movie.parsedTitle, let year = movie.parsedYear else { return nil }
            return MovieGroupKey(normalizedTitle: normaliseGroupTitle(title), year: year)
        })
        if candidates.count == 1 || distinctKeys.count == 1 {
            return fileSystem.canonicalPath(forPath: candidates[0].absolutePath)
        }

        let extraStem = FileTaxonomy.fileStem(forFilename: extra.filename).lowercased()
        let best = candidates
            .map { ($0, FileTaxonomy.fileStem(forFilename: $0.filename).lowercased()) }
            .filter { extraStem.hasPrefix($0.1) }
            .max(by: { $0.1.count < $1.1.count })
        return best.map { fileSystem.canonicalPath(forPath: $0.0.absolutePath) }
    }

    private static func resolveCompanionVideo(
        companion: CompanionFile,
        allVideosByID: [Int64: MediaItem],
        eligibleVideosByCanonicalDir: [String: [MediaItem]],
        destinationRelByVideoID: [Int64: String],
        destinationRelByCanonicalVideoPath: [String: String],
        destinationRootByVideoID: [Int64: LibraryRoot],
        destinationRootByCanonicalVideoPath: [String: LibraryRoot],
        fileSystem: FileSystemProtocol
    ) -> CompanionVideoLink? {
        if let mediaItemID = companion.mediaItemID,
           let destRel = destinationRelByVideoID[mediaItemID],
           let destRoot = destinationRootByVideoID[mediaItemID] {
            return CompanionVideoLink(
                video: allVideosByID[mediaItemID],
                destinationRel: destRel,
                destinationRoot: destRoot,
                isShowRootArtwork: isShowRootArtwork(
                    companionPath: companion.absolutePath,
                    videoPath: allVideosByID[mediaItemID]?.absolutePath,
                    fileSystem: fileSystem
                )
            )
        }

        let companionDir = fileSystem.canonicalPath(forPath: OrganiserPathUtilities.parentDirectory(of: companion.absolutePath))
        let sameDirVideos = eligibleVideosByCanonicalDir[companionDir] ?? []
        if !sameDirVideos.isEmpty {
            let companionStem = FileTaxonomy.fileStem(forFilename: companion.filename).lowercased()
            let matchedVideo: MediaItem?
            if companion.kind == .artwork {
                matchedVideo = sameDirVideos.first(where: { $0.classification == .movie }) ?? sameDirVideos.first
            } else {
                let prefixMatch = sameDirVideos
                    .filter { companionStem.hasPrefix(FileTaxonomy.fileStem(forFilename: $0.filename).lowercased()) }
                    .max(by: { $0.filename.count < $1.filename.count })
                matchedVideo = prefixMatch ?? (sameDirVideos.count == 1 ? sameDirVideos.first : nil)
            }

            if let matchedVideo {
                let canonVideo = fileSystem.canonicalPath(forPath: matchedVideo.absolutePath)
                if let destRel = destinationRelByCanonicalVideoPath[canonVideo],
                   let destRoot = destinationRootByCanonicalVideoPath[canonVideo] {
                    return CompanionVideoLink(
                        video: matchedVideo,
                        destinationRel: destRel,
                        destinationRoot: destRoot,
                        isShowRootArtwork: false
                    )
                }
            }
        }

        // Check child season folders for TV show-root artwork (`Show/poster.jpg` with `Show/Season 01/...`).
        if companion.kind == .artwork {
            for (videoDir, videos) in eligibleVideosByCanonicalDir.sorted(by: { $0.key < $1.key }) {
                let parentOfVideoDir = fileSystem.canonicalPath(forPath: OrganiserPathUtilities.parentDirectory(of: videoDir))
                if parentOfVideoDir == companionDir,
                   let tvVideo = videos.first(where: { $0.classification == .tvEpisode }) {
                    let canonVideo = fileSystem.canonicalPath(forPath: tvVideo.absolutePath)
                    if let destRel = destinationRelByCanonicalVideoPath[canonVideo],
                       let destRoot = destinationRootByCanonicalVideoPath[canonVideo] {
                        return CompanionVideoLink(
                            video: tvVideo,
                            destinationRel: destRel,
                            destinationRoot: destRoot,
                            isShowRootArtwork: true
                        )
                    }
                }
            }
        }

        return nil
    }

    private static func isShowRootArtwork(
        companionPath: String,
        videoPath: String?,
        fileSystem: FileSystemProtocol
    ) -> Bool {
        guard let videoPath else { return false }
        let compDir = fileSystem.canonicalPath(forPath: OrganiserPathUtilities.parentDirectory(of: companionPath))
        let vidDir = fileSystem.canonicalPath(forPath: OrganiserPathUtilities.parentDirectory(of: videoPath))
        return fileSystem.canonicalPath(forPath: OrganiserPathUtilities.parentDirectory(of: vidDir)) == compDir
    }

    private static func showFolderRelativePath(from videoProposedPath: String) -> String? {
        let components = videoProposedPath.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count >= 3 else { return nil }
        return String(components[0])
    }

    private static func versionSignature(for item: MediaItem) -> VersionSignature {
        VersionSignature(
            resolution: (item.effectiveResolution ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            source: (item.parsedSource ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            videoCodec: ((item.videoCodec ?? item.parsedVideoCodec) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )
    }

    private static func normaliseGroupTitle(_ title: String) -> String {
        title
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct PlannedFileCandidate {
    let mediaItemID: Int64?
    let companionFileID: Int64?
    let destinationRoot: LibraryRoot
    let fromPath: String
    let relativePath: String
    let reason: String
}

private struct ResolvedMovieInput {
    let item: MediaItem
    let title: String
    let year: Int
    let tmdbID: Int?
    let matchUsed: Bool
}

private struct ResolvedTVInput {
    let item: MediaItem
    let showTitle: String
    let showYear: Int?
    let tmdbID: Int?
    let season: Int?
    let episodeStart: Int?
    let episodeEnd: Int?
    let confirmedEpisodeTitle: String?
    let matchUsed: Bool
}

private struct CompanionVideoLink {
    let video: MediaItem?
    let destinationRel: String
    let destinationRoot: LibraryRoot
    let isShowRootArtwork: Bool
}

private struct MovieGroupKey: Hashable, Comparable {
    let normalizedTitle: String
    let year: Int

    static func < (lhs: MovieGroupKey, rhs: MovieGroupKey) -> Bool {
        if lhs.normalizedTitle != rhs.normalizedTitle {
            return lhs.normalizedTitle < rhs.normalizedTitle
        }
        return lhs.year < rhs.year
    }
}

private struct TVGroupKey: Hashable, Comparable {
    let normalizedShowTitle: String
    let year: Int?
    let season: Int?
    let episodeStart: Int?
    let episodeEnd: Int?
    let airDate: String?

    static func < (lhs: TVGroupKey, rhs: TVGroupKey) -> Bool {
        if lhs.normalizedShowTitle != rhs.normalizedShowTitle { return lhs.normalizedShowTitle < rhs.normalizedShowTitle }
        if (lhs.year ?? -1) != (rhs.year ?? -1) { return (lhs.year ?? -1) < (rhs.year ?? -1) }
        if (lhs.season ?? -1) != (rhs.season ?? -1) { return (lhs.season ?? -1) < (rhs.season ?? -1) }
        if (lhs.episodeStart ?? -1) != (rhs.episodeStart ?? -1) { return (lhs.episodeStart ?? -1) < (rhs.episodeStart ?? -1) }
        if (lhs.episodeEnd ?? -1) != (rhs.episodeEnd ?? -1) { return (lhs.episodeEnd ?? -1) < (rhs.episodeEnd ?? -1) }
        return (lhs.airDate ?? "") < (rhs.airDate ?? "")
    }
}

private struct VersionSignature: Hashable {
    let resolution: String
    let source: String
    let videoCodec: String
}
