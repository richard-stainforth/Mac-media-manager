import Foundation

/// Parses video filenames into structured release metadata without fabricating missing years, seasons, or episode titles.
public struct ReleaseParser: Sendable {
    public let currentYear: Int

    public init(currentYear: Int = Calendar(identifier: .gregorian).component(.year, from: Date())) {
        self.currentYear = currentYear
    }

    public func parse(filename: String, parentDirectoryName: String? = nil) -> ParsedReleaseMetadata {
        var metadata = ParsedReleaseMetadata()
        let (rawStem, _) = ReleaseTokenRules.splitFilename(filename, knownExtensions: ReleaseTokenRules.videoExtensions)
        var working = rawStem.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Extract explicit Plex inline tags verbatim before any separator normalisation.
        if let tmdbMatch = ReleaseTokenRules.tmdbTag.firstMatch(in: working),
           let digits = ReleaseTokenRules.tmdbTag.capture(1, in: tmdbMatch, text: working),
           let tmdbID = Int(digits),
           let fullRange = Range(tmdbMatch.range, in: working) {
            metadata.existingTMDBID = tmdbID
            working.removeSubrange(fullRange)
        }

        if let editionMatch = ReleaseTokenRules.editionTag.firstMatch(in: working),
           let rawEdition = ReleaseTokenRules.editionTag.capture(1, in: editionMatch, text: working),
           let fullRange = Range(editionMatch.range, in: working) {
            let trimmedEdition = rawEdition.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedEdition.isEmpty {
                metadata.edition = trimmedEdition
            }
            working.removeSubrange(fullRange)
        }

        working = working.trimmingCharacters(in: .whitespacesAndNewlines)

        // 2. Preserve extra metadata when the stem has an inline extra suffix or lives in a Plex extra subfolder
        //    (unless the item is a sample, which takes strict precedence in VideoClassifier).
        let isSample = ReleaseTokenRules.isSampleParentDirectory(parentDirectoryName)
            || ReleaseTokenRules.containsSampleToken(in: working)

        if !isSample {
            if let (inlineType, rawExtraTitle) = ReleaseTokenRules.detectInlineExtra(in: working) {
                metadata.extraType = inlineType
                metadata.extraTitle = ReleaseTokenRules.cleanExtraTitle(rawExtraTitle)
                metadata.displayTitle = metadata.extraTitle
                return metadata
            }
            if let parent = parentDirectoryName, let subfolderType = ExtraType.fromSubfolderName(parent) {
                metadata.extraType = subfolderType
                metadata.extraTitle = ReleaseTokenRules.cleanExtraTitle(working)
                metadata.displayTitle = metadata.extraTitle
                return metadata
            }
        }

        // Remove trailing CRC32 checksum tags common in fansub releases (e.g. [ABC12345]).
        working = ReleaseTokenRules.bracketedCRC.replacing(in: working, with: "")

        // 3. Extract leading `[Group]` fansub tag when it is not a year or pure technical metadata tag.
        var leadingFansubGroup: String?
        if let groupMatch = ReleaseTokenRules.leadingFansubTag.firstMatch(in: working),
           let candidate = ReleaseTokenRules.leadingFansubTag.capture(1, in: groupMatch, text: working),
           ReleaseTokenRules.isPotentialBracketedReleaseGroup(candidate),
           let fullRange = Range(groupMatch.range, in: working) {
            let group = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            leadingFansubGroup = group
            metadata.releaseGroup = group
            working.removeSubrange(fullRange)
        }

        // If this is a sample filename, strip boundary sample markers so parsed fields stay readable.
        if isSample {
            working = stripSampleToken(from: working)
        }

        // 4. Seasoned TV episodes (S01E02, S00E01, S01E01E02, S01E01-E02, S01E01-02, S02E18-E19).
        if parseSeasonEpisode(working, into: &metadata) {
            applyParentFolderConflictCheck(parentDirectoryName: parentDirectoryName, isTV: true, into: &metadata)
            return metadata
        }

        // 5. Alternate TV episode notation (1x02).
        if parseAlternateSeasonEpisode(working, into: &metadata) {
            applyParentFolderConflictCheck(parentDirectoryName: parentDirectoryName, isTV: true, into: &metadata)
            return metadata
        }

        // 6. Daily TV episodes (YYYY-MM-DD / YYYY.MM.DD).
        if parseDailyEpisode(working, into: &metadata) {
            applyParentFolderConflictCheck(parentDirectoryName: parentDirectoryName, isTV: true, into: &metadata)
            return metadata
        }

        // 7. Ambiguous / anime absolute episode without a season token (`[Group] Show - 12 [1080p]`, `Show - 012`).
        if parseAbsoluteEpisode(working, leadingFansubGroup: leadingFansubGroup, into: &metadata) {
            return metadata
        }

        // 8. Movie / general release parsing.
        parseMovie(working, leadingFansubGroup: leadingFansubGroup, into: &metadata)
        applyParentFolderConflictCheck(parentDirectoryName: parentDirectoryName, isTV: false, into: &metadata)
        return metadata
    }

