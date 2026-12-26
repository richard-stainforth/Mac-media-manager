import Foundation

/// Locates an optional system-installed `ffprobe` executable without bundling ffmpeg.
public struct FFprobeLocator: Sendable {
    public static let missingSetupHint = "ffprobe not found — install ffmpeg (e.g. brew install ffmpeg) to inspect duration, resolution, and codecs."

    private let searchPaths: [String]?
    private let fallbackPaths: [String]

    public init(
        searchPaths: [String]? = nil,
        fallbackPaths: [String] = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"]
    ) {
        self.searchPaths = searchPaths
        self.fallbackPaths = fallbackPaths
    }

    /// Checks `PATH` directories (or injected `searchPaths`) in order, followed by `fallbackPaths`.
    public func locate() -> String? {
        let directories: [String]
        if let searchPaths {
            directories = searchPaths
        } else {
            let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
            directories = pathEnv
                .split(separator: ":", omittingEmptySubsequences: true)
                .map(String.init)
        }

        var checked: Set<String> = []
        for directory in directories {
            let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let candidate = (trimmed as NSString).appendingPathComponent("ffprobe")
            if checked.insert(candidate).inserted && Self.isExecutableRegularFile(atPath: candidate) {
                return candidate
            }
        }

        for candidate in fallbackPaths {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if checked.insert(trimmed).inserted && Self.isExecutableRegularFile(atPath: trimmed) {
                return trimmed
            }
        }

        return nil
    }

    static func isExecutableRegularFile(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}
