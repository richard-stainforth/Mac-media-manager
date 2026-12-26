import Foundation
import os
import ShelfCore

/// macOS `BookmarkPersisting` implementation backed by security-scoped bookmarks.
/// Falls back to a plain UTF-8 path bookmark in unsigned CLI contexts (such as `swift test`)
/// where `.withSecurityScope` creation or resolution is unavailable.
final class MacBookmarkStore: BookmarkPersisting, Sendable {
    private struct AccessRecord: Sendable {
        var url: URL
        var count: Int
    }

    private let fallback = PlainPathBookmarkStore()
    private let allowPlainPathFallback: Bool
    private let activeAccessRecords = OSAllocatedUnfairLock<[String: AccessRecord]>(initialState: [:])

    init(allowPlainPathFallback: Bool = true) {
        self.allowPlainPathFallback = allowPlainPathFallback
    }

    func createBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            guard allowPlainPathFallback else {
                throw error
            }
            return try fallback.createBookmark(for: url)
        }
    }

    func resolveBookmark(_ data: Data, fallbackPath: String?) throws -> BookmarkResolution {
        if !data.isEmpty {
            var isStale = false
            if let resolvedURL = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let refreshedData = isStale ? (try? createBookmark(for: resolvedURL)) : nil
                return BookmarkResolution(
                    url: resolvedURL,
                    isStale: isStale,
                    refreshedData: refreshedData
                )
            }

            if allowPlainPathFallback,
               let decodedPath = String(data: data, encoding: .utf8),
               decodedPath.hasPrefix("/"),
               !decodedPath.contains("\0")
            {
                let url = URL(fileURLWithPath: decodedPath, isDirectory: true)
                return BookmarkResolution(url: url, isStale: false, refreshedData: nil)
            }
        }

        if let fallbackPath,
           !fallbackPath.isEmpty,
           fallbackPath.hasPrefix("/")
        {
            let url = URL(fileURLWithPath: fallbackPath, isDirectory: true)
            let refreshedData: Data? = FileManager.default.fileExists(atPath: fallbackPath)
                ? (try? createBookmark(for: url))
                : nil
            return BookmarkResolution(
                url: url,
                isStale: true,
                refreshedData: refreshedData
            )
        }

        throw BookmarkError.invalidBookmarkData
    }

    func startAccessing(_ url: URL) -> Bool {
        guard url.startAccessingSecurityScopedResource() else {
            return false
        }
        let key = url.standardizedFileURL.path
        activeAccessRecords.withLock { records in
            if var existing = records[key] {
                existing.count += 1
                records[key] = existing
            } else {
                records[key] = AccessRecord(url: url, count: 1)
            }
        }
        return true
    }

    func stopAccessing(_ url: URL) {
        let key = url.standardizedFileURL.path
        let urlToStop = activeAccessRecords.withLock { records -> URL? in
            guard var existing = records[key], existing.count > 0 else {
                return nil
            }
            let target = existing.url
            if existing.count == 1 {
                records.removeValue(forKey: key)
            } else {
                existing.count -= 1
                records[key] = existing
            }
            return target
        }
        urlToStop?.stopAccessingSecurityScopedResource()
    }

    /// Balances all currently active security-scoped resource accesses on shutdown or reload.
    func stopAllAccessing() {
        let drained = activeAccessRecords.withLock { records -> [AccessRecord] in
            let values = Array(records.values)
            records.removeAll()
            return values
        }
        for record in drained {
            for _ in 0..<record.count {
                record.url.stopAccessingSecurityScopedResource()
            }
        }
    }

    deinit {
        let drained = activeAccessRecords.withLock { records -> [AccessRecord] in
            let values = Array(records.values)
            records.removeAll()
            return values
        }
        for record in drained {
            for _ in 0..<record.count {
                record.url.stopAccessingSecurityScopedResource()
            }
        }
    }
}