    // MARK: - Episode Parsers

    private func parseSeasonEpisode(_ working: String, into metadata: inout ParsedReleaseMetadata) -> Bool {
        guard let match = ReleaseTokenRules.seasonEpisodeToken.firstMatch(in: working),
              let tokenRange = Range(match.range(at: 1), in: working),
              let seasonStr = ReleaseTokenRules.seasonEpisodeToken.capture(2, in: match, text: working),
              let episodeStartStr = ReleaseTokenRules.seasonEpisodeToken.capture(3, in: match, text: working),
              let season = Int(seasonStr),
              let epStart = Int(episodeStartStr) else {
            return false
        }

        var epEnd = epStart
        if let extra = ReleaseTokenRules.seasonEpisodeToken.capture(4, in: match, text: working), !extra.isEmpty {
            let chained = ReleaseTokenRules.chainedEpisodeNumber.allMatches(in: extra)
            if let lastMatch = chained.last,
               let lastDigits = ReleaseTokenRules.chainedEpisodeNumber.capture(1, in: lastMatch, text: extra),
               let parsedEnd = Int(lastDigits),
               parsedEnd >= epStart {
                epEnd = parsedEnd
            } else if extra.hasPrefix("-") {
                let digits = String(extra.dropFirst())
                if let parsedEnd = Int(digits), parsedEnd >= epStart, parsedEnd - epStart <= 20 {
                    epEnd = parsedEnd
                } else {
                    // Do not consume a non-range suffix such as `-2020`.
                    return parseSeasonEpisodeSingleFallback(working, tokenMatch: match, season: season, epStart: epStart, into: &metadata)
                }
            }
        }

        let prefix = String(working[..<tokenRange.lowerBound])
        let suffix = String(working[tokenRange.upperBound...])
        metadata.season = season
        metadata.episodeRange = epStart...epEnd
        populateShowPrefixAndTail(prefix: prefix, suffix: suffix, into: &metadata)
        return true
    }

    private func parseSeasonEpisodeSingleFallback(
        _ working: String,
        tokenMatch: NSTextCheckingResult,
        season: Int,
        epStart: Int,
        into metadata: inout ParsedReleaseMetadata
    ) -> Bool {
        guard let fullTokenRange = Range(tokenMatch.range(at: 1), in: working),
              let extra = ReleaseTokenRules.seasonEpisodeToken.capture(4, in: tokenMatch, text: working),
              let extraRange = Range(tokenMatch.range(at: 4), in: working) else {
            return false
        }
        let prefix = String(working[..<fullTokenRange.lowerBound])
        let suffix = extra + String(working[extraRange.upperBound...])
        metadata.season = season
        metadata.episodeRange = epStart...epStart
        populateShowPrefixAndTail(prefix: prefix, suffix: suffix, into: &metadata)
        return true
    }

