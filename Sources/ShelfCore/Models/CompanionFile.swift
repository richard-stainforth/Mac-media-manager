import Foundation

public enum CompanionKind: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case subtitle = "subtitle"
    case vobsubSub = "vobsub_sub"
    case vobsubIdx = "vobsub_idx"
    case artwork = "artwork"
    case nfo = "nfo"
}

public struct CompanionFile: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var rootID: Int64
    public var mediaItemID: Int64?
    public var absolutePath: String
    public var filename: String
    public var fileExtension: String
    public var kind: CompanionKind
    /// Language code, optionally including preserved Plex modifier suffix such as "en.forced" or "en.sdh".
    public var languageCode: String?
    public var pairKey: String?
    public var fileSize: Int64
    public var mtimeNs: Int64
    public var proposedPath: String?
    public var needsReview: Bool
    public var isPresent: Bool
    public var lastSeenAt: Date
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64? = nil,
        rootID: Int64,
        mediaItemID: Int64? = nil,
        absolutePath: String,
        filename: String,
        fileExtension: String,
        kind: CompanionKind,
        languageCode: String? = nil,
        pairKey: String? = nil,
        fileSize: Int64,
        mtimeNs: Int64,
        proposedPath: String? = nil,
        needsReview: Bool = false,
        isPresent: Bool = true,
        lastSeenAt: Date = Date(),
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.rootID = rootID
        self.mediaItemID = mediaItemID
        self.absolutePath = absolutePath
        self.filename = filename
        self.fileExtension = fileExtension
        self.kind = kind
        self.languageCode = languageCode
        self.pairKey = pairKey
        self.fileSize = fileSize
        self.mtimeNs = mtimeNs
        self.proposedPath = proposedPath
        self.needsReview = needsReview
        self.isPresent = isPresent
        self.lastSeenAt = lastSeenAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
