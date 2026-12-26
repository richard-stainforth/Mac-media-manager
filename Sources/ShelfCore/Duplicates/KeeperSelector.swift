import Foundation

public struct KeeperRecommendation: Sendable, Equatable {
    public let mediaItemID: Int64
    public let reason: String
    public let score: Int

    public init(mediaItemID: Int64, reason: String, score: Int) {
        self.mediaItemID = mediaItemID
        self.reason = reason
        self.score = score
    }
}

public struct KeeperSelector: Sendable {
    public init() {}

    /// Selects exactly one keeper from `items` using deterministic priority rules from SPEC.md §7:
    /// 1. Already sitting at its canonical Plex library path inside a destination root.
    /// 2. Located inside a configured destination root (`moviesDestination` or `tvShowsDestination`).
    /// 3. Informative filename score (`{tmdb-...}`, `{edition-...}`, year, resolution, source, codec, HDR).
    /// 4. Shortest `absolutePath`, then lexicographical `absolutePath`.
    public func recommendKeeper(among items: [MediaItem], roots: [LibraryRoot]) -> KeeperRecommendation {
        precondition(!items.isEmpty, "KeeperSelector requires at least one media item.")

        let destinationRoots = roots.filter { $0.role.isDestination }
        let parser = ReleaseParser()

        let candidates = items.map { item -> CandidateEvaluation in
            let isCanonical = Self.isAtCanonicalPlexPath(item, destinationRoots: destinationRoots)
            let containingDestination = destinationRoots.first { Self.isPath(item.absolutePath, insideRoot: $0.path) }
            let tier: Int
            if isCanonical {
                tier = 2
            } else if containingDestination != nil {
                tier = 1
            } else {
                tier = 0
            }

            let filenameEvaluation = Self.scoreFilename(for: item, parser: parser)
            let normalizedPath = Self.normalizedPath(item.absolutePath)

            return CandidateEvaluation(
                item: item,
                tier: tier,
                destinationRole: containingDestination?.role,
                filenameScore: filenameEvaluation.score,
                filenameSignals: filenameEvaluation.signals,
                pathLength: normalizedPath.count,
                sortPath: item.absolutePath
            )
        }

        let winner = candidates.min { lhs, rhs in
            if lhs.tier != rhs.tier {
                return lhs.tier > rhs.tier
            }
            if lhs.filenameScore != rhs.filenameScore {
                return lhs.filenameScore > rhs.filenameScore
            }
            if lhs.pathLength != rhs.pathLength {
                return lhs.pathLength < rhs.pathLength
            }
            return lhs.sortPath < rhs.sortPath
        }!

        let reason = Self.reason(for: winner, among: candidates)
        return KeeperRecommendation(
            mediaItemID: winner.item.id ?? 0,
            reason: reason,
            score: winner.filenameScore
        )
    }

    private struct CandidateEvaluation {
        let item: MediaItem
        let tier: Int
        let destinationRole: LibraryRootRole?
        let filenameScore: Int
        let filenameSignals: [String]
        let pathLength: Int
        let sortPath: String
    }

    private static func scoreFilename(
        for item: MediaItem,
        parser: ReleaseParser
    ) -> (score: Int, signals: [String]) {
        let parsed = parser.parse(filename: item.filename)
        var score = 0
        var signals: [String] = []

        if item.parsedTMDBID != nil || parsed.existingTMDBID != nil {
            score += 40
            signals.append("TMDB ID")
        }
        if isNonEmpty(item.parsedEdition) || isNonEmpty(parsed.edition) {
            score += 20
            signals.append("edition")
        }
        if item.parsedYear != nil || parsed.year != nil {
            score += 15
            signals.append("year")
        }
        if isNonEmpty(item.parsedResolution) || isNonEmpty(parsed.parsedResolution) {
            score += 10
            signals.append("resolution")
        }
        if isNonEmpty(item.parsedSource) || isNonEmpty(parsed.source) {
            score += 8
            signals.append("source")
        }
        if isNonEmpty(item.parsedVideoCodec)
            || isNonEmpty(item.parsedAudioCodec)
            || isNonEmpty(parsed.videoCodec)
            || isNonEmpty(parsed.audioCodec) {
            score += 5
            signals.append("codec")
        }
        if isNonEmpty(item.parsedHDR) || isNonEmpty(parsed.hdr) {
            score += 3
            signals.append("HDR")
        }

        return (score: score, signals: signals)
    }

    private static func reason(for winner: CandidateEvaluation, among candidates: [CandidateEvaluation]) -> String {
        switch winner.tier {
        case 2:
            return "Already at canonical Plex library path"
        case 1:
            if let role = winner.destinationRole {
                return "Located inside configured \(role.displayName) destination root"
            }
            return "Located inside configured destination root"
        default:
            let hasHigherFilenameScore = candidates.contains {
                $0.sortPath != winner.sortPath && $0.tier == winner.tier && $0.filenameScore < winner.filenameScore
            }
            if winner.filenameScore > 0 && hasHigherFilenameScore {
                return "Most informative filename (\(winner.filenameSignals.joined(separator: ", ")))"
            }
            if winner.filenameScore > 0 && candidates.allSatisfy({ $0.tier == winner.tier && $0.filenameScore == winner.filenameScore }) {
                return "Shortest path tie-breaker (informative filename score \(winner.filenameScore))"
            }
            let hasLongerPath = candidates.contains {
                $0.sortPath != winner.sortPath && $0.tier == winner.tier && $0.filenameScore == winner.filenameScore && $0.pathLength > winner.pathLength
            }
            if hasLongerPath {
                return "Shortest path tie-breaker"
            }
            return "Lexicographical path tie-breaker"
        }
    }

    private static func isAtCanonicalPlexPath(_ item: MediaItem, destinationRoots: [LibraryRoot]) -> Bool {
        guard let rawProposed = item.proposedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawProposed.isEmpty else {
            return false
        }
        let normActual = normalizedPath(item.absolutePath)
        guard !normActual.isEmpty else { return false }

        if rawProposed.hasPrefix("/") {
            let normProposed = normalizedPath(rawProposed)
            guard normProposed == normActual else { return false }
            return destinationRoots.contains { isPath(normProposed, insideRoot: $0.path) }
        }

        for root in destinationRoots {
            let normRoot = normalizedPath(root.path)
            guard !normRoot.isEmpty else { continue }
            let resolved = normalizedPath(
                URL(fileURLWithPath: normRoot, isDirectory: true)
                    .appendingPathComponent(rawProposed)
                    .path
            )
            if isPath(resolved, insideRoot: normRoot) && resolved == normActual {
                return true
            }
        }
        return false
    }

    private static func isPath(_ candidate: String, insideRoot rootPath: String) -> Bool {
        let normCandidate = normalizedPath(candidate)
        let normRoot = normalizedPath(rootPath)
        guard !normCandidate.isEmpty, !normRoot.isEmpty else { return false }
        if normRoot == "/" {
            return normCandidate.hasPrefix("/")
        }
        return normCandidate == normRoot || normCandidate.hasPrefix(normRoot + "/")
    }

    private static func normalizedPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if standardized.count > 1 && standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    private static func isNonEmpty(_ value: String?) -> Bool {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !trimmed.isEmpty
    }
}
