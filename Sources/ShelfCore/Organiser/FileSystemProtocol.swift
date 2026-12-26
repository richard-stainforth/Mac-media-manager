import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// POSIX identity and metadata snapshot used for collision detection, case-only renames, and Undo safety.
public struct FileIdentity: Sendable, Equatable {
    public var device: UInt64
    public var inode: UInt64
    public var size: Int64
    public var mtimeNs: Int64
    public var isDirectory: Bool
    public var isSymlink: Bool

    public init(
        device: UInt64,
        inode: UInt64,
        size: Int64,
        mtimeNs: Int64,
        isDirectory: Bool,
        isSymlink: Bool
    ) {
        self.device = device
        self.inode = inode
        self.size = size
        self.mtimeNs = mtimeNs
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
    }
}

public enum FileSystemError: Error, Sendable, Equatable, CustomStringConvertible {
    case outsideDestinationRoot(path: String, root: String)
    case sourceMissing(String)
    case destinationExists(String)
    case verificationFailed(sourceSize: Int64, destSize: Int64)
    case operationFailed(String)

    public var description: String {
        switch self {
        case let .outsideDestinationRoot(path, root):
            return "Refused operation outside destination root '\(root)': '\(path)'."
        case let .sourceMissing(path):
            return "Source path does not exist: '\(path)'."
        case let .destinationExists(path):
            return "Destination path already exists: '\(path)'."
        case let .verificationFailed(sourceSize, destSize):
            return "Cross-volume copy verification failed (source \(sourceSize) bytes, destination \(destSize) bytes)."
        case let .operationFailed(message):
            return message
        }
    }
}

/// Abstracted filesystem boundary enabling deterministic unit tests for cross-volume copy failures,
/// symlink containment escapes, case-only renames, and safe Undo.
public protocol FileSystemProtocol: Sendable {
    func fileExists(atPath path: String) -> Bool
    func lstatIdentity(atPath path: String) -> FileIdentity?
    func statIdentity(atPath path: String) -> FileIdentity?
    func canonicalPath(forPath path: String) -> String
    func isPath(_ candidatePath: String, containedWithin rootPath: String) -> Bool
    func createDirectory(atPath path: String) throws
    func renameItem(fromPath: String, toPath: String) throws
    func moveItem(fromPath: String, toPath: String) throws
    func copyItem(fromPath: String, toPath: String) throws
    /// Removes the source file ONLY after a cross-volume copy has been size-verified per SPEC.md §8.
    func removeVerifiedMovedSource(atPath path: String) throws
    /// Removes ONLY a partial destination file created by a failed copy operation per SPEC.md §8.
    func removePartialFailedDestination(atPath path: String) throws
    /// Removes an empty directory via POSIX `rmdir`; returns `false` if non-empty. Never deletes recursively.
    func removeEmptyDirectory(atPath path: String) throws -> Bool
}

public struct LocalFileSystem: FileSystemProtocol, Sendable {
    private static let maxSymlinkHops = 40
    private static let copyBufferSize = 1_048_576 // 1 MiB

    public init() {}

    public func fileExists(atPath path: String) -> Bool {
        lstatIdentity(atPath: path) != nil
    }

    public func lstatIdentity(atPath path: String) -> FileIdentity? {
        Self.posixIdentity(atPath: path, followSymlinks: false)
    }

    public func statIdentity(atPath path: String) -> FileIdentity? {
        Self.posixIdentity(atPath: path, followSymlinks: true)
    }

    public func canonicalPath(forPath path: String) -> String {
        let initialPath: String
        if path.hasPrefix("/") {
            initialPath = path
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            initialPath = OrganiserPathUtilities.join(base: cwd, relative: path)
        }

        // Fast path: if the full path exists, let POSIX realpath resolve all symlinks & `..` directly.
        if let resolved = Self.realpathIfExists(initialPath) {
            return resolved
        }

        // Walk component-by-component so symlinks (including broken symlinks) followed by `..`
        // or non-existent suffixes resolve identically to POSIX path resolution.
        var resolvedComponents: [String] = []
        var pendingComponents = initialPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        var symlinkHops = 0

        while !pendingComponents.isEmpty {
            let component = pendingComponents.removeFirst()
            if component == "." || component.isEmpty {
                continue
            }
            if component == ".." {
                if !resolvedComponents.isEmpty {
                    resolvedComponents.removeLast()
                }
                continue
            }

            let candidate = "/" + (resolvedComponents + [component]).joined(separator: "/")
            if let resolved = Self.realpathIfExists(candidate) {
                resolvedComponents = resolved
                    .split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
                continue
            }

            // Detect broken symlinks so targets pointing outside a root are still caught.
            if let identity = Self.posixIdentity(atPath: candidate, followSymlinks: false),
               identity.isSymlink,
               symlinkHops < Self.maxSymlinkHops,
               let linkTarget = Self.readlinkTarget(atPath: candidate) {
                symlinkHops += 1
                let targetComponents = linkTarget
                    .split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
                if linkTarget.hasPrefix("/") {
                    resolvedComponents = []
                }
                pendingComponents = targetComponents + pendingComponents
                continue
            }

            resolvedComponents.append(component)
        }

        if resolvedComponents.isEmpty {
            return "/"
        }
        return "/" + resolvedComponents.joined(separator: "/")
    }