    private func parseAlternateSeasonEpisode(_ working: String, into metadata: inout ParsedReleaseMetadata) -> Bool {
        let allMatches = ReleaseTokenRules.alternateSeasonEpisodeToken.allMatches(in: working)
        guard let match = allMatches.first,
              let tokenRange = Range(match.range(at: 1), in: working),
              let seasonStr = ReleaseTokenRules.alternateSeasonEpisodeToken.capture(2, in: match, text: working),
              let epStartStr = ReleaseTokenRules.alternateSeasonEpisodeToken.capture(3, in: match, text: working),
              let season = Int(seasonStr),
              let epStart = Int(epStartStr) else {
            return false
        }

        var epEnd = epStart
        if let endStr = ReleaseTokenRules.alternateSeasonEpisodeToken.capture(4, in: match, text: working),
           let parsedEnd = Int(endStr),
           parsedEnd >= epStart,
           parsedEnd - epStart <= 20 {
            epEnd = parsedEnd
        }

        let prefix = String(working[..<tokenRange.lowerBound])
        let suffix = String(working[tokenRange.upperBound...])
        metadata.season = season
        metadata.episodeRange = epStart...epEnd
        populateShowPrefixAndTail(prefix: prefix, suffix: suffix, into: &metadata)

        if allMatches.count > 1 || ReleaseTokenRules.hasAmbiguousAlternateEpisodeContext(
            prefix: metadata.displayTitle,
            season: season,
            episodeStart: epStart,
            episodeEnd: epEnd
        ) {
            metadata.needsReview = true
            metadata.reviewReason = "Season/episode marker is ambiguous."
        }
        return true
    }

    private func parseDailyEpisode(_ working: String, into metadata: inout ParsedReleaseMetadata) -> Bool {
        for match in ReleaseTokenRules.dailyDateToken.allMatches(in: working) {
            guard let tokenRange = Range(match.range(at: 1), in: working),
                  let yearStr = ReleaseTokenRules.dailyDateToken.capture(2, in: match, text: working),
                  let monthStr = ReleaseTokenRules.dailyDateToken.capture(3, in: match, text: working),
                  let dayStr = ReleaseTokenRules.dailyDateToken.capture(4, in: match, text: working),
                  let year = Int(yearStr),
                  let month = Int(monthStr),
                  let day = Int(dayStr),
                  ReleaseTokenRules.isValidCalendarDate(year: year, month: month, day: day, currentYear: currentYear) else {
                continue
            }

            let prefix = String(working[..<tokenRange.lowerBound])
            let suffix = String(working[tokenRange.upperBound...])

            metadata.airDate = String(format: "%04d-%02d-%02d", year, month, day)

            // Detect an explicit season token in the prefix if present (e.g. `Show - S05 - 2024-03-15`).
            var cleanedPrefix = prefix
            if let seasonMatch = ReleaseTokenRules.standaloneSeasonToken.firstMatch(in: prefix),
               let sRange = Range(seasonMatch.range, in: prefix) {
                let sStr = ReleaseTokenRules.standaloneSeasonToken.capture(1, in: seasonMatch, text: prefix)
                    ?? ReleaseTokenRules.standaloneSeasonToken.capture(2, in: seasonMatch, text: prefix)
                if let sStr, let sNum = Int(sStr) {
                    metadata.season = sNum
                    cleanedPrefix.removeSubrange(sRange)
                }
            }

            populateShowPrefixAndTail(prefix: cleanedPrefix, suffix: suffix, into: &metadata)
            if metadata.season == nil {
                metadata.needsReview = true
                metadata.reviewReason = "Daily episode season number is unknown."
            }
            return true
        }
        return false
    }

