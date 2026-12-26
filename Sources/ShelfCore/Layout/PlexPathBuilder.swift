import Foundation

/// Generates Plex-compliant relative paths for Movies, TV Shows, extras, subtitles, and companion files.
///
/// All returned paths are relative to the user's configured destination root (the Movies folder or the
/// TV Shows folder), so they do not include a leading `Movies/` or `TV Shows/` prefix.
public struct PlexPathBuilder: Sendable {
    public let writeTMDBID: Bool

    public init(writeTMDBID: Bool = true) {
        self.writeTMDBID = writeTMDBID
    }

    public func moviePath(context: MovieLayoutContext) -> LayoutPathResult {
        guard let title = FilenameSanitiser.sanitiseComponent(context.title) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Movie title is empty or invalid after sanitisation."
            )
        }
        guard let year = context.year else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Release year is missing."
            )
        }
        guard let ext = sanitiseExtension(context.fileExtension) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "File extension is empty or invalid."
            )
        }

        let base = "\(title) (\(year))"
        let tmdbSuffix: String
        if writeTMDBID, let tmdbID = context.tmdbID {
            tmdbSuffix = " {tmdb-\(tmdbID)}"
        } else {
            tmdbSuffix = ""
        }

        let editionSuffix: String
        if let rawEdition = context.edition,
           let cleanEdition = FilenameSanitiser.sanitiseComponent(rawEdition) {
            editionSuffix = " {edition-\(cleanEdition)}"
        } else {
            editionSuffix = ""
        }

        // Multiple cuts each receive their own `{edition-...}` folder; a single cut keeps the standard folder
        // while preserving `{edition-...}` on the filename.
        let folderBase = context.distinctEditionCount > 1 && !editionSuffix.isEmpty
            ? "\(base)\(tmdbSuffix)\(editionSuffix)"
            : "\(base)\(tmdbSuffix)"

        let version = versionSuffix(
            resolution: context.resolution,
            source: context.source,
            videoCodec: context.videoCodec,
            needsVersionSuffix: context.needsVersionSuffix,
            disambiguateWithSourceOrCodec: context.disambiguateWithSourceOrCodec
        )

        let partSuffix: String
        if let partIndex = context.partIndex, partIndex > 0 {
            partSuffix = " - part\(partIndex)"
        } else {
            partSuffix = ""
        }

        let rawFileName = "\(base)\(tmdbSuffix)\(editionSuffix)\(version)\(partSuffix).\(ext)"
        guard let folder = FilenameSanitiser.sanitiseComponent(folderBase),
              let fileName = FilenameSanitiser.sanitiseComponent(rawFileName) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Generated movie path is invalid after sanitisation."
            )
        }

        return LayoutPathResult(
            relativePath: "\(folder)/\(fileName)",
            folderRelativePath: folder,
            needsReview: false
        )
    }

    public func extraPath(context: ExtraLayoutContext) -> LayoutPathResult {
        guard let extraTitle = FilenameSanitiser.sanitiseComponent(context.extraTitle) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Extra title is empty or invalid after sanitisation."
            )
        }
        guard let ext = sanitiseExtension(context.fileExtension) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "File extension is empty or invalid."
            )
        }
        guard let movieFolder = sanitiseRelativeFolder(context.movieFolderPath) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Parent movie folder path is missing or invalid."
            )
        }

        let folder: String
        let rawFileName: String
        if context.movieFolderVersionCount > 1 {
            folder = "\(movieFolder)/\(context.extraType.subfolderName)"
            rawFileName = "\(extraTitle).\(ext)"
        } else {
            folder = movieFolder
            rawFileName = "\(extraTitle)\(context.extraType.inlineSuffix).\(ext)"
        }

        guard let fileName = FilenameSanitiser.sanitiseComponent(rawFileName) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Generated extra filename is invalid after sanitisation."
            )
        }

        return LayoutPathResult(
            relativePath: "\(folder)/\(fileName)",
            folderRelativePath: folder,
            needsReview: false
        )
    }

    public func tvEpisodePath(context: TVEpisodeLayoutContext) -> LayoutPathResult {
        guard let showTitle = FilenameSanitiser.sanitiseComponent(context.showTitle) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Show title is empty or invalid after sanitisation."
            )
        }
        guard let showYear = context.showYear else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Show first-air year is missing."
            )
        }
        guard let ext = sanitiseExtension(context.fileExtension) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "File extension is empty or invalid."
            )
        }
        guard let season = context.season, season >= 0 else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Season number is unknown."
            )
        }

        let showBase = "\(showTitle) (\(showYear))"
        // For TV shows, `{tmdb-<id>}` belongs on the show folder only (never on season folders or filenames).
        let showFolderBase: String
        if writeTMDBID, let tmdbID = context.tmdbID {
            showFolderBase = "\(showBase) {tmdb-\(tmdbID)}"
        } else {
            showFolderBase = showBase
        }

        let paddedSeason = padTwoDigits(season)
        let seasonFolder = "Season \(paddedSeason)"

        guard let cleanShowFolder = FilenameSanitiser.sanitiseComponent(showFolderBase) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: nil,
                needsReview: true,
                reviewReason: "Generated show folder name is invalid after sanitisation."
            )
        }
        let folderRelativePath = "\(cleanShowFolder)/\(seasonFolder)"

        let version = versionSuffix(
            resolution: context.resolution,
            source: context.source,
            videoCodec: context.videoCodec,
            needsVersionSuffix: context.needsVersionSuffix,
            disambiguateWithSourceOrCodec: context.disambiguateWithSourceOrCodec
        )

        var stem: String
        var needsReview = false
        var reviewReason: String?

        if let range = context.episodeRange {
            guard range.lowerBound >= 0 && range.upperBound >= range.lowerBound else {
                return LayoutPathResult(
                    relativePath: nil,
                    folderRelativePath: folderRelativePath,
                    needsReview: true,
                    reviewReason: "Episode range is invalid."
                )
            }

            let startStr = padTwoDigits(range.lowerBound)
            if range.lowerBound == range.upperBound {
                stem = "\(showBase) - s\(paddedSeason)e\(startStr)"
                if let titles = sanitisedConfirmedTitles(context.confirmedEpisodeTitles),
                   titles.count == 1 {
                    stem += " - \(titles[0])"
                } else {
                    needsReview = true
                    reviewReason = "Episode title not yet confirmed on TMDB."
                }
            } else {
                let endStr = padTwoDigits(range.upperBound)
                let expectedCount = range.upperBound - range.lowerBound + 1
                stem = "\(showBase) - s\(paddedSeason)e\(startStr)-e\(endStr)"

                if let titles = sanitisedConfirmedTitles(context.confirmedEpisodeTitles),
                   titles.count == expectedCount {
                    if context.includeJoinedMultiEpisodeTitle {
                        let uniqueTitles = deduplicatedPreservingOrder(titles)
                        if !uniqueTitles.isEmpty {
                            stem += " - \(uniqueTitles.joined(separator: " & "))"
                        }
                    }
                } else {
                    needsReview = true
                    reviewReason = "One or more episode titles are not yet confirmed on TMDB."
                }
            }
        } else if let rawAirDate = context.airDate,
                  let airDate = FilenameSanitiser.sanitiseComponent(rawAirDate) {
            stem = "\(showBase) - \(airDate)"
            if let titles = sanitisedConfirmedTitles(context.confirmedEpisodeTitles),
               titles.count == 1 {
                stem += " - \(titles[0])"
            } else {
                needsReview = true
                reviewReason = "Episode title not yet confirmed on TMDB."
            }
        } else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: folderRelativePath,
                needsReview: true,
                reviewReason: "Episode number or air date is missing."
            )
        }

        let rawFileName = "\(stem)\(version).\(ext)"
        guard let fileName = FilenameSanitiser.sanitiseComponent(rawFileName) else {
            return LayoutPathResult(
                relativePath: nil,
                folderRelativePath: folderRelativePath,
                needsReview: true,
                reviewReason: "Generated episode filename is invalid after sanitisation."
            )
        }

        return LayoutPathResult(
            relativePath: "\(folderRelativePath)/\(fileName)",
            folderRelativePath: folderRelativePath,
            needsReview: needsReview,
            reviewReason: reviewReason
        )
    }

    public func subtitlePath(videoProposedPath: String, languageTag: String, fileExtension: String) -> String? {
        let (directory, videoStem) = splitVideoPath(videoProposedPath)
        guard let cleanVideoStem = videoStem.flatMap(FilenameSanitiser.sanitiseComponent),
              let ext = sanitiseExtension(fileExtension) else {
            return nil
        }

        let rawTag = languageTag.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        guard !rawTag.isEmpty, let cleanTag = FilenameSanitiser.sanitiseComponent(rawTag) else {
            return nil
        }

        guard let fileName = FilenameSanitiser.sanitiseComponent("\(cleanVideoStem).\(cleanTag).\(ext)") else {
            return nil
        }
        return directory.isEmpty ? fileName : "\(directory)/\(fileName)"
    }

    public func companionPath(videoProposedPath: String, filename: String, kind: CompanionKind) -> String? {
        let (directory, videoStem) = splitVideoPath(videoProposedPath)
        let baseName = ReleaseTokenRules.lastPathComponent(filename)
        guard let sanitisedName = FilenameSanitiser.sanitiseComponent(baseName) else {
            return nil
        }

        let targetName: String
        switch kind {
        case .nfo:
            if let videoStem,
               let dot = sanitisedName.lastIndex(of: "."),
               dot != sanitisedName.startIndex {
                let nfoStem = String(sanitisedName[..<dot])
                let ext = String(sanitisedName[sanitisedName.index(after: dot)...])
                if nfoStem.lowercased() == videoStem.lowercased(),
                   let renamed = FilenameSanitiser.sanitiseComponent("\(videoStem).\(ext)") {
                    targetName = renamed
                } else {
                    targetName = sanitisedName
                }
            } else {
                targetName = sanitisedName
            }
        case .artwork, .subtitle, .vobsubSub, .vobsubIdx:
            targetName = sanitisedName
        }

        return directory.isEmpty ? targetName : "\(directory)/\(targetName)"
    }

    // MARK: - Helpers

    private func padTwoDigits(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    private func sanitiseExtension(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !trimmed.isEmpty, !trimmed.contains("."), !trimmed.contains("/") else {
            return nil
        }
        return FilenameSanitiser.sanitiseComponent(trimmed)
    }

    private func sanitiseRelativeFolder(_ path: String) -> String? {
        let rawComponents = path
            .components(separatedBy: "/")
            .filter { !$0.isEmpty }
        guard !rawComponents.isEmpty else { return nil }

        var sanitised: [String] = []
        sanitised.reserveCapacity(rawComponents.count)
        for component in rawComponents {
            guard let clean = FilenameSanitiser.sanitiseComponent(component) else {
                return nil
            }
            sanitised.append(clean)
        }
        return sanitised.joined(separator: "/")
    }

    private func splitVideoPath(_ path: String) -> (directory: String, stem: String?) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }

        let directory: String
        let fileName: String
        if let slash = trimmed.lastIndex(of: "/") {
            directory = String(trimmed[..<slash])
            fileName = String(trimmed[trimmed.index(after: slash)...])
        } else {
            directory = ""
            fileName = trimmed
        }

        guard !fileName.isEmpty else { return (directory, nil) }
        if let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex {
            return (directory, String(fileName[..<dot]))
        }
        return (directory, fileName)
    }

    private func versionSuffix(
        resolution: String?,
        source: String?,
        videoCodec: String?,
        needsVersionSuffix: Bool,
        disambiguateWithSourceOrCodec: Bool
    ) -> String {
        guard needsVersionSuffix else { return "" }

        var parts: [String] = []
        if let resolution, let clean = FilenameSanitiser.sanitiseComponent(resolution) {
            parts.append(clean)
        }

        if disambiguateWithSourceOrCodec || parts.isEmpty {
            if let source, let clean = FilenameSanitiser.sanitiseComponent(source) {
                parts.append(clean)
            } else if let videoCodec, let clean = FilenameSanitiser.sanitiseComponent(videoCodec) {
                parts.append(clean)
            }
        }

        guard !parts.isEmpty else { return "" }
        return " - \(parts.joined(separator: " "))"
    }

    private func sanitisedConfirmedTitles(_ rawTitles: [String]?) -> [String]? {
        guard let rawTitles, !rawTitles.isEmpty else { return nil }
        var sanitised: [String] = []
        sanitised.reserveCapacity(rawTitles.count)
        for title in rawTitles {
            guard let clean = FilenameSanitiser.sanitiseComponent(title) else {
                return nil
            }
            sanitised.append(clean)
        }
        return sanitised
    }

    private func deduplicatedPreservingOrder(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        return result
    }
}