    public func isPath(_ candidatePath: String, containedWithin rootPath: String) -> Bool {
        let canonicalRoot = canonicalPath(forPath: rootPath)
        let canonicalCandidate = canonicalPath(forPath: candidatePath)
        if canonicalRoot == "/" {
            return canonicalCandidate.hasPrefix("/")
        }
        return canonicalCandidate == canonicalRoot || canonicalCandidate.hasPrefix(canonicalRoot + "/")
    }

    public func createDirectory(atPath path: String) throws {
        if let existing = lstatIdentity(atPath: path) {
            if existing.isDirectory {
                return
            }
            throw FileSystemError.destinationExists(path)
        }

        do {
            try FileManager.default.createDirectory(
                atPath: path,
                withIntermediateDirectories: true,
                attributes: nil
            )
        } catch {
            throw FileSystemError.operationFailed("Failed to create directory '\(path)': \(error.localizedDescription)")
        }
    }

    public func renameItem(fromPath: String, toPath: String) throws {
        try performAtomicRename(fromPath: fromPath, toPath: toPath)
    }

    public func moveItem(fromPath: String, toPath: String) throws {
        try performAtomicRename(fromPath: fromPath, toPath: toPath)
    }

    public func copyItem(fromPath: String, toPath: String) throws {
        guard let srcID = lstatIdentity(atPath: fromPath) else {
            throw FileSystemError.sourceMissing(fromPath)
        }
        if srcID.isDirectory {
            throw FileSystemError.operationFailed("Refusing to copy directory '\(fromPath)'.")
        }
        if lstatIdentity(atPath: toPath) != nil {
            throw FileSystemError.destinationExists(toPath)
        }

        let sourceMode = Self.fileMode(atPath: fromPath) ?? 0o644
        let srcFD = fromPath.withCString { ptr in
            open(ptr, O_RDONLY)
        }
        guard srcFD >= 0 else {
            let code = errno
            throw FileSystemError.operationFailed(
                "Failed to open source '\(fromPath)' for copy: \(String(cString: strerror(code))) (errno \(code))."
            )
        }
        defer { _ = close(srcFD) }

        let dstFD = toPath.withCString { ptr in
            open(ptr, O_WRONLY | O_CREAT | O_EXCL, sourceMode)
        }
        guard dstFD >= 0 else {
            let code = errno
            if code == EEXIST {
                throw FileSystemError.destinationExists(toPath)
            }
            throw FileSystemError.operationFailed(
                "Failed to create destination '\(toPath)' for copy: \(String(cString: strerror(code))) (errno \(code))."
            )
        }

        var copyError: FileSystemError?
        var buffer = [UInt8](repeating: 0, count: Self.copyBufferSize)
        buffer.withUnsafeMutableBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }
            while true {
                let bytesRead = read(srcFD, basePtr, rawBuffer.count)
                if bytesRead == 0 {
                    break
                }
                if bytesRead < 0 {
                    let code = errno
                    if code == EINTR {
                        continue
                    }
                    copyError = .operationFailed(
                        "Failed while reading '\(fromPath)': \(String(cString: strerror(code))) (errno \(code))."
                    )
                    break
                }

                var writtenTotal = 0
                while writtenTotal < bytesRead {
                    let slicePtr = basePtr.advanced(by: writtenTotal)
                    let bytesWritten = write(dstFD, slicePtr, bytesRead - writtenTotal)
                    if bytesWritten < 0 {
                        let code = errno
                        if code == EINTR {
                            continue
                        }
                        copyError = .operationFailed(
                            "Failed while writing '\(toPath)': \(String(cString: strerror(code))) (errno \(code))."
                        )
                        break
                    }
                    writtenTotal += bytesWritten
                }
                if copyError != nil {
                    break
                }
            }
        }

        let closeRC = close(dstFD)
        if let copyError {
            throw copyError
        }
        if closeRC != 0 {
            let code = errno
            throw FileSystemError.operationFailed(
                "Failed closing destination '\(toPath)': \(String(cString: strerror(code))) (errno \(code))."
            )
        }
    }

    public func removeVerifiedMovedSource(atPath path: String) throws {
        // SPEC.md §8: The sole sanctioned removeItem call for organiser moves, strictly gated on a
        // completed cross-volume copy whose destination byte size verified equal to the source size.
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            throw FileSystemError.operationFailed(
                "Failed to remove verified source '\(path)' after cross-volume move: \(error.localizedDescription)"
            )
        }
    }

    public func removePartialFailedDestination(atPath path: String) throws {
        // SPEC.md §8: Only called to remove a partial destination file created by a failed copy
        // operation performed by this applier/undo run — never called on pre-existing files.
        guard lstatIdentity(atPath: path) != nil else { return }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            throw FileSystemError.operationFailed(
                "Failed to clean up partial destination '\(path)': \(error.localizedDescription)"
            )
        }
    }

    public func removeEmptyDirectory(atPath path: String) throws -> Bool {
        let rc = path.withCString { ptr in
            rmdir(ptr)
        }
        if rc == 0 {
            return true
        }
        let code = errno
        if code == ENOTEMPTY || code == EEXIST {
            return false
        }
        throw FileSystemError.operationFailed(
            "Failed to remove directory '\(path)': \(String(cString: strerror(code))) (errno \(code))."
        )
    }

    // MARK: - Private POSIX Helpers

    private func performAtomicRename(fromPath: String, toPath: String) throws {
        guard let srcID = lstatIdentity(atPath: fromPath) else {
            throw FileSystemError.sourceMissing(fromPath)
        }
        if fromPath == toPath {
            return
        }

        let fromDir = OrganiserPathUtilities.parentDirectory(of: fromPath)
        let toDir = OrganiserPathUtilities.parentDirectory(of: toPath)
        let fromName = OrganiserPathUtilities.lastComponent(of: fromPath)
        let toName = OrganiserPathUtilities.lastComponent(of: toPath)
        let isCaseOnlyNameChange =
            canonicalPath(forPath: fromDir).lowercased() == canonicalPath(forPath: toDir).lowercased()
            && fromName.lowercased() == toName.lowercased()
            && fromName != toName

        if let destID = lstatIdentity(atPath: toPath) {
            let sameIdentity = destID.device == srcID.device && destID.inode == srcID.inode
            guard sameIdentity && isCaseOnlyNameChange else {
                throw FileSystemError.destinationExists(toPath)
            }

            // On case-insensitive filesystems (e.g. APFS), direct rename may fail or leave casing unchanged;
            // bounce through a unique sibling temporary name in the destination directory.
            if Self.posixRename(fromPath: fromPath, toPath: toPath) == 0,
               Self.exactDirectoryEntryExists(atPath: toPath) {
                return
            }

            let bouncePath = OrganiserPathUtilities.join(
                base: toDir,
                relative: ".shelf-rename-\(UUID().uuidString)-\(toName)"
            )
            guard Self.posixRename(fromPath: fromPath, toPath: bouncePath) == 0 else {
                let code = errno
                throw FileSystemError.operationFailed(
                    "Failed to stage case-only rename for '\(fromPath)': \(String(cString: strerror(code))) (errno \(code))."
                )
            }
            guard Self.posixRename(fromPath: bouncePath, toPath: toPath) == 0 else {
                let code = errno
                _ = Self.posixRename(fromPath: bouncePath, toPath: fromPath)
                throw FileSystemError.operationFailed(
                    "Failed to complete case-only rename to '\(toPath)': \(String(cString: strerror(code))) (errno \(code))."
                )
            }
            return
        }

        let rc = Self.posixRename(fromPath: fromPath, toPath: toPath)
        if rc != 0 {
            let code = errno
            throw FileSystemError.operationFailed(
                "Failed to move '\(fromPath)' to '\(toPath)': \(String(cString: strerror(code))) (errno \(code))."
            )
        }
    }

    private static func posixRename(fromPath: String, toPath: String) -> Int32 {
        fromPath.withCString { fromPtr in
            toPath.withCString { toPtr in
                rename(fromPtr, toPtr)
            }
        }
    }

    private static func exactDirectoryEntryExists(atPath path: String) -> Bool {
        let parent = OrganiserPathUtilities.parentDirectory(of: path)
        let leaf = OrganiserPathUtilities.lastComponent(of: path)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: parent) else {
            return false
        }
        return entries.contains(leaf)
    }

    private static func fileMode(atPath path: String) -> mode_t? {
        #if canImport(Darwin)
        var st = Darwin.stat()
        let rc: Int32 = path.withCString { ptr in lstat(ptr, &st) }
        #else
        var st = Glibc.stat()
        let rc: Int32 = path.withCString { ptr in lstat(ptr, &st) }
        #endif
        guard rc == 0 else { return nil }
        return st.st_mode & 0o777
    }

    private static func realpathIfExists(_ path: String) -> String? {
        guard let ptr = path.withCString({ realpath($0, nil) }) else {
            return nil
        }
        defer { free(ptr) }
        return OrganiserPathUtilities.stripTrailingSlashes(String(cString: ptr))
    }

    private static func readlinkTarget(atPath path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = path.withCString { ptr in
            readlink(ptr, &buffer, buffer.count - 1)
        }
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func posixIdentity(atPath path: String, followSymlinks: Bool) -> FileIdentity? {
        #if canImport(Darwin)
        var st = Darwin.stat()
        let rc: Int32 = followSymlinks
            ? path.withCString { ptr in stat(ptr, &st) }
            : path.withCString { ptr in lstat(ptr, &st) }
        let seconds = Int64(st.st_mtimespec.tv_sec)
        let nanoseconds = Int64(st.st_mtimespec.tv_nsec)
        let device = UInt64(bitPattern: Int64(st.st_dev))
        #else
        var st = Glibc.stat()
        let rc: Int32 = followSymlinks
            ? path.withCString { ptr in stat(ptr, &st) }
            : path.withCString { ptr in lstat(ptr, &st) }
        let seconds = Int64(st.st_mtim.tv_sec)
        let nanoseconds = Int64(st.st_mtim.tv_nsec)
        let device = UInt64(st.st_dev)
        #endif
        guard rc == 0 else { return nil }

        let fileType = st.st_mode & mode_t(S_IFMT)
        let (product, overflowMul) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let mtimeNs: Int64
        if overflowMul {
            mtimeNs = seconds < 0 ? Int64.min : Int64.max
        } else {
            let (sum, overflowAdd) = product.addingReportingOverflow(nanoseconds)
            mtimeNs = overflowAdd ? (nanoseconds < 0 ? Int64.min : Int64.max) : sum
        }

        return FileIdentity(
            device: device,
            inode: UInt64(st.st_ino),
            size: max(0, Int64(st.st_size)),
            mtimeNs: mtimeNs,
            isDirectory: fileType == mode_t(S_IFDIR),
            isSymlink: fileType == mode_t(S_IFLNK)
        )
    }
}

