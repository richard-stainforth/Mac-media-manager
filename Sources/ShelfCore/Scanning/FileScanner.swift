import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Result of a read-only recursive scan across one or more configured library roots.
public struct ScanResult: Sendable, Equatable {
    public var items: [MediaItem]
    public var companions: [CompanionFile]
    /// Maps an extra video's canonical `absolutePath` to its parent movie's canonical `absolutePath`.
    public var parentPathByExtraPath: [String: String]
    public var ffprobeAvailable: Bool
    public var ffprobeHint: String?
    public var skippedIgnoredCount: Int
    public var errors: [String]

    public init(
        items: [MediaItem] = [],
        companions: [CompanionFile] = [],
        parentPathByExtraPath: [String: String] = [:],
        ffprobeAvailable: Bool = false,
        ffprobeHint: String? = nil,
        skippedIgnoredCount: Int = 0,
        errors: [String] = []
    ) {
        self.items = items
        self.companions = companions
        self.parentPathByExtraPath = parentPathByExtraPath
        self.ffprobeAvailable = ffprobeAvailable
        self.ffprobeHint = ffprobeHint
        self.skippedIgnoredCount = skippedIgnoredCount
        self.errors = errors
    }
}

/// Read-only recursive media scanner handling ignore rules, symlink safety, overlapping roots,
/// optional `ffprobe` inspection, classification, companion binding, and Plex path previews.
public struct FileScanner: Sendable {
    public let minimumFeatureSizeBytes: Int64
    public let writeTMDBID: Bool
    public let ffprobeService: FFprobeService?
    public let classifier: VideoClassifier
    public let subtitleParser: SubtitleLanguageParser
    public let pathBuilder: PlexPathBuilder

    public init(
        minimumFeatureSizeBytes: Int64 = AppSettings.defaultMinimumFeatureSizeBytes,
        writeTMDBID: Bool = true,
        ffprobeService: FFprobeService? = nil,
        classifier: VideoClassifier? = nil,
        subtitleParser: SubtitleLanguageParser = SubtitleLanguageParser(),
        pathBuilder: PlexPathBuilder? = nil
    ) {
        self.minimumFeatureSizeBytes = minimumFeatureSizeBytes
        self.writeTMDBID = writeTMDBID
        self.ffprobeService = ffprobeService
        self.classifier = classifier ?? VideoClassifier(minimumFeatureSizeBytes: minimumFeatureSizeBytes)
        self.subtitleParser = subtitleParser
        self.pathBuilder = pathBuilder ?? PlexPathBuilder(writeTMDBID: writeTMDBID)
    }