    private func parseAbsoluteEpisode(
        _ working: String,
        leadingFansubGroup: String?,
        into metadata: inout ParsedReleaseMetadata
    ) -> Bool {
        if let match = ReleaseTokenRules.absoluteEpisodePattern.firstMatch(in: working),
           let rawTitle = ReleaseTokenRules.absoluteEpisodePattern.capture(1, in: match, text: working),
           let rawNumber = ReleaseTokenRules.absoluteEpisodePattern.capture(2, in: match, text: working),
           let number = Int(rawNumber),
           let matchRange = Range(match.range, in: working) {
            // Avoid misclassifying 4-digit release years or sequel numbers like `Blade Runner - 2049`.
            let looksLikeYearOrFourDigitTitle = rawNumber.count == 4 && !rawNumber.hasPrefix("0")
            if !looksLikeYearOrFourDigitTitle || (leadingFansubGroup != nil && !ReleaseTokenRules.isValidYear(number, currentYear: currentYear)) {
                let tail = String(working[matchRange.upperBound...])
                metadata.displayTitle = ReleaseTokenRules.cleanDisplayTitle(rawTitle)
                metadata.season = nil
                metadata.absoluteEpisode = number
                metadata.needsReview = true
                metadata.reviewReason = "Absolute episode numbering has no season token."
                applyTechnicalMetadata(from: tail, preserveExistingReleaseGroup: leadingFansubGroup != nil, into: &metadata)
                return true
            }
        }

        // Leading `[Group]` fansub release without year or season token stays unknown + needs-review.
        if leadingFansubGroup != nil, findReleaseYear(in: working) == nil {
            let (titlePart, tailPart) = splitAtMetadataZone(working)
            metadata.displayTitle = ReleaseTokenRules.cleanDisplayTitle(titlePart)
            metadata.season = nil
            metadata.needsReview = true
            metadata.reviewReason = "Fansub-style release has no season token or release year."
            applyTechnicalMetadata(from: tailPart, preserveExistingReleaseGroup: true, into: &metadata)
            return true
        }

        return false
    }

    // MARK: - Movie Parser

    private func parseMovie(
        _ working: String,
        leadingFansubGroup: String?,
        into metadata: inout ParsedReleaseMetadata
    ) {
        if let yearMatch = findReleaseYear(in: working) {
            let titlePart = String(working[..<yearMatch.range.lowerBound])
            let tailPart = String(working[yearMatch.range.upperBound...])

            metadata.displayTitle = ReleaseTokenRules.cleanDisplayTitle(titlePart)
            metadata.year = yearMatch.year

            let (partIndex, tailWithoutPart) = extractSplitPart(from: tailPart, afterYear: true)
            metadata.partIndex = partIndex
            applyTechnicalMetadata(from: tailWithoutPart, preserveExistingReleaseGroup: leadingFansubGroup != nil, into: &metadata)
        } else {
            let (partIndex, withoutPart) = extractSplitPart(from: working, afterYear: false)
            metadata.partIndex = partIndex

            let (titlePart, tailPart) = splitAtMetadataZone(withoutPart)
            metadata.displayTitle = ReleaseTokenRules.cleanDisplayTitle(titlePart)
            metadata.year = nil
            applyTechnicalMetadata(from: tailPart, preserveExistingReleaseGroup: leadingFansubGroup != nil, into: &metadata)
        }
    }

    // MARK: - Shared Helpers

    private func populateShowPrefixAndTail(
        prefix: String,
        suffix: String,
        into metadata: inout ParsedReleaseMetadata
    ) {
        if let yearMatch = findReleaseYear(in: prefix) {
            let titleBeforeYear = String(prefix[..<yearMatch.range.lowerBound])
            metadata.displayTitle = ReleaseTokenRules.cleanDisplayTitle(titleBeforeYear)
            metadata.year = yearMatch.year
        } else {
            metadata.displayTitle = ReleaseTokenRules.cleanDisplayTitle(prefix)
        }

        let hadLeadingGroup = metadata.releaseGroup != nil
        let (_, tailWithoutGroup) = applyTechnicalMetadata(
            from: suffix,
            preserveExistingReleaseGroup: hadLeadingGroup,
            into: &metadata
        )

        let (hintPart, _) = splitAtMetadataZone(tailWithoutGroup)
        if let hint = ReleaseTokenRules.cleanDisplayTitle(hintPart),
           !ReleaseTokenRules.extractTechnicalMetadata(from: hint).isAnySet {
            metadata.episodeTitleHint = hint
        }
    }