/// Internal path manipulation helpers shared by organiser components without losing `..` segments
/// before symlink resolution.
enum OrganiserPathUtilities {
    static func stripTrailingSlashes(_ path: String) -> String {
        if path.isEmpty || path == "/" {
            return path.isEmpty ? "/" : "/"
        }
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    static func absoluteLexicalPath(_ path: String) -> String {
        let combined: String
        if path.hasPrefix("/") {
            combined = path
        } else {
            combined = join(base: FileManager.default.currentDirectoryPath, relative: path)
        }
        var components: [String] = []
        for piece in combined.split(separator: "/", omittingEmptySubsequences: true) {
            let part = String(piece)
            if part == "." {
                continue
            } else if part == ".." {
                if !components.isEmpty {
                    components.removeLast()
                }
            } else {
                components.append(part)
            }
        }
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    static func join(base: String, relative: String) -> String {
        let cleanBase = stripTrailingSlashes(base)
        let cleanRelative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanRelative.isEmpty else { return cleanBase }
        if cleanBase == "/" {
            return "/" + cleanRelative
        }
        return cleanBase + "/" + cleanRelative
    }

    static func parentDirectory(of path: String) -> String {
        let trimmed = stripTrailingSlashes(path)
        guard trimmed != "/" else { return "/" }
        guard let slash = trimmed.lastIndex(of: "/") else { return "." }
        if slash == trimmed.startIndex {
            return "/"
        }
        return String(trimmed[..<slash])
    }

    static func lastComponent(of path: String) -> String {
        let trimmed = stripTrailingSlashes(path)
        guard trimmed != "/" else { return "/" }
        guard let slash = trimmed.lastIndex(of: "/") else { return trimmed }
        return String(trimmed[trimmed.index(after: slash)...])
    }

    static func relativePath(of absolutePath: String, fromRoot rootPath: String) -> String {
        let cleanRoot = stripTrailingSlashes(rootPath)
        let cleanPath = stripTrailingSlashes(absolutePath)
        if cleanRoot == "/" {
            return String(cleanPath.dropFirst())
        }
        let prefix = cleanRoot + "/"
        if cleanPath.hasPrefix(prefix) {
            return String(cleanPath.dropFirst(prefix.count))
        }
        if cleanPath.lowercased().hasPrefix(prefix.lowercased()) {
            return String(cleanPath.dropFirst(prefix.count))
        }
        return lastComponent(of: cleanPath)
    }

    static func componentCount(of path: String) -> Int {
        stripTrailingSlashes(path).split(separator: "/", omittingEmptySubsequences: true).count
    }
}
