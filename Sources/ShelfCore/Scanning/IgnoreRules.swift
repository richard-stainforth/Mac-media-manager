import Foundation

/// Centralised ignore and directory-pruning rules for filesystem traversal.
public enum IgnoreRules: Sendable {
    private static let ignoredFilenamesLowercased: Set<String> = [
        ".ds_store",
        "thumbs.db"
    ]

    private static let prunedDirectoryNamesLowercased: Set<String> = [
        "@eadir",
        "#recycle",
        ".trash",
        ".trashes",
        ".spotlight-v100",
        ".fseventsd",
        ".temporaryitems",
        ".documentrevisions-v100"
    ]

    /// Returns `true` for OS metadata files that must never be indexed, moved, hashed, or deleted.
    public static func shouldIgnoreFile(named name: String) -> Bool {
        guard !name.isEmpty else { return false }
        if name.hasPrefix("._") {
            return true
        }
        return ignoredFilenamesLowercased.contains(name.lowercased())
    }

    /// Returns `true` for system or hidden directories that traversal must prune before descending.
    public static func shouldPruneDirectory(named name: String) -> Bool {
        guard !name.isEmpty else { return false }
        if name.hasPrefix(".") {
            return true
        }
        return prunedDirectoryNamesLowercased.contains(name.lowercased())
    }
}
