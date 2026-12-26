import Foundation

public struct TrashedFileOutcome: Sendable, Equatable, Hashable {
    public let originalPath: String
    public let trashedPath: String?

    public init(originalPath: String, trashedPath: String? = nil) {
        self.originalPath = originalPath
        self.trashedPath = trashedPath
    }
}

public enum FileTrashError: Error, Sendable, Equatable, CustomStringConvertible {
    case fileMissing(String)
    case recycleFailed(path: String, message: String)

    public var description: String {
        switch self {
        case let .fileMissing(path):
            return "File does not exist and could not be moved to Trash: \(path)"
        case let .recycleFailed(path, message):
            return "Could not move '\(path)' to Trash: \(message)"
        }
    }
}

/// Platform abstraction for moving files to Trash. Implementations must never call `rm` or `removeItem`.
public protocol FileTrashing: Sendable {
    func moveToTrash(_ urls: [URL]) async throws -> [TrashedFileOutcome]
}
