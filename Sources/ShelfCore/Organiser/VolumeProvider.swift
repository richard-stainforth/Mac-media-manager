import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Resolves a filesystem volume identifier for a path (allowing tests to simulate cross-volume moves).
public protocol VolumeProvider: Sendable {
    func volumeID(forPath path: String) throws -> String
}

/// Resolves the volume identifier via POSIX `stat().st_dev` on the deepest existing ancestor path.
public struct LocalVolumeProvider: VolumeProvider, Sendable {
    public init() {}

    public func volumeID(forPath path: String) throws -> String {
        var candidate = OrganiserPathUtilities.absoluteLexicalPath(path)

        while true {
            #if canImport(Darwin)
            var st = Darwin.stat()
            let rc = candidate.withCString { ptr in
                Darwin.stat(ptr, &st)
            }
            if rc == 0 {
                let isDirectory = (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
                if isDirectory || candidate == "/" {
                    return String(UInt64(bitPattern: Int64(st.st_dev)))
                }
                let parent = OrganiserPathUtilities.parentDirectory(of: candidate)
                if parent == candidate {
                    return String(UInt64(bitPattern: Int64(st.st_dev)))
                }
                candidate = parent
                continue
            }
            #else
            var st = Glibc.stat()
            let rc: Int32 = candidate.withCString { ptr in
                stat(ptr, &st)
            }
            if rc == 0 {
                // On Linux overlayfs a file's st_dev can differ from its directory's st_dev;
                // rename(2) operates on directory entries, so resolve non-directories to their parent.
                let isDirectory = (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
                if isDirectory || candidate == "/" {
                    return String(UInt64(st.st_dev))
                }
                let parent = OrganiserPathUtilities.parentDirectory(of: candidate)
                if parent == candidate {
                    return String(UInt64(st.st_dev))
                }
                candidate = parent
                continue
            }
            #endif

            if candidate == "/" {
                let code = errno
                let detail = String(cString: strerror(code))
                throw FileSystemError.operationFailed(
                    "Unable to determine volume identifier for '\(path)': \(detail) (errno \(code))."
                )
            }

            let parent = OrganiserPathUtilities.parentDirectory(of: candidate)
            if parent == candidate {
                let code = errno
                let detail = String(cString: strerror(code))
                throw FileSystemError.operationFailed(
                    "Unable to determine volume identifier for '\(path)': \(detail) (errno \(code))."
                )
            }
            candidate = parent
        }
    }
}
