import Foundation

public enum FileCategory: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case video
    case subtitle
    case artwork
    case nfo
    case packed
    case music
    case audiobook
    case photo
    case other

    public var isInventoryMediaItem: Bool {
        switch self {
        case .video, .packed, .music, .audiobook, .photo:
            return true
        case .subtitle, .artwork, .nfo, .other:
            return false
        }
    }

    public var displayLabel: String {
        switch self {
        case .video:
            return "Video"
        case .subtitle:
            return "Subtitle"
        case .artwork:
            return "Artwork"
        case .nfo:
            return "NFO"
        case .packed:
            return "packed — not renamed"
        case .music:
            return "music"
        case .audiobook:
            return "audiobook"
        case .photo:
            return "photo"
        case .other:
            return "other"
        }
    }
}

public enum VideoClassification: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case movie = "movie"
    case tvEpisode = "tv-episode"
    case extra = "extra"
    case sample = "sample"
    case shortClip = "short-clip"
    case unknown = "unknown"

    public var displayLabel: String {
        rawValue
    }
}

public enum ExtraType: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case behindTheScenes = "behindthescenes"
    case deleted = "deleted"
    case featurette = "featurette"
    case interview = "interview"
    case scene = "scene"
    case short = "short"
    case trailer = "trailer"
    case other = "other"

    public var inlineSuffix: String {
        "-\(rawValue)"
    }

    public var subfolderName: String {
        switch self {
        case .behindTheScenes:
            return "Behind The Scenes"
        case .deleted:
            return "Deleted Scenes"
        case .featurette:
            return "Featurettes"
        case .interview:
            return "Interviews"
        case .scene:
            return "Scenes"
        case .short:
            return "Shorts"
        case .trailer:
            return "Trailers"
        case .other:
            return "Other"
        }
    }

    public static func fromInlineSuffix(_ suffix: String) -> ExtraType? {
        let lower = suffix.lowercased()
        return allCases.first { $0.inlineSuffix == lower || $0.rawValue == lower }
    }

    public static func fromSubfolderName(_ name: String) -> ExtraType? {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allCases.first { $0.subfolderName.lowercased() == lower }
    }
}

public enum ReviewStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case pending = "pending"
    case ready = "ready"
    case needsReview = "needs_review"
    case confirmed = "confirmed"
    case flagged = "flagged"
    case ignored = "ignored"

    public var uiLabel: String {
        switch self {
        case .pending:
            return "pending"
        case .ready:
            return "ready"
        case .needsReview:
            return "needs-review"
        case .confirmed:
            return "confirmed"
        case .flagged:
            return "flagged"
        case .ignored:
            return "ignored"
        }
    }
}