    @discardableResult
    private func applyTechnicalMetadata(
        from rawTail: String,
        preserveExistingReleaseGroup: Bool,
        into metadata: inout ParsedReleaseMetadata
    ) -> (group: String?, remaining: String) {
        let trimmedTail = rawTail.trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
        guard !trimmedTail.isEmpty else { return (metadata.releaseGroup, "") }

        let extracted = ReleaseTokenRules.extractTechnicalMetadata(from: trimmedTail)
        metadata.parsedResolution = extracted.resolution ?? metadata.parsedResolution
        metadata.source = extracted.source ?? metadata.source
        metadata.videoCodec = extracted.videoCodec ?? metadata.videoCodec
        metadata.audioCodec = extracted.audioCodec ?? metadata.audioCodec
        metadata.hdr = extracted.hdr ?? metadata.hdr

        // Also scan individual bracketed segments in case metadata sits inside `[1080p]` / `(1080p)`.
        for match in ReleaseTokenRules.bracketGroup.allMatches(in: trimmedTail) {
            guard let inner = ReleaseTokenRules.bracketGroup.capture(1, in: match, text: trimmedTail) else { continue }
            let innerTech = ReleaseTokenRules.extractTechnicalMetadata(from: inner)
            metadata.parsedResolution = metadata.parsedResolution ?? innerTech.resolution
            metadata.source = metadata.source ?? innerTech.source
            metadata.videoCodec = metadata.videoCodec ?? innerTech.videoCodec
            metadata.audioCodec = metadata.audioCodec ?? innerTech.audioCodec
            metadata.hdr = metadata.hdr ?? innerTech.hdr
        }

        let (group, remaining) = ReleaseTokenRules.extractTrailingReleaseGroup(from: trimmedTail)
        if let group, !preserveExistingReleaseGroup {
            metadata.releaseGroup = group
        }
        return (metadata.releaseGroup, remaining)
    }

    private func findReleaseYear(in text: String) -> (year: Int, range: Range<String.Index>)? {
        let metadataStart = firstMetadataZoneIndex(in: text) ?? text.endIndex

        // Priority 1: Parenthesized or bracketed year `(1999)` / `[2020]`, last valid before quality tokens.
        if let delimited = lastValidYear(
            in: text,
            pattern: ReleaseTokenRules.delimitedYear,
            before: metadataStart
        ) {
            return delimited
        }
        if metadataStart != text.endIndex,
           let delimitedAny = lastValidYear(
               in: text,
               pattern: ReleaseTokenRules.delimitedYear,
               before: text.endIndex
           ) {
            return delimitedAny
        }

        // Priority 2: Bare 4-digit release year before quality tokens, selecting the LAST valid match
        // so titles like `2001.A.Space.Odyssey.1968` and `Blade.Runner.2049.2017` keep their numeric title.
        return lastValidYear(in: text, pattern: ReleaseTokenRules.bareYear, before: metadataStart)
    }

    private func lastValidYear(
        in text: String,
        pattern: CompiledRegex,
        before limit: String.Index
    ) -> (year: Int, range: Range<String.Index>)? {
        var best: (year: Int, range: Range<String.Index>)?
        for match in pattern.allMatches(in: text) {
            guard let fullRange = Range(match.range, in: text),
                  let digits = pattern.capture(1, in: match, text: text),
                  let year = Int(digits),
                  fullRange.lowerBound < limit,
                  ReleaseTokenRules.isValidYear(year, currentYear: currentYear) else {
                continue
            }
            // Do not treat the sole title (e.g. `1917.mkv`, `2012.1080p.mkv`) as a release year.
            let prefix = String(text[..<fullRange.lowerBound])
            if ReleaseTokenRules.cleanDisplayTitle(prefix) == nil {
                continue
            }
            best = (year, fullRange)
        }
        return best
    }

    private func firstMetadataZoneIndex(in text: String) -> String.Index? {
        guard let match = ReleaseTokenRules.metadataZoneToken.firstMatch(in: text),
              let tokenRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return tokenRange.lowerBound
    }

    private func splitAtMetadataZone(_ text: String) -> (title: String, tail: String) {
        guard let splitIndex = firstMetadataZoneIndex(in: text) else {
            return (text, "")
        }
        let title = String(text[..<splitIndex])
        let tail = String(text[splitIndex...])
        return (title, tail)
    }