    public func scan(roots: [LibraryRoot], runProbe: Bool = true) async throws -> ScanResult {
        try Task.checkCancellation()

        let activeFFprobe = ffprobeService ?? FFprobeService(executablePath: FFprobeLocator().locate())
        let ffprobeAvailable = activeFFprobe.isAvailable
        let ffprobeHint: String? = ffprobeAvailable ? nil : FFprobeLocator.missingSetupHint
        let scanTimestamp = Date()

        var errors: [String] = []
        var skippedIgnoredPaths: Set<String> = []
        var discoveredByPath: [String: DiscoveredFile] = [:]
        var normalizedRoots: [NormalizedRoot] = []

        for root in roots {
            try Task.checkCancellation()
            let canonicalRoot = Self.canonicalPath(of: root.path)
            guard let rootStat = Self.statPath(canonicalRoot, followSymlinks: true), rootStat.isDirectory else {
                errors.append("Root directory unavailable: \(root.path)")
                continue
            }
            normalizedRoots.append(
                NormalizedRoot(
                    root: root,
                    canonicalPath: canonicalRoot,
                    pathComponentsCount: Self.componentCount(of: canonicalRoot)
                )
            )
        }

        // Deterministic traversal order across roots.
        normalizedRoots.sort { lhs, rhs in
            if lhs.canonicalPath != rhs.canonicalPath {
                return lhs.canonicalPath < rhs.canonicalPath
            }
            if lhs.root.role.rawValue != rhs.root.role.rawValue {
                return lhs.root.role.rawValue < rhs.root.role.rawValue
            }
            return (lhs.root.id ?? 0) < (rhs.root.id ?? 0)
        }

        // Walk each root with cycle- and root-escape-safe symlink handling.
        for normalizedRoot in normalizedRoots {
            try Task.checkCancellation()
            let rootPath = normalizedRoot.canonicalPath
            var visitedDirs: Set<DirectoryID> = []
            var stack: [String] = [rootPath]

            while let currentDir = stack.popLast() {
                try Task.checkCancellation()

                guard let dirStat = Self.statPath(currentDir, followSymlinks: true), dirStat.isDirectory else {
                    errors.append("Unable to inspect directory: \(currentDir)")
                    continue
                }

                let dirID = DirectoryID(device: dirStat.device, inode: dirStat.inode)
                guard visitedDirs.insert(dirID).inserted else {
                    continue
                }

                let entries: [String]
                do {
                    entries = try FileManager.default.contentsOfDirectory(atPath: currentDir).sorted()
                } catch {
                    errors.append("Unable to read directory \(currentDir): \(error.localizedDescription)")
                    continue
                }

                var subdirectoriesToPush: [String] = []
                for entry in entries {
                    try Task.checkCancellation()
                    let entryPath = (currentDir as NSString).appendingPathComponent(entry)

                    guard let entryStat = Self.statPath(entryPath, followSymlinks: false) else {
                        errors.append("Unable to stat entry: \(entryPath)")
                        continue
                    }

                    if entryStat.isSymlink {
                        guard let resolvedTarget = Self.realpathIfExists(entryPath) else {
                            errors.append("Skipped broken symlink: \(entryPath)")
                            continue
                        }
                        guard Self.isPath(resolvedTarget, insideRoot: rootPath) else {
                            // Never follow symlinks escaping the configured root.
                            continue
                        }
                        guard let targetStat = Self.statPath(resolvedTarget, followSymlinks: true) else {
                            errors.append("Unable to stat symlink target: \(resolvedTarget)")
                            continue
                        }

                        if targetStat.isDirectory {
                            let targetName = (resolvedTarget as NSString).lastPathComponent
                            if IgnoreRules.shouldPruneDirectory(named: entry)
                                || IgnoreRules.shouldPruneDirectory(named: targetName) {
                                continue
                            }
                            let targetDirID = DirectoryID(device: targetStat.device, inode: targetStat.inode)
                            if !visitedDirs.contains(targetDirID) {
                                subdirectoriesToPush.append(resolvedTarget)
                            }
                        } else if targetStat.isRegularFile {
                            let targetName = (resolvedTarget as NSString).lastPathComponent
                            if IgnoreRules.shouldIgnoreFile(named: entry)
                                || IgnoreRules.shouldIgnoreFile(named: targetName) {
                                skippedIgnoredPaths.insert(resolvedTarget)
                                continue
                            }
                            let parentDir = Self.normalizePath((resolvedTarget as NSString).deletingLastPathComponent)
                            Self.recordFile(
                                canonicalPath: resolvedTarget,
                                filename: targetName,
                                parentDirectoryPath: parentDir,
                                stat: targetStat,
                                into: &discoveredByPath
                            )
                        }
                    } else if entryStat.isDirectory {
                        if IgnoreRules.shouldPruneDirectory(named: entry) {
                            continue
                        }
                        let canonicalChild = Self.normalizePath(entryPath)
                        subdirectoriesToPush.append(canonicalChild)
                    } else if entryStat.isRegularFile {
                        if IgnoreRules.shouldIgnoreFile(named: entry) {
                            skippedIgnoredPaths.insert(Self.normalizePath(entryPath))
                            continue
                        }
                        let canonicalFile = Self.normalizePath(entryPath)
                        Self.recordFile(
                            canonicalPath: canonicalFile,
                            filename: entry,
                            parentDirectoryPath: currentDir,
                            stat: entryStat,
                            into: &discoveredByPath
                        )
                    }
                }

                // Push in reverse order so DFS visits sorted entries first-to-last.
                for child in subdirectoriesToPush.reversed() {
                    stack.append(child)
                }
            }
        }

        let sortedFiles = discoveredByPath.values.sorted { $0.absolutePath < $1.absolutePath }

        // Pass 1: Determine directories containing videos directly (plus qualifying artwork folders).
        var directVideoDirs: Set<String> = []
        var childDirsByParent: [String: Set<String>] = [:]
        for file in sortedFiles {
            let ext = FileTaxonomy.fileExtension(forFilename: file.filename)
            if FileTaxonomy.videoExtensions.contains(ext) {
                directVideoDirs.insert(file.parentDirectoryPath)
                let parentOfDir = Self.normalizePath((file.parentDirectoryPath as NSString).deletingLastPathComponent)
                if parentOfDir != file.parentDirectoryPath {
                    childDirsByParent[parentOfDir, default: []].insert(file.parentDirectoryPath)
                }
            }
        }

        let rootPaths = Set(normalizedRoots.map(\.canonicalPath))

        // Pass 2: Classify every file, probing videos when enabled and available.
        var mediaItems: [MediaItem] = []
        var companionCandidates: [CompanionCandidate] = []
        var videoItemsByDir: [String: [Int]] = [:]

        for file in sortedFiles {
            try Task.checkCancellation()

            let hasVideoContext = Self.hasSiblingOrFolderVideo(
                forDirectory: file.parentDirectoryPath,
                directVideoDirs: directVideoDirs,
                childVideoDirsByParent: childDirsByParent,
                rootPaths: rootPaths
            )
            let category = FileTaxonomy.category(
                forFilename: file.filename,
                hasSiblingOrFolderVideo: hasVideoContext
            )

            guard category != .other else { continue }

            guard let match = Self.preferredRoot(forAbsolutePath: file.absolutePath, among: normalizedRoots) else {
                continue
            }
            let rootID = match.preferred.root.id ?? 0
            let relativePath = Self.relativePath(of: file.absolutePath, fromRoot: match.preferred.canonicalPath)
            let fileExtension = FileTaxonomy.fileExtension(forFilename: file.filename)

            switch category {
            case .video:
                var probeResult: ProbeResult?
                var probeError: String?
                if runProbe && ffprobeAvailable {
                    do {
                        probeResult = try await activeFFprobe.probe(filePath: file.absolutePath)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        probeError = String(describing: error)
                    }
                }

                let parentDirName = (file.parentDirectoryPath as NSString).lastPathComponent
                let classified = classifier.classify(
                    filename: file.filename,
                    parentDirectoryName: parentDirName,
                    fileSize: file.fileSize,
                    probe: probeResult
                )
                let meta = classified.metadata
                let item = MediaItem(
                    rootID: rootID,
                    absolutePath: file.absolutePath,
                    relativePath: relativePath,
                    filename: file.filename,
                    fileExtension: fileExtension,
                    category: .video,
                    classification: classified.classification,
                    reviewStatus: classified.reviewStatus,
                    reviewReason: meta.reviewReason,
                    fileSize: file.fileSize,
                    mtimeNs: file.mtimeNs,
                    volumeID: file.volumeID,
                    fileIdentifier: file.fileIdentifier,
                    durationSeconds: probeResult?.durationSeconds,
                    width: probeResult?.width,
                    height: probeResult?.height,
                    resolutionTier: probeResult?.resolutionTier,
                    videoCodec: probeResult?.videoCodec,
                    audioCodec: probeResult?.audioCodec,
                    probeError: probeError,
                    parsedTitle: meta.displayTitle,
                    parsedYear: meta.year,
                    parsedSeason: meta.season,
                    parsedEpisodeStart: meta.episodeRange?.lowerBound,
                    parsedEpisodeEnd: meta.episodeRange?.upperBound,
                    parsedAbsoluteEp: meta.absoluteEpisode,
                    parsedAirDate: meta.airDate,
                    parsedEpTitleHint: meta.episodeTitleHint,
                    parsedPartIndex: meta.partIndex,
                    parsedEdition: meta.edition,
                    parsedTMDBID: meta.existingTMDBID,
                    parsedExtraType: meta.extraType,
                    parsedExtraTitle: meta.extraTitle,
                    parsedResolution: meta.parsedResolution,
                    parsedSource: meta.source,
                    parsedVideoCodec: meta.videoCodec,
                    parsedAudioCodec: meta.audioCodec,
                    parsedHDR: meta.hdr,
                    parsedReleaseGroup: meta.releaseGroup,
                    proposedPath: nil,
                    lastSeenAt: scanTimestamp,
                    createdAt: scanTimestamp,
                    updatedAt: scanTimestamp,
                    coveringRoles: match.coveringRoles
                )
                let index = mediaItems.count
                mediaItems.append(item)
                videoItemsByDir[file.parentDirectoryPath, default: []].append(index)

            case .packed:
                mediaItems.append(
                    MediaItem(
                        rootID: rootID,
                        absolutePath: file.absolutePath,
                        relativePath: relativePath,
                        filename: file.filename,
                        fileExtension: fileExtension,
                        category: .packed,
                        classification: nil,
                        reviewStatus: .flagged,
                        reviewReason: "packed — not renamed",
                        fileSize: file.fileSize,
                        mtimeNs: file.mtimeNs,
                        volumeID: file.volumeID,
                        fileIdentifier: file.fileIdentifier,
                        proposedPath: nil,
                        lastSeenAt: scanTimestamp,
                        createdAt: scanTimestamp,
                        updatedAt: scanTimestamp,
                        coveringRoles: match.coveringRoles
                    )
                )

            case .music, .audiobook, .photo:
                mediaItems.append(
                    MediaItem(
                        rootID: rootID,
                        absolutePath: file.absolutePath,
                        relativePath: relativePath,
                        filename: file.filename,
                        fileExtension: fileExtension,
                        category: category,
                        classification: nil,
                        reviewStatus: .ignored,
                        reviewReason: nil,
                        fileSize: file.fileSize,
                        mtimeNs: file.mtimeNs,
                        volumeID: file.volumeID,
                        fileIdentifier: file.fileIdentifier,
                        proposedPath: nil,
                        lastSeenAt: scanTimestamp,
                        createdAt: scanTimestamp,
                        updatedAt: scanTimestamp,
                        coveringRoles: match.coveringRoles
                    )
                )

            case .subtitle, .nfo, .artwork:
                let kind: CompanionKind
                switch category {
                case .subtitle:
                    if fileExtension == "sub" {
                        kind = .vobsubSub
                    } else if fileExtension == "idx" {
                        kind = .vobsubIdx
                    } else {
                        kind = .subtitle
                    }
                case .nfo:
                    kind = .nfo
                case .artwork:
                    kind = .artwork
                default:
                    continue
                }
                companionCandidates.append(
                    CompanionCandidate(
                        file: file,
                        rootID: rootID,
                        fileExtension: fileExtension,
                        kind: kind
                    )
                )

            case .other:
                continue
            }
        }

        // Pass 3: Link extras to parent movies and compute Plex proposed paths.
        var parentPathByExtraPath: [String: String] = [:]
        var movieFolderPathByIndex: [Int: String] = [:]
        var movieFolderVersionCountByIndex: [Int: Int] = [:]

        // Link extras to parent movie items (same dir or grandparent dir for Plex extra subfolders).
        for index in mediaItems.indices where mediaItems[index].classification == .extra {
            let extra = mediaItems[index]
            let extraDir = Self.normalizePath((extra.absolutePath as NSString).deletingLastPathComponent)
            let extraDirName = (extraDir as NSString).lastPathComponent
            let isInExtraSubfolder = ExtraType.fromSubfolderName(extraDirName) != nil
            let searchDir = isInExtraSubfolder
                ? Self.normalizePath((extraDir as NSString).deletingLastPathComponent)
                : extraDir

            guard let candidateIndices = videoItemsByDir[searchDir] else { continue }
            let movieIndices = candidateIndices.filter { mediaItems[$0].classification == .movie }
            guard !movieIndices.isEmpty else { continue }

            let distinctMovieKeys = Set(movieIndices.compactMap { idx -> MovieGroupKey? in
                guard let title = mediaItems[idx].parsedTitle,
                      let year = mediaItems[idx].parsedYear
                else {
                    return nil
                }
                return MovieGroupKey(
                    normalizedTitle: Self.normaliseGroupTitle(title),
                    year: year
                )
            })

            let parentIndex: Int?
            if movieIndices.count == 1 || distinctMovieKeys.count == 1 {
                parentIndex = movieIndices.first
            } else {
                parentIndex = Self.bestStemPrefixMatch(
                    companionFilename: extra.filename,
                    candidateIndices: movieIndices,
                    items: mediaItems
                )
            }

            if let parentIndex {
                parentPathByExtraPath[extra.absolutePath] = mediaItems[parentIndex].absolutePath
            }
        }

        // Compute movie proposed paths with multi-cut edition & version grouping.
        var movieGroups: [MovieGroupKey: [Int]] = [:]
        for index in mediaItems.indices where mediaItems[index].classification == .movie {
            let item = mediaItems[index]
            guard let title = item.parsedTitle, !title.trimmingCharacters(in: .whitespaces).isEmpty else {
                continue
            }
            guard let year = item.parsedYear else {
                let result = pathBuilder.moviePath(
                    context: MovieLayoutContext(
                        title: title,
                        year: nil,
                        fileExtension: item.fileExtension,
                        tmdbID: item.parsedTMDBID,
                        edition: item.parsedEdition,
                        partIndex: item.parsedPartIndex,
                        resolution: item.effectiveResolution,
                        source: item.parsedSource,
                        videoCodec: item.videoCodec ?? item.parsedVideoCodec
                    )
                )
                mediaItems[index].proposedPath = result.relativePath
                if result.needsReview && mediaItems[index].reviewStatus == .ready {
                    mediaItems[index].reviewStatus = .needsReview
                    mediaItems[index].reviewReason = mediaItems[index].reviewReason ?? result.reviewReason
                }
                continue
            }
            let key = MovieGroupKey(normalizedTitle: Self.normaliseGroupTitle(title), year: year)
            movieGroups[key, default: []].append(index)
        }

        for (_, indices) in movieGroups {
            let distinctEditions = Set(indices.map { idx in
                (mediaItems[idx].parsedEdition ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            })
            let distinctEditionCount = max(1, distinctEditions.count)

            var folderBuckets: [String: [Int]] = [:]
            for idx in indices {
                let normalizedEdition = (mediaItems[idx].parsedEdition ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let bucketKey = distinctEditionCount > 1 ? normalizedEdition : ""
                folderBuckets[bucketKey, default: []].append(idx)
            }

            for (_, bucketIndices) in folderBuckets {
                let versionSignatures = bucketIndices.map { idx in
                    Self.versionSignature(for: mediaItems[idx])
                }
                let uniqueVersionCount = max(1, Set(versionSignatures).count)
                let needsVersionSuffix = uniqueVersionCount > 1

                var countsByResolution: [String: Set<VersionSignature>] = [:]
                for (idx, sig) in zip(bucketIndices, versionSignatures) {
                    let resKey = (mediaItems[idx].effectiveResolution ?? "").lowercased()
                    countsByResolution[resKey, default: []].insert(sig)
                }

                for idx in bucketIndices {
                    let item = mediaItems[idx]
                    let resKey = (item.effectiveResolution ?? "").lowercased()
                    let disambiguate = needsVersionSuffix && (countsByResolution[resKey]?.count ?? 0) > 1
                    let result = pathBuilder.moviePath(
                        context: MovieLayoutContext(
                            title: item.parsedTitle ?? "",
                            year: item.parsedYear,
                            fileExtension: item.fileExtension,
                            tmdbID: item.parsedTMDBID,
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
                    mediaItems[idx].proposedPath = result.relativePath
                    if let folderPath = result.folderRelativePath {
                        movieFolderPathByIndex[idx] = folderPath
                    }
                    movieFolderVersionCountByIndex[idx] = uniqueVersionCount
                    if result.needsReview && mediaItems[idx].reviewStatus == .ready {
                        mediaItems[idx].reviewStatus = .needsReview
                        mediaItems[idx].reviewReason = mediaItems[idx].reviewReason ?? result.reviewReason
                    }
                }
            }
        }

        // Compute extra proposed paths from their linked parent movie folder & version count.
        var indexByPath: [String: Int] = [:]
        for index in mediaItems.indices {
            indexByPath[mediaItems[index].absolutePath] = index
        }

        for index in mediaItems.indices where mediaItems[index].classification == .extra {
            let extra = mediaItems[index]
            guard let parentPath = parentPathByExtraPath[extra.absolutePath],
                  let parentIndex = indexByPath[parentPath],
                  let movieFolderPath = movieFolderPathByIndex[parentIndex],
                  let extraType = extra.parsedExtraType
            else {
                mediaItems[index].proposedPath = nil
                if mediaItems[index].reviewStatus == .ready {
                    mediaItems[index].reviewStatus = .needsReview
                    mediaItems[index].reviewReason = mediaItems[index].reviewReason
                        ?? "No parent movie with a proposed folder was found for this extra."
                }
                continue
            }

            let extraTitle = extra.parsedExtraTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedExtraTitle = (extraTitle?.isEmpty == false ? extraTitle! : FileTaxonomy.fileStem(forFilename: extra.filename))
            let folderVersionCount = movieFolderVersionCountByIndex[parentIndex] ?? 1
            let result = pathBuilder.extraPath(
                context: ExtraLayoutContext(
                    movieFolderPath: movieFolderPath,
                    extraTitle: resolvedExtraTitle,
                    extraType: extraType,
                    fileExtension: extra.fileExtension,
                    movieFolderVersionCount: folderVersionCount
                )
            )
            mediaItems[index].proposedPath = result.relativePath
            if result.needsReview && mediaItems[index].reviewStatus == .ready {
                mediaItems[index].reviewStatus = .needsReview
                mediaItems[index].reviewReason = mediaItems[index].reviewReason ?? result.reviewReason
            }
        }

        // Compute TV episode proposed paths (confirmedEpisodeTitles is always nil in Phase 1).
        var tvGroups: [TVEpisodeGroupKey: [Int]] = [:]
        for index in mediaItems.indices where mediaItems[index].classification == .tvEpisode {
            let item = mediaItems[index]
            guard let showTitle = item.parsedTitle, !showTitle.trimmingCharacters(in: .whitespaces).isEmpty else {
                continue
            }
            let key = TVEpisodeGroupKey(
                normalizedShowTitle: Self.normaliseGroupTitle(showTitle),
                year: item.parsedYear,
                season: item.parsedSeason,
                episodeStart: item.parsedEpisodeStart,
                episodeEnd: item.parsedEpisodeEnd,
                airDate: item.parsedAirDate
            )
            tvGroups[key, default: []].append(index)
        }

        for (_, indices) in tvGroups {
            let versionSignatures = indices.map { Self.versionSignature(for: mediaItems[$0]) }
            let uniqueVersionCount = max(1, Set(versionSignatures).count)
            let needsVersionSuffix = uniqueVersionCount > 1

            var countsByResolution: [String: Set<VersionSignature>] = [:]
            for (idx, sig) in zip(indices, versionSignatures) {
                let resKey = (mediaItems[idx].effectiveResolution ?? "").lowercased()
                countsByResolution[resKey, default: []].insert(sig)
            }

            for idx in indices {
                let item = mediaItems[idx]
                let episodeRange: ClosedRange<Int>? = item.parsedEpisodeStart.map { start in
                    start...max(start, item.parsedEpisodeEnd ?? start)
                }
                let resKey = (item.effectiveResolution ?? "").lowercased()
                let disambiguate = needsVersionSuffix && (countsByResolution[resKey]?.count ?? 0) > 1
                let result = pathBuilder.tvEpisodePath(
                    context: TVEpisodeLayoutContext(
                        showTitle: item.parsedTitle ?? "",
                        showYear: item.parsedYear,
                        tmdbID: item.parsedTMDBID,
                        season: item.parsedSeason,
                        episodeRange: episodeRange,
                        airDate: item.parsedAirDate,
                        confirmedEpisodeTitles: nil,
                        fileExtension: item.fileExtension,
                        resolution: item.effectiveResolution,
                        source: item.parsedSource,
                        videoCodec: item.videoCodec ?? item.parsedVideoCodec,
                        needsVersionSuffix: needsVersionSuffix,
                        disambiguateWithSourceOrCodec: disambiguate
                    )
                )
                mediaItems[idx].proposedPath = result.relativePath
                if result.needsReview && mediaItems[idx].reviewStatus == .ready {
                    mediaItems[idx].reviewStatus = .needsReview
                    mediaItems[idx].reviewReason = mediaItems[idx].reviewReason ?? result.reviewReason
                }
            }
        }

        // Pass 4: Bind companion subtitles, VobSub pairs, artwork, and NFO files.
        var companions: [CompanionFile] = []
        for candidate in companionCandidates {
            let file = candidate.file
            let dir = file.parentDirectoryPath
            let sameDirVideoIndices = videoItemsByDir[dir] ?? []
            let pairKey: String? = (candidate.kind == .vobsubSub || candidate.kind == .vobsubIdx)
                ? "\(dir)|\(FileTaxonomy.fileStem(forFilename: file.filename).lowercased())"
                : nil

            switch candidate.kind {
            case .subtitle, .vobsubSub, .vobsubIdx:
                let matchedIndex = Self.matchVideoForSubtitle(
                    companionFilename: file.filename,
                    sameDirVideoIndices: sameDirVideoIndices,
                    items: mediaItems
                )
                let matchedVideo = matchedIndex.map { mediaItems[$0] }
                let matchedVideoStem = matchedVideo.map { FileTaxonomy.fileStem(forFilename: $0.filename) }
                let parsedLanguage = subtitleParser.parse(
                    filename: file.filename,
                    videoStem: matchedVideoStem
                )
                let proposedPath: String?
                if let videoProposedPath = matchedVideo?.proposedPath {
                    proposedPath = pathBuilder.subtitlePath(
                        videoProposedPath: videoProposedPath,
                        languageTag: parsedLanguage.combinedTag,
                        fileExtension: candidate.fileExtension
                    )
                } else {
                    proposedPath = nil
                }

                companions.append(
                    CompanionFile(
                        rootID: candidate.rootID,
                        mediaItemID: nil,
                        absolutePath: file.absolutePath,
                        filename: file.filename,
                        fileExtension: candidate.fileExtension,
                        kind: candidate.kind,
                        languageCode: parsedLanguage.combinedTag,
                        pairKey: pairKey,
                        fileSize: file.fileSize,
                        mtimeNs: file.mtimeNs,
                        proposedPath: proposedPath,
                        needsReview: parsedLanguage.needsReview || matchedVideo == nil,
                        lastSeenAt: scanTimestamp,
                        createdAt: scanTimestamp,
                        updatedAt: scanTimestamp
                    )
                )

            case .artwork:
                let matchInfo = Self.matchVideoForArtwork(
                    companionDirectory: dir,
                    sameDirVideoIndices: sameDirVideoIndices,
                    childVideoDirsByParent: childDirsByParent,
                    videoItemsByDir: videoItemsByDir,
                    items: mediaItems
                )
                let proposedPath: String?
                if let videoProposedPath = matchInfo.item?.proposedPath {
                    if matchInfo.isShowRootArtwork, let showFolder = Self.showFolderRelativePath(from: videoProposedPath) {
                        proposedPath = "\(showFolder)/\(file.filename)"
                    } else {
                        proposedPath = pathBuilder.companionPath(
                            videoProposedPath: videoProposedPath,
                            filename: file.filename,
                            kind: .artwork
                        )
                    }
                } else {
                    proposedPath = nil
                }

                companions.append(
                    CompanionFile(
                        rootID: candidate.rootID,
                        mediaItemID: nil,
                        absolutePath: file.absolutePath,
                        filename: file.filename,
                        fileExtension: candidate.fileExtension,
                        kind: .artwork,
                        languageCode: nil,
                        pairKey: nil,
                        fileSize: file.fileSize,
                        mtimeNs: file.mtimeNs,
                        proposedPath: proposedPath,
                        needsReview: matchInfo.item == nil,
                        lastSeenAt: scanTimestamp,
                        createdAt: scanTimestamp,
                        updatedAt: scanTimestamp
                    )
                )

            case .nfo:
                let matchedIndex = Self.matchVideoForNFO(
                    companionFilename: file.filename,
                    sameDirVideoIndices: sameDirVideoIndices,
                    items: mediaItems
                )
                let matchedVideo = matchedIndex.map { mediaItems[$0] }
                let proposedPath = matchedVideo?.proposedPath.flatMap { videoProposed in
                    pathBuilder.companionPath(
                        videoProposedPath: videoProposed,
                        filename: file.filename,
                        kind: .nfo
                    )
                }

                companions.append(
                    CompanionFile(
                        rootID: candidate.rootID,
                        mediaItemID: nil,
                        absolutePath: file.absolutePath,
                        filename: file.filename,
                        fileExtension: candidate.fileExtension,
                        kind: .nfo,
                        languageCode: nil,
                        pairKey: nil,
                        fileSize: file.fileSize,
                        mtimeNs: file.mtimeNs,
                        proposedPath: proposedPath,
                        needsReview: matchedVideo == nil,
                        lastSeenAt: scanTimestamp,
                        createdAt: scanTimestamp,
                        updatedAt: scanTimestamp
                    )
                )
            }
        }

        mediaItems.sort { $0.absolutePath < $1.absolutePath }
        companions.sort { $0.absolutePath < $1.absolutePath }

        return ScanResult(
            items: mediaItems,
            companions: companions,
            parentPathByExtraPath: parentPathByExtraPath,
            ffprobeAvailable: ffprobeAvailable,
            ffprobeHint: ffprobeHint,
            skippedIgnoredCount: skippedIgnoredPaths.count,
            errors: errors
        )
    }

    // MARK: - Artwork & Companion Binding Helpers

    private static func hasSiblingOrFolderVideo(
        forDirectory dir: String,
        directVideoDirs: Set<String>,
        childVideoDirsByParent: [String: Set<String>],
        rootPaths: Set<String>
    ) -> Bool {
        if directVideoDirs.contains(dir) {
            return true
        }
        // Artwork inside a Plex extra subfolder or Season folder belongs to the parent video folder.
        let dirName = (dir as NSString).lastPathComponent
        if ExtraType.fromSubfolderName(dirName) != nil || isSeasonFolderName(dirName) {
            let parentDir = normalizePath((dir as NSString).deletingLastPathComponent)
            if directVideoDirs.contains(parentDir) {
                return true
            }
        }
        // Show-level or movie-level artwork when videos live inside Season NN or Plex extra subfolders.
        if !rootPaths.contains(dir), let children = childVideoDirsByParent[dir] {
            for child in children {
                let childName = (child as NSString).lastPathComponent
                if ExtraType.fromSubfolderName(childName) != nil || isSeasonFolderName(childName) {
                    return true
                }
            }
        }
        return false
    }

    private static func isSeasonFolderName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasPrefix("season ") else { return false }
        let suffix = lower.dropFirst("season ".count)
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
    }

    private static func matchVideoForSubtitle(
        companionFilename: String,
        sameDirVideoIndices: [Int],
        items: [MediaItem]
    ) -> Int? {
        guard !sameDirVideoIndices.isEmpty else { return nil }
        if let prefixMatch = bestStemPrefixMatch(
            companionFilename: companionFilename,
            candidateIndices: sameDirVideoIndices,
            items: items
        ) {
            return prefixMatch
        }
        let featureIndices = sameDirVideoIndices.filter {
            items[$0].classification == .movie || items[$0].classification == .tvEpisode
        }
        if featureIndices.count == 1 {
            return featureIndices[0]
        }
        if sameDirVideoIndices.count == 1 {
            return sameDirVideoIndices[0]
        }
        return nil
    }

    private static func matchVideoForNFO(
        companionFilename: String,
        sameDirVideoIndices: [Int],
        items: [MediaItem]
    ) -> Int? {
        guard !sameDirVideoIndices.isEmpty else { return nil }
        if let prefixMatch = bestStemPrefixMatch(
            companionFilename: companionFilename,
            candidateIndices: sameDirVideoIndices,
            items: items
        ) {
            return prefixMatch
        }
        let featureIndices = sameDirVideoIndices.filter {
            items[$0].classification == .movie || items[$0].classification == .tvEpisode
        }
        if featureIndices.count == 1 {
            return featureIndices[0]
        }
        if sameDirVideoIndices.count == 1 {
            return sameDirVideoIndices[0]
        }
        return nil
    }

    private static func matchVideoForArtwork(
        companionDirectory: String,
        sameDirVideoIndices: [Int],
        childVideoDirsByParent: [String: Set<String>],
        videoItemsByDir: [String: [Int]],
        items: [MediaItem]
    ) -> (item: MediaItem?, isShowRootArtwork: Bool) {
        if !sameDirVideoIndices.isEmpty {
            let features = sameDirVideoIndices.filter {
                items[$0].classification == .movie || items[$0].classification == .tvEpisode
            }
            if let firstFeature = features.first {
                return (items[firstFeature], false)
            }
            return (items[sameDirVideoIndices[0]], false)
        }

        if let children = childVideoDirsByParent[companionDirectory] {
            let sortedChildren = children.sorted()
            for child in sortedChildren {
                let childName = (child as NSString).lastPathComponent
                let isSeason = isSeasonFolderName(childName)
                let isExtra = ExtraType.fromSubfolderName(childName) != nil
                guard isSeason || isExtra, let childIndices = videoItemsByDir[child] else { continue }
                let features = childIndices.filter {
                    items[$0].classification == .movie || items[$0].classification == .tvEpisode
                }
                if let first = features.first ?? childIndices.first {
                    return (items[first], isSeason)
                }
            }
        }

        return (nil, false)
    }

    private static func showFolderRelativePath(from videoProposedPath: String) -> String? {
        let components = videoProposedPath.split(separator: "/").map(String.init)
        guard components.count >= 3 else { return nil }
        return components[0]
    }

    private static func bestStemPrefixMatch(
        companionFilename: String,
        candidateIndices: [Int],
        items: [MediaItem]
    ) -> Int? {
        let companionLower = companionFilename.lowercased()
        let companionStemLower = FileTaxonomy.fileStem(forFilename: companionFilename).lowercased()

        var bestIndex: Int?
        var bestLength = -1

        for idx in candidateIndices {
            let videoStemLower = FileTaxonomy.fileStem(forFilename: items[idx].filename).lowercased()
            guard !videoStemLower.isEmpty else { continue }

            let exactStem = (companionStemLower == videoStemLower)
            let delimitedPrefix: Bool
            if !exactStem && companionLower.hasPrefix(videoStemLower) && companionLower.count > videoStemLower.count {
                let boundaryIndex = companionLower.index(companionLower.startIndex, offsetBy: videoStemLower.count)
                let ch = companionLower[boundaryIndex]
                delimitedPrefix = (ch == "." || ch == "-" || ch == "_" || ch == " ")
            } else {
                delimitedPrefix = false
            }

            if (exactStem || delimitedPrefix) && videoStemLower.count > bestLength {
                bestLength = videoStemLower.count
                bestIndex = idx
            }
        }
        return bestIndex
    }

    // MARK: - Grouping Helpers

    private static func normaliseGroupTitle(_ title: String) -> String {
        title
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func versionSignature(for item: MediaItem) -> VersionSignature {
        VersionSignature(
            resolution: (item.effectiveResolution ?? "").lowercased(),
            source: (item.parsedSource ?? "").lowercased(),
            videoCodec: (item.videoCodec ?? item.parsedVideoCodec ?? "").lowercased()
        )
    }

    // MARK: - Root Precedence & Filesystem Helpers

    private static func recordFile(
        canonicalPath: String,
        filename: String,
        parentDirectoryPath: String,
        stat: FileStat,
        into discoveredByPath: inout [String: DiscoveredFile]
    ) {
        guard discoveredByPath[canonicalPath] == nil else { return }
        discoveredByPath[canonicalPath] = DiscoveredFile(
            absolutePath: canonicalPath,
            filename: filename,
            parentDirectoryPath: parentDirectoryPath,
            fileSize: stat.size,
            mtimeNs: stat.mtimeNs,
            volumeID: String(stat.device),
            fileIdentifier: "\(stat.device):\(stat.inode)"
        )
    }

    private static func preferredRoot(
        forAbsolutePath absolutePath: String,
        among roots: [NormalizedRoot]
    ) -> (preferred: NormalizedRoot, coveringRoles: Set<LibraryRootRole>)? {
        let matching = roots.filter { isPath(absolutePath, insideRoot: $0.canonicalPath) }
        guard !matching.isEmpty else { return nil }

        let coveringRoles = Set(matching.map(\.root.role))
        let preferred = matching.max { lhs, rhs in
            // Destination roots always outrank source roots.
            if lhs.root.role.isDestination != rhs.root.role.isDestination {
                return !lhs.root.role.isDestination && rhs.root.role.isDestination
            }
            // Deepest matching path wins.
            if lhs.pathComponentsCount != rhs.pathComponentsCount {
                return lhs.pathComponentsCount < rhs.pathComponentsCount
            }
            if lhs.canonicalPath.count != rhs.canonicalPath.count {
                return lhs.canonicalPath.count < rhs.canonicalPath.count
            }
            // Deterministic tie-breaker: moviesDestination > tvShowsDestination > source.
            return roleRank(lhs.root.role) < roleRank(rhs.root.role)
        }!
        return (preferred, coveringRoles)
    }

    private static func roleRank(_ role: LibraryRootRole) -> Int {
        switch role {
        case .moviesDestination:
            return 2
        case .tvShowsDestination:
            return 1
        case .source:
            return 0
        }
    }

    private static func relativePath(of absolutePath: String, fromRoot rootPath: String) -> String {
        if rootPath == "/" {
            return absolutePath.hasPrefix("/") ? String(absolutePath.dropFirst()) : absolutePath
        }
        let prefix = rootPath + "/"
        if absolutePath.hasPrefix(prefix) {
            return String(absolutePath.dropFirst(prefix.count))
        }
        return (absolutePath as NSString).lastPathComponent
    }

    private static func isPath(_ candidate: String, insideRoot root: String) -> Bool {
        if root == "/" {
            return candidate.hasPrefix("/")
        }
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    private static func canonicalPath(of path: String) -> String {
        if let resolved = realpathIfExists(path) {
            return resolved
        }
        return normalizePath(path)
    }

    private static func realpathIfExists(_ path: String) -> String? {
        guard let cString = realpath(path, nil) else {
            return nil
        }
        defer { free(cString) }
        return normalizePath(String(cString: cString))
    }

    private static func normalizePath(_ path: String) -> String {
        var standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        while standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    private static func componentCount(of path: String) -> Int {
        path.split(separator: "/").count
    }

    private static func statPath(_ path: String, followSymlinks: Bool) -> FileStat? {
        #if canImport(Darwin)
        var st = Darwin.stat()
        let result: Int32 = followSymlinks
            ? path.withCString { ptr in stat(ptr, &st) }
            : path.withCString { ptr in lstat(ptr, &st) }
        #else
        var st = Glibc.stat()
        let result: Int32 = followSymlinks
            ? path.withCString { ptr in stat(ptr, &st) }
            : path.withCString { ptr in lstat(ptr, &st) }
        #endif
        guard result == 0 else { return nil }

        let fileType = st.st_mode & mode_t(S_IFMT)
        #if canImport(Darwin)
        let seconds = Int64(st.st_mtimespec.tv_sec)
        let nanoseconds = Int64(st.st_mtimespec.tv_nsec)
        #else
        let seconds = Int64(st.st_mtim.tv_sec)
        let nanoseconds = Int64(st.st_mtim.tv_nsec)
        #endif

        let (product, overflowMul) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let mtimeNs: Int64
        if overflowMul {
            mtimeNs = seconds < 0 ? Int64.min : Int64.max
        } else {
            let (sum, overflowAdd) = product.addingReportingOverflow(nanoseconds)
            mtimeNs = overflowAdd ? (nanoseconds < 0 ? Int64.min : Int64.max) : sum
        }

        #if canImport(Darwin)
        let device = UInt64(bitPattern: Int64(st.st_dev))
        #else
        let device = UInt64(st.st_dev)
        #endif

        return FileStat(
            isDirectory: fileType == mode_t(S_IFDIR),
            isSymlink: fileType == mode_t(S_IFLNK),
            isRegularFile: fileType == mode_t(S_IFREG),
            size: max(0, Int64(st.st_size)),
            mtimeNs: mtimeNs,
            device: device,
            inode: UInt64(st.st_ino)
        )
    }
}

private struct DirectoryID: Hashable {
    let device: UInt64
    let inode: UInt64
}

private struct FileStat {
    let isDirectory: Bool
    let isSymlink: Bool
    let isRegularFile: Bool
    let size: Int64
    let mtimeNs: Int64
    let device: UInt64
    let inode: UInt64
}

private struct NormalizedRoot {
    let root: LibraryRoot
    let canonicalPath: String
    let pathComponentsCount: Int
}

private struct DiscoveredFile {
    let absolutePath: String
    let filename: String
    let parentDirectoryPath: String
    let fileSize: Int64
    let mtimeNs: Int64
    let volumeID: String
    let fileIdentifier: String
}

private struct CompanionCandidate {
    let file: DiscoveredFile
    let rootID: Int64
    let fileExtension: String
    let kind: CompanionKind
}

private struct MovieGroupKey: Hashable {
    let normalizedTitle: String
    let year: Int
}

private struct TVEpisodeGroupKey: Hashable {
    let normalizedShowTitle: String
    let year: Int?
    let season: Int?
    let episodeStart: Int?
    let episodeEnd: Int?
    let airDate: String?
}

private struct VersionSignature: Hashable {
    let resolution: String
    let source: String
    let videoCodec: String
}
