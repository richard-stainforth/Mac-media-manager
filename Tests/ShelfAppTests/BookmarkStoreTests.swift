import Foundation
import ShelfCore
import Testing
@testable import ShelfApp

@Suite("MacBookmarkStore")
struct BookmarkStoreTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shelf-bookmark-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Round-trip creates and resolves directory bookmark")
    func roundTripCreatesAndResolvesDirectoryBookmark() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MacBookmarkStore()
        let data = try store.createBookmark(for: tempDir)
        #expect(!data.isEmpty)

        let resolution = try store.resolveBookmark(data, fallbackPath: nil)
        #expect(resolution.url.standardizedFileURL.path == tempDir.standardizedFileURL.path)

        let accessed = store.startAccessing(resolution.url)
        if accessed {
            store.stopAccessing(resolution.url)
        } else {
            // In unsigned CLI contexts startAccessing returns false; stopAccessing must be a safe no-op.
            store.stopAccessing(resolution.url)
        }
        store.stopAllAccessing()
    }

    @Test("Gracefully resolves plain UTF-8 path bookmark in CLI fallback mode")
    func plainPathCLIFallbackResolvesEncodedPath() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MacBookmarkStore(allowPlainPathFallback: true)
        let plainData = Data(tempDir.standardizedFileURL.path.utf8)
        let resolution = try store.resolveBookmark(plainData, fallbackPath: nil)

        #expect(resolution.url.standardizedFileURL.path == tempDir.standardizedFileURL.path)
        #expect(resolution.isStale == false)
    }

    @Test("Empty bookmark falls back to stored path, marks stale, and refreshes data")
    func fallbackPathMarksStaleAndRefreshesWhenDirectoryExists() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MacBookmarkStore()
        let resolution = try store.resolveBookmark(Data(), fallbackPath: tempDir.path)

        #expect(resolution.url.standardizedFileURL.path == tempDir.standardizedFileURL.path)
        #expect(resolution.isStale == true)
        #expect(resolution.refreshedData != nil)
    }

    @Test("Invalid bookmark without fallback path throws invalidBookmarkData")
    func invalidBookmarkWithoutFallbackThrows() {
        let store = MacBookmarkStore()
        #expect(throws: BookmarkError.invalidBookmarkData) {
            _ = try store.resolveBookmark(Data("not-a-bookmark".utf8), fallbackPath: nil)
        }
    }

    @Test("Disabling plain-path fallback rejects UTF-8 path bookmarks")
    func plainPathDisabledRejectsPlainUTF8Bookmark() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MacBookmarkStore(allowPlainPathFallback: false)
        let plainData = Data(tempDir.standardizedFileURL.path.utf8)
        #expect(throws: BookmarkError.invalidBookmarkData) {
            _ = try store.resolveBookmark(plainData, fallbackPath: nil)
        }
    }
}
