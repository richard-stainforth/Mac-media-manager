import Foundation

public enum ApplyMode: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case move = "move"
    case copy = "copy"

    public var displayName: String {
        switch self {
        case .move:
            return "Move"
        case .copy:
            return "Copy"
        }
    }
}

public enum PlanStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case draft = "draft"
    case applied = "applied"
    case partiallyApplied = "partially_applied"
    case superseded = "superseded"
    case cancelled = "cancelled"
}

public enum PlanOperationKind: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case createDirectory = "create_directory"
    case rename = "rename"
    case move = "move"
    case copy = "copy"

    public var displayLabel: String {
        switch self {
        case .createDirectory:
            return "Create Folder"
        case .rename:
            return "Rename"
        case .move:
            return "Move"
        case .copy:
            return "Copy"
        }
    }
}

public enum CollisionStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case none = "none"
    case collision = "collision"
    case caseOnlyRename = "case_only_rename"
    case outsideRoot = "outside_root"
    case excluded = "excluded"
}

public enum ExecutionStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case pending = "pending"
    case applied = "applied"
    case skipped = "skipped"
    case failed = "failed"
}

public struct PlanOperation: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var planID: Int64?
    public var sequenceNo: Int
    public var opKind: PlanOperationKind
    public var mediaItemID: Int64?
    public var companionFileID: Int64?
    public var destinationRootID: Int64
    public var fromPath: String?
    public var toPath: String
    public var reason: String
    public var isSelected: Bool
    public var collisionStatus: CollisionStatus
    public var collisionDetail: String?
    public var executionStatus: ExecutionStatus
    public var errorMessage: String?

    public init(
        id: Int64? = nil,
        planID: Int64? = nil,
        sequenceNo: Int,
        opKind: PlanOperationKind,
        mediaItemID: Int64? = nil,
        companionFileID: Int64? = nil,
        destinationRootID: Int64,
        fromPath: String? = nil,
        toPath: String,
        reason: String,
        isSelected: Bool = true,
        collisionStatus: CollisionStatus = .none,
        collisionDetail: String? = nil,
        executionStatus: ExecutionStatus = .pending,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.planID = planID
        self.sequenceNo = sequenceNo
        self.opKind = opKind
        self.mediaItemID = mediaItemID
        self.companionFileID = companionFileID
        self.destinationRootID = destinationRootID
        self.fromPath = fromPath
        self.toPath = toPath
        self.reason = reason
        self.isSelected = isSelected
        self.collisionStatus = collisionStatus
        self.collisionDetail = collisionDetail
        self.executionStatus = executionStatus
        self.errorMessage = errorMessage
    }
}

public struct OrganisePlan: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var mode: ApplyMode
    public var isDryRun: Bool
    public var status: PlanStatus
    public var operations: [PlanOperation]
    public var operationCount: Int
    public var collisionCount: Int
    public var createdAt: Date
    public var appliedAt: Date?

    public init(
        id: Int64? = nil,
        mode: ApplyMode = .move,
        isDryRun: Bool = true,
        status: PlanStatus = .draft,
        operations: [PlanOperation] = [],
        operationCount: Int? = nil,
        collisionCount: Int? = nil,
        createdAt: Date = Date(),
        appliedAt: Date? = nil
    ) {
        self.id = id
        self.mode = mode
        self.isDryRun = isDryRun
        self.status = status
        self.operations = operations
        self.operationCount = operationCount ?? operations.count
        self.collisionCount = collisionCount ?? operations.filter { $0.collisionStatus == .collision || $0.collisionStatus == .outsideRoot }.count
        self.createdAt = createdAt
        self.appliedAt = appliedAt
    }
}

public struct PlanApplyReport: Sendable, Equatable {
    public var planID: Int64?
    public var batchID: Int64?
    public var isDryRun: Bool
    public var appliedCount: Int
    public var skippedCount: Int
    public var failedCount: Int
    public var errors: [String]
    public var skippedReasons: [String]

    public init(
        planID: Int64? = nil,
        batchID: Int64? = nil,
        isDryRun: Bool,
        appliedCount: Int = 0,
        skippedCount: Int = 0,
        failedCount: Int = 0,
        errors: [String] = [],
        skippedReasons: [String] = []
    ) {
        self.planID = planID
        self.batchID = batchID
        self.isDryRun = isDryRun
        self.appliedCount = appliedCount
        self.skippedCount = skippedCount
        self.failedCount = failedCount
        self.errors = errors
        self.skippedReasons = skippedReasons
    }
}
