import AppKit
import Foundation
import ShelfCore

/// macOS `FileTrashing` implementation using `NSWorkspace.shared.recycle(_:completionHandler:)`.
/// Never invokes `rm`, `unlink`, or `FileManager.removeItem`.
final class MacTrashService: FileTrashing, Sendable {
    init() {}

    func moveToTrash(_ urls: [URL]) async throws -> [TrashedFileOutcome] {
        guard !urls.isEmpty else {
            return []
        }

        // Verify every target exists before asking Finder/AppKit to recycle the batch.
        for url in urls {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw FileTrashError.fileMissing(url.path)
            }
        }

        let targetURLs = urls
        let firstPath = urls.first?.path ?? ""

        return try await withCheckedThrowingContinuation { continuation in
            // Execute nonisolated because AppKit may invoke the recycle completion handler off the main actor.
            NSWorkspace.shared.recycle(targetURLs) { recycledURLs, error in
                if let error {
                    continuation.resume(
                        throwing: FileTrashError.recycleFailed(
                            path: firstPath,
                            message: error.localizedDescription
                        )
                    )
                    return
                }

                var trashedByPath: [String: String] = [:]
                for (original, trashed) in recycledURLs {
                    trashedByPath[original.standardizedFileURL.path] = trashed.path
                    trashedByPath[original.resolvingSymlinksInPath().standardizedFileURL.path] = trashed.path
                }

                let outcomes = targetURLs.map { url in
                    let standardized = url.standardizedFileURL.path
                    let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
                    let trashedPath = trashedByPath[standardized] ?? trashedByPath[canonical]
                    return TrashedFileOutcome(originalPath: url.path, trashedPath: trashedPath)
                }
                continuation.resume(returning: outcomes)
            }
        }
    }
}
