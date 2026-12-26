import Foundation

/// Case-insensitive extension and companion artwork classification per SPEC.md §3.
public enum FileTaxonomy: Sendable {
    public static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "avi", "mov", "wmv", "ts", "m2ts", "mpg", "mpeg", "webm"
    ]

    public static let subtitleExtensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sub", "idx"
    ]

    public static let artworkFilenamesLowercased: Set<String> = [
        "poster.jpg", "fanart.jpg", "folder.jpg"
    ]

    public static let nfoExtensions: Set<String> = [
        "nfo"
    ]

    public static let packedExtensions: Set<String> = [
        "iso", "img", "rar", "zip"
    ]

    public static let musicExtensions: Set<String> = [
        "mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "aiff", "alac", "wma"
    ]

    public static let audiobookExtensions: Set<String> = [
        "m4b", "aa", "aax"
    ]

    public static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "tiff", "tif", "webp", "raw", "cr2", "nef", "arw", "dng"
    ]

    /// Classifies a filename into a `FileCategory`.
    /// `poster.jpg`, `fanart.jpg`, and `folder.jpg` are treated as `.artwork` only when
    /// `hasSiblingOrFolderVideo` is `true`; otherwise they are classified as `.photo`.
    public static func category(forFilename filename: String, hasSiblingOrFolderVideo: Bool) -> FileCategory {
        let lowerName = filename.lowercased()
        if hasSiblingOrFolderVideo && artworkFilenamesLowercased.contains(lowerName) {
            return .artwork
        }

        let ext = fileExtension(forFilename: filename)
        if videoExtensions.contains(ext) {
            return .video
        }
        if subtitleExtensions.contains(ext) {
            return .subtitle
        }
        if nfoExtensions.contains(ext) {
            return .nfo
        }
        if packedExtensions.contains(ext) {
            return .packed
        }
        if musicExtensions.contains(ext) {
            return .music
        }
        if audiobookExtensions.contains(ext) {
            return .audiobook
        }
        if photoExtensions.contains(ext) {
            return .photo
        }
        return .other
    }

    static func fileExtension(forFilename filename: String) -> String {
        (filename as NSString).pathExtension.lowercased()
    }

    static func fileStem(forFilename filename: String) -> String {
        (filename as NSString).deletingPathExtension
    }
}
