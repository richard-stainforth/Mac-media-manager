import Foundation

public struct BookmarkResolution: Sendable, Equatable {
    public let url: URL
    public let isStale: Bool
    public let refreshedData: Data?

    public init(url: URL, isStale: Bool, refreshedData: Data? = nil) {
        self.url = url
        self.isStale = isStale
        self.refreshedData = refreshedData
    }
}

public protocol BookmarkPersisting: Sendable {
    func createBookmark(for url: URL) throws -> Data
    func resolveBookmark(_ data: Data, fallbackPath: String?) throws -> BookmarkResolution
    func startAccessing(_ url: URL) -> Bool
    func stopAccessing(_ url: URL)
}

public enum BookmarkError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidBookmarkData
    case pathUnavailable

    public var description: String {
        switch self {
        case .invalidBookmarkData:
            return "Stored folder bookmark data could not be decoded."
        case .pathUnavailable:
            return "Stored folder path is no longer available."
        }
    }
}

/// Cross-platform fallback used in headless CLI contexts and unit tests.
public struct PlainPathBookmarkStore: BookmarkPersisting, Sendable {
    public init() {}

    public func createBookmark(for url: URL) throws -> Data {
        Data(url.standardizedFileURL.path.utf8)
    }

    public func resolveBookmark(_ data: Data, fallbackPath: String?) throws -> BookmarkResolution {
        if let decoded = String(data: data, encoding: .utf8), !decoded.isEmpty {
            return BookmarkResolution(url: URL(fileURLWithPath: decoded, isDirectory: true), isStale: false)
        }
        if let fallbackPath, !fallbackPath.isEmpty {
            return BookmarkResolution(url: URL(fileURLWithPath: fallbackPath, isDirectory: true), isStale: true)
        }
        throw BookmarkError.invalidBookmarkData
    }

    public func startAccessing(_ url: URL) -> Bool {
        true
    }

    public func stopAccessing(_ url: URL) {}
}
