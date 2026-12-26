import Foundation

/// Immutable, Sendable wrapper around `NSRegularExpression` for safe reuse across Linux and macOS under Swift 6 strict concurrency.
struct CompiledRegex: @unchecked Sendable {
    let regex: NSRegularExpression

    init(_ pattern: String, options: NSRegularExpression.Options = [.caseInsensitive]) {
        do {
            self.regex = try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            fatalError("Invalid regular expression pattern '\(pattern)': \(error)")
        }
    }

    func matches(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    func firstMatch(in text: String) -> NSTextCheckingResult? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range)
    }

    func allMatches(in text: String) -> [NSTextCheckingResult] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range)
    }

    func substring(in text: String, range nsRange: NSRange) -> String? {
        guard nsRange.location != NSNotFound,
              let swiftRange = Range(nsRange, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    func capture(_ group: Int, in match: NSTextCheckingResult, text: String) -> String? {
        guard group < match.numberOfRanges else { return nil }
        return substring(in: text, range: match.range(at: group))
    }

    func replacing(in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

enum ReleaseTokenRules {
    static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "avi", "mov", "wmv", "ts", "m2ts", "mpg", "mpeg", "webm"
    ]

    static let subtitleExtensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sub", "idx"
    ]

    // MARK: - Core Token Regexes

    static let sampleToken = CompiledRegex(#"(?:^|[\s._\-\(\[\{])sample(?:[\s._\-\)\]\}]|$)"#)

    static let tmdbTag = CompiledRegex(#"\{tmdb-(\d+)\}"#)
    static let editionTag = CompiledRegex(#"\{edition-([^}]+)\}"#)

    static let leadingFansubTag = CompiledRegex(#"^\s*\[([^\[\]]+)\]\s*"#)
    static let pureYear = CompiledRegex(#"^(?:18|19|20)\d{2}$"#)

    /// Matches S01E02, s01e01, S00E01, S01E01E02, S01E01-E02, S01E01-02, S02E18-E19.
    /// Group 1 captures the exact episode marker token starting at `S`.
    static let seasonEpisodeToken = CompiledRegex(
        #"(?:^|[\s._\-\(\[])(S(\d{1,3})[\s._-]?E(\d{1,4})((?:[\s._-]?E\d{1,4})+|-\d{1,3})?)(?=$|[\s._\-\)\]])"#
    )
    static let chainedEpisodeNumber = CompiledRegex(#"E(\d{1,4})"#)

    /// Matches 1x02 / 01x02 / 1x01-02 / 1x01x02 without matching 1920x1080 or 720x480.
    static let alternateSeasonEpisodeToken = CompiledRegex(
        #"(?:^|[\s._\-\(\[])((\d{1,2})x(\d{2,3})(?:[-x](\d{2,3}))?)(?=$|[\s._\-\)\]])"#
    )

    /// Matches daily dates YYYY-MM-DD or YYYY.MM.DD.
    static let dailyDateToken = CompiledRegex(
        #"(?:^|[\s._\-\(\[])(((?:18|19|20)\d{2})[-.](\d{2})[-.](\d{2}))(?=$|[\s._\-\)\]])"#
    )

    /// Matches bare anime/absolute episode numbers like `Show - 12`, `Show - 012`, `Show - 12 [1080p]`.
    static let absoluteEpisodePattern = CompiledRegex(
        #"^(.+?)(?:\s+-\s+|\._-\._|_-_)(0*\d{1,4})(?:v\d+)?(?=\s*(?:[\[\(]|$)|[\s._-]+(?:2160p|1080p|720p|576p|480p|4k|uhd|web-?dl|webrip|web-?rip|bluray|blu-?ray|bdrip|brrip|remux|hdtv|dvdrip|dvd-?rip|x264|x265|h\.?264|h\.?265|hevc|av1|aac|flac|ac3|eac3|dts))"#
    )

    /// Matches `(2009)` or `[2020]`.
    static let delimitedYear = CompiledRegex(#"[\(\[](\d{4})[\)\]]"#)

    /// Matches standalone 4-digit year token separated by boundaries (not inside hyphenated words).
    static let bareYear = CompiledRegex(#"(?:^|[\s._\-\(\[])(\d{4})(?=$|[\s._\-\)\]])"#)

    /// Matches split parts in a movie tail (after the year) or tight trailing part/cd/disc/disk/pt tokens.
    static let splitPartAfterYear = CompiledRegex(
        #"(?:^|[\s._\-\(\[])((cd|disc|disk|part|pt)[\s._-]?(\d{1,2}))(?=$|[\s._\-\)\]])"#
    )
    static let trailingSplitPartYearless = CompiledRegex(
        #"(?:[\s._-]+)((?:cd|disc|disk|pt)[\s._-]?(\d{1,2})|part(\d{1,2}))$"#
    )

    /// Matches trailing `-GROUP` when immediately preceded by a release metadata token.
    static let trailingReleaseGroup = CompiledRegex(#"-([A-Za-z0-9]{1,24})$"#)

    /// Strong release metadata tokens used to locate where the metadata tail begins.
    static let metadataZoneToken = CompiledRegex(
        #"(?:^|[\s._\-\(\[])(2160p|1080p|720p|576p|480p|4k|uhd|bluray|blu-ray|bdrip|brrip|remux|web-dl|webdl|webrip|web-rip|hdtv|dvdrip|dvd-rip|x264|x265|h\.264|h264|h\.265|h265|hevc|av1|dovi|hdr10\+|hdr10|hdr|dts-hd(?:\.ma)?|dts|truehd|atmos|eac3|e-ac-3|e-ac3|ac3|ac-3|aac|flac)(?=$|[\s._\-\)\]])"#
    )

    /// Metadata token patterns recognised immediately before a trailing `-GROUP`.
    static let metadataTokenBeforeGroup = CompiledRegex(
        #"(?:^|[\s._\-\(\[])(?:2160p|1080p|720p|576p|480p|4k|uhd|bluray|blu-ray|bdrip|brrip|remux|web-dl|webdl|webrip|web-rip|hdtv|dvdrip|dvd-rip|x264|x265|h\.264|h264|h\.265|h265|hevc|av1|dovi|hdr10\+|hdr10|hdr|dv|dts-hd(?:\.ma)?|dts|truehd|atmos|eac3|e-ac-3|e-ac3|ac3|ac-3|aac|flac|10bit|8bit|10-bit|8-bit|5\.1|7\.1|2\.0|ddp?5\.1|ddp?2\.0|repack|proper)$"#
    )

    /// Hyphenated metadata tokens that must never have their trailing suffix mistaken for `-GROUP`.
    static let hyphenatedMetadataEnding = CompiledRegex(
        #"(?:^|[\s._\-\(\[])(?:web-dl|web-rip|blu-ray|dvd-rip|dts-hd|e-ac-3|e-ac3|ac-3|10-bit|8-bit)$"#
    )

    /// Camera and untitled clip stems for `short-clip` classification.
    static let cameraStem = CompiledRegex(
        #"^(?:IMG|DSC|DSCF|DSCN|MVI|MOV|VID|CLIP|GOPR|GP|MAH|SAM|PXL|DCIM)[_\s-]?\d+(?:[_\s-]\d+)*$|^C\d{4,}$"#
    )
    static let untitledStem = CompiledRegex(
        #"^(?:untitled|video|clip|movie|film|recording|screen[\s_-]?recording)(?:[\s_-]*\d+)?$"#
    )

    /// Season folder names that should never trigger folder-vs-filename title conflicts.
    static let seasonFolder = CompiledRegex(#"^(?:season\s*\d+|s\d{1,3}|specials)$"#)

    /// Generic container folder names ignored during folder-vs-filename conflict checks.
    static let genericParentFolders: Set<String> = [
        "movies", "movie", "films", "film", "tv", "tv shows", "tvshows", "shows", "show",
        "series", "downloads", "download", "source", "sources", "media", "videos", "video",
        "inbox", "library", "unsorted", "incoming", "completed", "complete", "temp", "tmp",
        "new folder", "desktop", "documents", "fixtures"
    ]

    /// Standalone tokens that may be noise inside bracketed tags (e.g. `[1080p]`, `[HEVC]`).
    static let bracketedMetadataToken = CompiledRegex(
        #"^(?:2160p|1080p|720p|576p|480p|4k|uhd|bluray|blu-ray|bd|bdrip|brrip|remux|web-dl|webdl|webrip|web-rip|web|hdtv|dvdrip|dvd-rip|x264|x265|h\.264|h264|h\.265|h265|hevc|av1|dovi|dv|hdr10\+|hdr10|hdr|dts-hd(?:\.ma)?|dts|truehd|atmos|eac3|e-ac-3|e-ac3|ac3|ac-3|aac|flac|10bit|8bit|10-bit|8-bit|5\.1|7\.1|2\.0|repack|proper)$"#
    )

    /// Matches CRC32 checksum brackets like `[ABC12345]`.
    static let bracketedCRC = CompiledRegex(#"\s*\[[0-9A-Fa-f]{8}\]"#, options: [])

    /// Matches bracketed or parenthesized groups for scanning tech metadata tokens.
    static let bracketGroup = CompiledRegex(#"[\(\[]([^\(\)\[\]]+)[\)\]]"#)

    /// Matches standalone season token (e.g. `S05` or `Season 05`) in daily show prefixes.
    static let standaloneSeasonToken = CompiledRegex(#"(?:^|[\s._\-\(\[])(?:S(\d{1,3})|Season[\s._-]*(\d{1,3}))(?=$|[\s._\-\)\]])"#)

    static let collapseWhitespace = CompiledRegex(#"\s+"#)
    static let leadingTrailingSeparators = CompiledRegex(#"^[\s._\-]+|[\s._\-]+$"#)
    static let nonAlphanumeric = CompiledRegex(#"[^a-z0-9]+"#)
    static let hasAsciiLetter = CompiledRegex(#"[A-Za-z]"#)
    static let trailingHexOrNoise = CompiledRegex(#"\s*[\[\(][^\[\]\(\)]+[\]\)]\s*$"#)

    // MARK: - Ordered Technical Metadata Matchers

    static let resolutionPatterns: [(CompiledRegex, String)] = [
        (CompiledRegex(#"(?:^|[\s._\-\(\[])2160p(?=$|[\s._\-\)\]])"#), "2160p"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])1080p(?=$|[\s._\-\)\]])"#), "1080p"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])720p(?=$|[\s._\-\)\]])"#), "720p"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])576p(?=$|[\s._\-\)\]])"#), "576p"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])480p(?=$|[\s._\-\)\]])"#), "480p"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])4k(?=$|[\s._\-\)\]])"#), "2160p"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])uhd(?=$|[\s._\-\)\]])"#), "2160p")
    ]

    static let sourcePatterns: [(CompiledRegex, String)] = [
        (CompiledRegex(#"(?:^|[\s._\-\(\[])remux(?=$|[\s._\-\)\]])"#), "REMUX"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])blu-?ray(?=$|[\s._\-\)\]])"#), "BluRay"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])bdrip(?=$|[\s._\-\)\]])"#), "BDRip"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])brrip(?=$|[\s._\-\)\]])"#), "BRRip"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])web-?dl(?=$|[\s._\-\)\]])"#), "WEB-DL"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])web-?rip(?=$|[\s._\-\)\]])"#), "WEBRip"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])hdtv(?=$|[\s._\-\)\]])"#), "HDTV"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])dvd-?rip(?=$|[\s._\-\)\]])"#), "DVDRip")
    ]

    static let videoCodecPatterns: [(CompiledRegex, String)] = [
        (CompiledRegex(#"(?:^|[\s._\-\(\[])x265(?=$|[\s._\-\)\]])"#), "x265"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])x264(?=$|[\s._\-\)\]])"#), "x264"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])h\.?265(?=$|[\s._\-\)\]])"#), "H.265"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])h\.?264(?=$|[\s._\-\)\]])"#), "H.264"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])hevc(?=$|[\s._\-\)\]])"#), "HEVC"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])av1(?=$|[\s._\-\)\]])"#), "AV1")
    ]

    static let hdrPatterns: [(CompiledRegex, String)] = [
        (CompiledRegex(#"(?:^|[\s._\-\(\[])dovi(?=$|[\s._\-\)\]])"#), "DoVi"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])dv(?=$|[\s._\-\)\]])"#), "DV"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])hdr10\+(?=$|[\s._\-\)\]])"#), "HDR10+"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])hdr10(?=$|[\s._\-\)\]])"#), "HDR10"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])hdr(?=$|[\s._\-\)\]])"#), "HDR")
    ]

    static let audioCodecPatterns: [(CompiledRegex, String)] = [
        (CompiledRegex(#"(?:^|[\s._\-\(\[])dts-hd(?:\.ma)?(?=$|[\s._\-\)\]])"#), "DTS-HD"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])truehd(?=$|[\s._\-\)\]])"#), "TrueHD"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])atmos(?=$|[\s._\-\)\]])"#), "Atmos"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])dts(?=$|[\s._\-\)\]])"#), "DTS"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])e-?ac-?3(?=$|[\s._\-\)\]])"#), "EAC3"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])ac-?3(?=$|[\s._\-\)\]])"#), "AC3"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])aac(?=$|[\s._\-\)\]])"#), "AAC"),
        (CompiledRegex(#"(?:^|[\s._\-\(\[])flac(?=$|[\s._\-\)\]])"#), "FLAC")
    ]

    // MARK: - Helpers

    static func splitFilename(_ filename: String, knownExtensions: Set<String>) -> (stem: String, ext: String?) {
        let base = lastPathComponent(filename)
        guard let dotIndex = base.lastIndex(of: "."), dotIndex != base.startIndex else {
            return (base, nil)
        }
        let ext = String(base[base.index(after: dotIndex)...])
        if knownExtensions.contains(ext.lowercased()) {
            return (String(base[..<dotIndex]), ext)
        }
        return (base, nil)
    }

    static func lastPathComponent(_ path: String) -> String {
        if let slash = path.lastIndex(of: "/") {
            return String(path[path.index(after: slash)...])
        }
        return path
    }

    static func isValidYear(_ year: Int, currentYear: Int) -> Bool {
        year >= 1888 && year <= (currentYear + 2)
    }

    static func isValidCalendarDate(year: Int, month: Int, day: Int, currentYear: Int) -> Bool {
        guard isValidYear(year, currentYear: currentYear),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return false
        }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.year = year
        components.month = month
        components.day = day
        guard let date = components.date else { return false }
        let verified = components.calendar!.dateComponents([.year, .month, .day], from: date)
        return verified.year == year && verified.month == month && verified.day == day
    }

    static func isSampleParentDirectory(_ name: String?) -> Bool {
        guard let name else { return false }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "sample"
    }

    static func containsSampleToken(in stem: String) -> Bool {
        sampleToken.matches(stem)
    }

    static func detectInlineExtra(in stem: String) -> (ExtraType, String)? {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for extraType in ExtraType.allCases {
            let suffix = extraType.inlineSuffix
            if lower.hasSuffix(suffix) {
                let endIdx = trimmed.index(trimmed.endIndex, offsetBy: -suffix.count)
                let prefix = String(trimmed[..<endIdx])
                return (extraType, prefix)
            }
        }
        return nil
    }

    /// Cleans scene-formatted titles (dots/underscores to spaces when no real spaces exist) without lowercasing.
    static func cleanDisplayTitle(_ raw: String) -> String? {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        // Remove standalone bracketed technical metadata tags inside title fragments.
        working = stripPureMetadataBrackets(from: working)

        let hadRealSpaces = working.contains(" ")
        working = working.replacingOccurrences(of: "_", with: " ")
        if !hadRealSpaces {
            working = working.replacingOccurrences(of: ".", with: " ")
        }

        working = collapseWhitespace.replacing(in: working, with: " ")
        working = working.trimmingCharacters(in: .whitespacesAndNewlines)

        // Trim dangling leading/trailing separators created by slicing year/episode markers.
        if hadRealSpaces {
            // Preserve trailing periods in real-spaced abbreviations like "Jr." or "Inc.".
            while working.hasSuffix(" -") || working.hasSuffix(" _") {
                working = String(working.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            while working.hasPrefix("- ") || working.hasPrefix("_ ") {
                working = String(working.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if working.hasSuffix("-") || working.hasSuffix("_") {
                working = String(working.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            working = leadingTrailingSeparators.replacing(in: working, with: "")
            working = working.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return working.isEmpty ? nil : working
    }

    /// Cleans extra titles by converting dots/underscores only when scene-formatted (no real spaces).
    static func cleanExtraTitle(_ raw: String) -> String? {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        if !working.contains(" ") && (working.contains(".") || working.contains("_")) {
            working = working
                .replacingOccurrences(of: ".", with: " ")
                .replacingOccurrences(of: "_", with: " ")
        }
        working = collapseWhitespace.replacing(in: working, with: " ")
        working = working.trimmingCharacters(in: .whitespacesAndNewlines)
        return working.isEmpty ? nil : working
    }

    static func stripPureMetadataBrackets(from text: String) -> String {
        let matches = bracketGroup.allMatches(in: text)
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let inner = bracketGroup.capture(1, in: match, text: text),
                  let fullRange = Range(match.range, in: result) else {
                continue
            }
            let tokens = inner
                .components(separatedBy: CharacterSet(charactersIn: " ._"))
                .filter { !$0.isEmpty }
            if !tokens.isEmpty && tokens.allSatisfy({ bracketedMetadataToken.matches($0) }) {
                result.removeSubrange(fullRange)
            }
        }
        return result
    }

    static func normaliseForComparison(_ text: String) -> String {
        let folded = text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        let spaced = nonAlphanumeric.replacing(in: folded, with: " ")
        return collapseWhitespace.replacing(in: spaced, with: " ").trimmingCharacters(in: .whitespaces)
    }

    static func extractTrailingReleaseGroup(from tail: String) -> (group: String?, remaining: String) {
        let trimmed = tail.trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
        guard !trimmed.isEmpty else { return (nil, trimmed) }

        // Never treat hyphenated metadata tokens (e.g. WEB-DL, DTS-HD, Blu-Ray) as a release group.
        if hyphenatedMetadataEnding.matches(trimmed) {
            return (nil, trimmed)
        }

        guard let match = trailingReleaseGroup.firstMatch(in: trimmed),
              let group = trailingReleaseGroup.capture(1, in: match, text: trimmed),
              let fullRange = Range(match.range, in: trimmed) else {
            return (nil, trimmed)
        }

        let before = String(trimmed[..<fullRange.lowerBound])
        guard metadataTokenBeforeGroup.matches(before) else {
            return (nil, trimmed)
        }

        return (group, before)
    }

    struct TechnicalMetadata: Sendable, Equatable {
        var resolution: String?
        var source: String?
        var videoCodec: String?
        var audioCodec: String?
        var hdr: String?

        var isAnySet: Bool {
            resolution != nil || source != nil || videoCodec != nil || audioCodec != nil || hdr != nil
        }
    }

    static func extractTechnicalMetadata(from text: String) -> TechnicalMetadata {
        var resolution: String?
        for (regex, value) in resolutionPatterns where regex.matches(text) {
            resolution = value
            break
        }

        var source: String?
        for (regex, value) in sourcePatterns where regex.matches(text) {
            source = value
            break
        }

        var videoCodec: String?
        for (regex, value) in videoCodecPatterns where regex.matches(text) {
            videoCodec = value
            break
        }

        var hdrTokens: [String] = []
        var matchedHDR10Plus = false
        var matchedHDR10 = false
        var matchedDoVi = false
        for (regex, value) in hdrPatterns where regex.matches(text) {
            if value == "HDR10+" {
                matchedHDR10Plus = true
                hdrTokens.append(value)
            } else if value == "HDR10" {
                if !matchedHDR10Plus {
                    matchedHDR10 = true
                    hdrTokens.append(value)
                }
            } else if value == "HDR" {
                if !matchedHDR10Plus && !matchedHDR10 {
                    hdrTokens.append(value)
                }
            } else if value == "DoVi" {
                matchedDoVi = true
                hdrTokens.append(value)
            } else if value == "DV" {
                if !matchedDoVi {
                    hdrTokens.append(value)
                }
            }
        }
        let hdr = hdrTokens.isEmpty ? nil : hdrTokens.joined(separator: " ")

        var audioTokens: [String] = []
        var matchedDTSHD = false
        var matchedEAC3 = false
        for (regex, value) in audioCodecPatterns where regex.matches(text) {
            if value == "DTS-HD" {
                matchedDTSHD = true
                audioTokens.append(value)
            } else if value == "DTS" {
                if !matchedDTSHD {
                    audioTokens.append(value)
                }
            } else if value == "EAC3" {
                matchedEAC3 = true
                audioTokens.append(value)
            } else if value == "AC3" {
                if !matchedEAC3 {
                    audioTokens.append(value)
                }
            } else {
                audioTokens.append(value)
            }
        }
        let audioCodec = audioTokens.isEmpty ? nil : audioTokens.joined(separator: " ")

        return TechnicalMetadata(
            resolution: resolution,
            source: source,
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            hdr: hdr
        )
    }

    static func isPotentialBracketedReleaseGroup(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if pureYear.matches(trimmed) { return false }
        if bracketedMetadataToken.matches(trimmed) { return false }
        return true
    }

    static func hasAmbiguousAlternateEpisodeContext(
        prefix: String?,
        season: Int,
        episodeStart: Int,
        episodeEnd: Int
    ) -> Bool {
        guard let prefix, !prefix.isEmpty else { return true }
        if season > 30 || episodeStart <= 0 || episodeEnd < episodeStart || episodeEnd > 99 {
            return true
        }
        // Common aspect-ratio / dimension-like clashes without an explicit Sxx token.
        let ambiguousPairs: Set<String> = ["16x10", "16x12", "4x16", "10x16"]
        if ambiguousPairs.contains("\(season)x\(episodeStart)") {
            return true
        }
        return false
    }
}
