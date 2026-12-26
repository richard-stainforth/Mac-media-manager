import Foundation

public enum JournalBatchMode: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case move = "move"
    case copy = "copy"
    case posterDownload = "poster_download"
}

public enum JournalBatchStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case applied = "applied"
    case partiallyApplied = "partially_applied"
    case undone = "undone"
    case partiallyUndone = "partially_undone"
}

public enum JournalOperationKind: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case createDirectory = "create_directory"
    case rename = "rename"
    case move = "move"
    case copy = "copy"
    case posterDownload = "poster_download"
}

public enum UndoStatus: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case notUndone = "not_undone"
    case undone = "undone"
    case skippedModified = "skipped_modified"
    case skippedOccupied = "skipped_occupied"
    case skippedMissing = "skipped_missing"
    case skippedNonEmpty = "skipped_non_empty"
    case skippedCopy = "skipped_copy"
    case skippedDownload = "skipped_download"
    case failed = "failed"
}

public struct JournalBatch: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var planID: Int64?
    public var mode: JournalBatchMode
    public var status: JournalBatchStatus
    public var entryCount: Int
    public var appliedAt: Date
    public var undoneAt: Date?

    public init(
        id: Int64? = nil,
        planID: Int64? = nil,
        mode: JournalBatchMode,
        status: JournalBatchStatus,
        entryCount: Int,
        appliedAt: Date = Date(),
        undoneAt: Date? = nil
    ) {
        self.id = id
        self.planID = planID
        self.mode = mode
        self.status = status
        self.entryCount = entryCount
        self.appliedAt = appliedAt
        self.undoneAt = undoneAt
    }
}

public struct JournalEntry: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var batchID: Int64?
    public var sequenceNo: Int
    public var opKind: JournalOperationKind
    public var fromPath: String?
    public var toPath: String
    public var wasCrossVolume: Bool
    public var appliedDestSize: Int64?
    public var appliedDestMtimeNs: Int64?
    public var undoStatus: UndoStatus
    public var undoDetail: String?
    public var createdAt: Date

    public init(
        id: Int64? = nil,
        batchID: Int64? = nil,
        sequenceNo: Int,
        opKind: JournalOperationKind,
        fromPath: String? = nil,
        toPath: String,
        wasCrossVolume: Bool = false,
        appliedDestSize: Int64? = nil,
        appliedDestMtimeNs: Int64? = nil,
        undoStatus: UndoStatus = .notUndone,
        undoDetail: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.batchID = batchID
        self.sequenceNo = sequenceNo
        self.opKind = opKind
        self.fromPath = fromPath
        self.toPath = toPath
        self.wasCrossVolume = wasCrossVolume
        self.appliedDestSize = appliedDestSize
        self.appliedDestMtimeNs = appliedDestMtimeNs
        self.undoStatus = undoStatus
        self.undoDetail = undoDetail
        self.createdAt = createdAt
    }
}

public struct UndoReport: Sendable, Equatable {
    public var batchID: Int64?
    public var undoneCount: Int
    public var skippedCount: Int
    public var failedCount: Int
    public var messages: [String]
    public var entryStatuses: [UndoStatus]

    public init(
        batchID: Int64? = nil,
        undoneCount: Int = 0,
        skippedCount: Int = 0,
        failedCount: Int = 0,
        messages: [String] = [],
        entryStatuses: [UndoStatus] = []
    ) {
        self.batchID = batchID
        self.undoneCount = undoneCount
        self.skippedCount = skippedCount
        self.failedCount = failedCount
        self.messages = messages
        self.entryStatuses = entryStatuses
    }
}
