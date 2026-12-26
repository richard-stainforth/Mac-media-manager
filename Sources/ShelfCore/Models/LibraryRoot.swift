import Foundation

public enum LibraryRootRole: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case source = "source"
    case moviesDestination = "movies_destination"
    case tvShowsDestination = "tv_destination"

    public var isDestination: Bool {
        switch self {
        case .moviesDestination, .tvShowsDestination:
            return true
        case .source:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .source:
            return "Source"
        case .moviesDestination:
            return "Movies"
        case .tvShowsDestination:
            return "TV Shows"
        }
    }
}

public struct LibraryRoot: Sendable, Codable, Identifiable, Equatable, Hashable {
    public var id: Int64?
    public var role: LibraryRootRole
    public var displayName: String
    public var path: String
    public var bookmarkData: Data?
    public var bookmarkStale: Bool
    public var lastScannedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: Int64? = nil,
        role: LibraryRootRole,
        displayName: String,
        path: String,
        bookmarkData: Data? = nil,
        bookmarkStale: Bool = false,
        lastScannedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.displayName = displayName
        self.path = path
        self.bookmarkData = bookmarkData
        self.bookmarkStale = bookmarkStale
        self.lastScannedAt = lastScannedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
