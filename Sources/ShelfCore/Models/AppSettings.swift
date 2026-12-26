import Foundation

public struct AppSettings: Sendable, Codable, Equatable, Hashable {
    public static let defaultMinimumFeatureSizeBytes: Int64 = 52_428_800 // 50 MiB
    public static let minimumFeatureSizeKey = "minimum_feature_size_bytes"
    public static let writeTMDBIDKey = "write_tmdb_id"
    public static let downloadPostersKey = "download_posters"
    public static let defaultApplyModeKey = "default_apply_mode"

    public var minimumFeatureSizeBytes: Int64
    public var writeTMDBID: Bool
    public var downloadPosters: Bool
    public var defaultApplyMode: String

    public init(
        minimumFeatureSizeBytes: Int64 = AppSettings.defaultMinimumFeatureSizeBytes,
        writeTMDBID: Bool = true,
        downloadPosters: Bool = false,
        defaultApplyMode: String = "move"
    ) {
        self.minimumFeatureSizeBytes = minimumFeatureSizeBytes
        self.writeTMDBID = writeTMDBID
        self.downloadPosters = downloadPosters
        self.defaultApplyMode = defaultApplyMode
    }
}