    private func extractSplitPart(from text: String, afterYear: Bool) -> (partIndex: Int?, remaining: String) {
        if afterYear {
            if let match = ReleaseTokenRules.splitPartAfterYear.firstMatch(in: text),
               let tokenRange = Range(match.range(at: 1), in: text),
               let digitStr = ReleaseTokenRules.splitPartAfterYear.capture(3, in: match, text: text),
               let part = Int(digitStr),
               part > 0 {
                var remaining = text
                remaining.removeSubrange(tokenRange)
                return (part, remaining)
            }
            return (nil, text)
        } else {
            if let match = ReleaseTokenRules.trailingSplitPartYearless.firstMatch(in: text),
               let fullRange = Range(match.range, in: text) {
                let digitStr = ReleaseTokenRules.trailingSplitPartYearless.capture(2, in: match, text: text)
                    ?? ReleaseTokenRules.trailingSplitPartYearless.capture(3, in: match, text: text)
                if let digitStr, let part = Int(digitStr), part > 0 {
                    var remaining = text
                    remaining.removeSubrange(fullRange)
                    return (part, remaining)
                }
            }
            return (nil, text)
        }
    }

    private func stripSampleToken(from text: String) -> String {
        let replacement = text.contains(" ") ? " " : "."
        var result = text
        for match in ReleaseTokenRules.sampleToken.allMatches(in: text).reversed() {
            if let range = Range(match.range, in: result) {
                result.replaceSubrange(range, with: replacement)
            }
        }
        return ReleaseTokenRules.collapseWhitespace.replacing(in: result, with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
    }

    private func applyParentFolderConflictCheck(
        parentDirectoryName: String?,
        isTV: Bool,
        into metadata: inout ParsedReleaseMetadata
    ) {
        guard !metadata.needsReview,
              let parentRaw = parentDirectoryName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parentRaw.isEmpty else {
            return
        }

        let parentLower = parentRaw.lowercased()
        if ReleaseTokenRules.genericParentFolders.contains(parentLower)
            || ReleaseTokenRules.isSampleParentDirectory(parentRaw)
            || ExtraType.fromSubfolderName(parentRaw) != nil
            || ReleaseTokenRules.seasonFolder.matches(parentRaw) {
            return
        }

        // Only check conflicts when the parent folder itself carries a release year or TMDB tag,
        // avoiding false positives from arbitrary download or temporary test directories.
        var parentWorking = parentRaw
        var parentTMDB: Int?
        if let tmdbMatch = ReleaseTokenRules.tmdbTag.firstMatch(in: parentWorking),
           let digits = ReleaseTokenRules.tmdbTag.capture(1, in: tmdbMatch, text: parentWorking),
           let range = Range(tmdbMatch.range, in: parentWorking) {
            parentTMDB = Int(digits)
            parentWorking.removeSubrange(range)
        }
        if let editionMatch = ReleaseTokenRules.editionTag.firstMatch(in: parentWorking),
           let range = Range(editionMatch.range, in: parentWorking) {
            parentWorking.removeSubrange(range)
        }

        if let parentTMDB, let fileTMDB = metadata.existingTMDBID, parentTMDB != fileTMDB {
            metadata.needsReview = true
            metadata.reviewReason = "Parent folder TMDB ID conflicts with filename."
            return
        }

        guard let parentYearMatch = findReleaseYear(in: parentWorking) else {
            return
        }

        let parentTitleRaw = String(parentWorking[..<parentYearMatch.range.lowerBound])
        guard let parentTitle = ReleaseTokenRules.cleanDisplayTitle(parentTitleRaw),
              let fileTitle = metadata.displayTitle else {
            return
        }

        let normParent = ReleaseTokenRules.normaliseForComparison(parentTitle)
        let normFile = ReleaseTokenRules.normaliseForComparison(fileTitle)
        if normParent != normFile {
            metadata.needsReview = true
            metadata.reviewReason = "Parent folder title conflicts with filename."
            return
        }

        if !isTV, let fileYear = metadata.year, fileYear != parentYearMatch.year {
            metadata.needsReview = true
            metadata.reviewReason = "Parent folder year conflicts with filename."
        }
    }
}
