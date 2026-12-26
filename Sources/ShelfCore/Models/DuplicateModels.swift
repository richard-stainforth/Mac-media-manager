import Foundation

public enum DuplicateMemberStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case active = "active"
    case trashed = "trashed"
    case missing = "missing"
}

public struct DuplicateMember: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var groupID: Int64?
    public var mediaItemID: Int64
    public var isKeeper: Bool
    public var keeperReason: String?
    public var memberStatus: DuplicateMemberStatus
    public var trashedAt: Date?
    /// Transient convenience field populated when loading groups for display/actions.
    public var item: MediaItem?

    public init(
        id: Int64? = nil,
        groupID: Int64? = nil,
        mediaItemID: Int64,
        isKeeper: Bool = false,
        keeperReason: String? = nil,
        memberStatus: DuplicateMemberStatus = .active,
        trashedAt: Date? = nil,
        item: MediaItem? = nil
    ) {
        self.id = id
        self.groupID = groupID
        self.mediaItemID = mediaItemID
        self.isKeeper = isKeeper
        self.keeperReason = keeperReason
        self.memberStatus = memberStatus
        self.trashedAt = trashedAt
        self.item = item
    }
}

public struct DuplicateGroup: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var sha256: String
    public var fileSize: Int64
    public var memberCount: Int
    public var detectedAt: Date
    public var members: [DuplicateMember]

    public var activeMembers: [DuplicateMember] {
        members.filter { $0.memberStatus == .active }
    }

    public var keeperMember: DuplicateMember? {
        activeMembers.first { $0.isKeeper } ?? activeMembers.first
    }

    public var nonKeeperActiveMembers: [DuplicateMember] {
        guard let keeperID = keeperMember?.mediaItemID else { return [] }
        return activeMembers.filter { $0.mediaItemID != keeperID }
    }

    public init(
        id: Int64? = nil,
        sha256: String,
        fileSize: Int64,
        memberCount: Int? = nil,
        detectedAt: Date = Date(),
        members: [DuplicateMember] = []
    ) {
        self.id = id
        self.sha256 = sha256
        self.fileSize = fileSize
        self.memberCount = memberCount ?? members.filter { $0.memberStatus == .active }.count
        self.detectedAt = detectedAt
        self.members = members
    }
}

public enum HashFunnelStage: String, Sendable, Equatable {
    case groupingBySize
    case partialHash
    case fullHash
    case complete
}

public struct HashProgress: Sendable, Equatable {
    public var stage: HashFunnelStage
    public var completedFiles: Int
    public var totalFiles: Int
    public var bytesHashed: Int64
    public var totalBytesToHash: Int64
    public var currentFilePath: String?

    public var fractionCompleted: Double {
        guard totalBytesToHash > 0 else { return stage == .complete ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(bytesHashed) / Double(totalBytesToHash)))
    }

    public init(
        stage: HashFunnelStage,
        completedFiles: Int,
        totalFiles: Int,
        bytesHashed: Int64,
        totalBytesToHash: Int64,
        currentFilePath: String? = nil
    ) {
        self.stage = stage
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.bytesHashed = bytesHashed
        self.totalBytesToHash = totalBytesToHash
        self.currentFilePath = currentFilePath
    }
}

public struct TrashBatchRequest: Sendable, Equatable {
    public var mediaItemIDs: [Int64]
    public var typedConfirmationCount: String

    public init(mediaItemIDs: [Int64], typedConfirmationCount: String) {
        self.mediaItemIDs = mediaItemIDs
        self.typedConfirmationCount = typedConfirmationCount
    }
}

public struct TrashResult: Sendable, Equatable {
    public var trashedPaths: [String]
    public var remainingGroupCount: Int
    public var clearedGroupCount: Int

    public init(trashedPaths: [String], remainingGroupCount: Int, clearedGroupCount: Int) {
        self.trashedPaths = trashedPaths
        self.remainingGroupCount = remainingGroupCount
        self.clearedGroupCount = clearedGroupCount
    }
}
