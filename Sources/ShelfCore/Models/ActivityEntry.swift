import Foundation

public enum ActivityLevel: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case info
    case warning
    case error
}

public enum ActivityCategory: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case scan
    case probe
    case tmdb
    case plan
    case apply
    case undo
    case duplicate
    case trash
    case poster
    case system
}

public struct ActivityEntry: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var level: ActivityLevel
    public var category: ActivityCategory
    public var message: String
    public var detail: String?
    public var createdAt: Date

    public init(
        id: Int64? = nil,
        level: ActivityLevel,
        category: ActivityCategory,
        message: String,
        detail: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.level = level
        self.category = category
        self.message = message
        self.detail = detail
        self.createdAt = createdAt
    }
}
