import Foundation
@testable import ShelfCore

/// Isolated temporary directory under `FileManager.default.temporaryDirectory` for safe test execution.
final class TempSandbox: Sendable {
    let rootURL: URL

    var rootPath: String {
        rootURL.path
    }

    init(prefix: String = "shelf-tests") throws {
        let base = FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.rootURL = directory.standardizedFileURL
    }

    deinit {
        cleanup()
    }

    func url(for relativePath: String) -> URL {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return rootURL }
        return trimmed.split(separator: "/").reduce(rootURL) { current, component in
            current.appendingPathComponent(String(component))
        }
    }

    func path(for relativePath: String) -> String {
        url(for: relativePath).path
    }

    @discardableResult
    func createDirectory(_ relativePath: String) throws -> URL {
        let target = url(for: relativePath)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return target
    }

    @discardableResult
    func writeFile(
        _ relativePath: String,
        contents: Data = Data("test".utf8),
        sizeBytes: Int64? = nil
    ) throws -> URL {
        let target = url(for: relativePath)
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        if let sizeBytes {
            FileManager.default.createFile(atPath: target.path, contents: contents.isEmpty ? nil : Data(contents.prefix(Int(min(sizeBytes, Int64(contents.count))))))
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(max(0, sizeBytes)))
        } else {
            try contents.write(to: target, options: .atomic)
        }
        return target
    }

    @discardableResult
    func writeTextFile(_ relativePath: String, text: String) throws -> URL {
        try writeFile(relativePath, contents: Data(text.utf8))
    }

    @discardableResult
    func writeExecutableScript(_ relativePath: String, script: String) throws -> URL {
        let target = try writeFile(relativePath, contents: Data(script.utf8))
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o755))],
            ofItemAtPath: target.path
        )
        return target
    }

    @discardableResult
    func createSymlink(_ relativePath: String, destinationPath: String) throws -> URL {
        let linkURL = url(for: relativePath)
        try FileManager.default.createDirectory(
            at: linkURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: destinationPath)
        return linkURL
    }

    func canonicalPath(for relativePath: String = "") -> String {
        let target = url(for: relativePath)
        return target.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

/// Maps normalized path prefixes to synthetic volume IDs for deterministic cross-volume Move testing.
final class MockVolumeProvider: VolumeProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var prefixToVolumeID: [String: String]
    private let defaultVolumeID: String

    init(mapping: [String: String] = [:], defaultVolumeID: String = "vol-default") {
        var normalized: [String: String] = [:]
        for (prefix, volumeID) in mapping {
            normalized[Self.stripTrailingSlashes(prefix)] = volumeID
        }
        self.prefixToVolumeID = normalized
        self.defaultVolumeID = defaultVolumeID
    }

    func setVolume(_ volumeID: String, forPrefix prefix: String) {
        lock.lock()
        defer { lock.unlock() }
        prefixToVolumeID[Self.stripTrailingSlashes(prefix)] = volumeID
    }

    func volumeID(forPath path: String) throws -> String {
        lock.lock()
        let snapshot = prefixToVolumeID
        lock.unlock()

        let normalizedPath = Self.stripTrailingSlashes(path)
        let matches = snapshot.keys
            .filter { prefix in
                if prefix == "/" {
                    return normalizedPath.hasPrefix("/")
                }
                return normalizedPath == prefix || normalizedPath.hasPrefix(prefix + "/")
            }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count {
                    return lhs.count > rhs.count
                }
                return lhs < rhs
            }

        if let best = matches.first, let volumeID = snapshot[best] {
            return volumeID
        }
        return defaultVolumeID
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        guard !path.isEmpty else { return "/" }
        var result = URL(fileURLWithPath: path).standardizedFileURL.path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

/// Wraps `FileSystemProtocol` (defaulting to `LocalFileSystem`) to simulate partial cross-volume copies,
/// size mismatches, and record source/partial-destination cleanup calls deterministically.
final class FailingCopyFileSystem: FileSystemProtocol, @unchecked Sendable {
    enum CopyFailureMode: Sendable {
        /// Writes at most `bytes` of the source file to `toPath` and returns normally so `PlanApplier`'s size check catches the mismatch.
        case truncateToBytes(Int64)
        /// Writes `partialBytes` to `toPath` and throws `FileSystemError.operationFailed`.
        case partialWriteThenThrow(partialBytes: Int64, message: String)
        /// Throws immediately without creating `toPath`.
        case throwImmediately(FileSystemError)
    }

    private let wrapped: FileSystemProtocol
    private let lock = NSLock()
    private var defaultFailure: CopyFailureMode?
    private var failuresByDestination: [String: CopyFailureMode] = [:]
    private var _removedVerifiedSources: [String] = []
    private var _removedPartialDestinations: [String] = []
    private var _copyAttempts: [(fromPath: String, toPath: String)] = []

    init(
        wrapped: FileSystemProtocol = LocalFileSystem(),
        defaultFailure: CopyFailureMode? = nil,
        failuresByDestination: [String: CopyFailureMode] = [:]
    ) {
        self.wrapped = wrapped
        self.defaultFailure = defaultFailure
        self.failuresByDestination = failuresByDestination
    }

    var removedVerifiedSources: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _removedVerifiedSources
    }

    var removedPartialDestinations: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _removedPartialDestinations
    }

    var copyAttempts: [(fromPath: String, toPath: String)] {
        lock.lock()
        defer { lock.unlock() }
        return _copyAttempts
    }

    func fileExists(atPath path: String) -> Bool {
        wrapped.fileExists(atPath: path)
    }

    func lstatIdentity(atPath path: String) -> FileIdentity? {
        wrapped.lstatIdentity(atPath: path)
    }

    func statIdentity(atPath path: String) -> FileIdentity? {
        wrapped.statIdentity(atPath: path)
    }

    func canonicalPath(forPath path: String) -> String {
        wrapped.canonicalPath(forPath: path)
    }

    func isPath(_ candidatePath: String, containedWithin rootPath: String) -> Bool {
        wrapped.isPath(candidatePath, containedWithin: rootPath)
    }

    func createDirectory(atPath path: String) throws {
        try wrapped.createDirectory(atPath: path)
    }

    func renameItem(fromPath: String, toPath: String) throws {
        try wrapped.renameItem(fromPath: fromPath, toPath: toPath)
    }

    func moveItem(fromPath: String, toPath: String) throws {
        try wrapped.moveItem(fromPath: fromPath, toPath: toPath)
    }

    func copyItem(fromPath: String, toPath: String) throws {
        lock.lock()
        _copyAttempts.append((fromPath: fromPath, toPath: toPath))
        let mode = failuresByDestination[toPath]
            ?? failuresByDestination[wrapped.canonicalPath(forPath: toPath)]
            ?? defaultFailure
        lock.unlock()

        guard let mode else {
            try wrapped.copyItem(fromPath: fromPath, toPath: toPath)
            return
        }

        switch mode {
        case let .truncateToBytes(limit):
            try writePartialCopy(fromPath: fromPath, toPath: toPath, maxBytes: limit)
        case let .partialWriteThenThrow(partialBytes, message):
            try writePartialCopy(fromPath: fromPath, toPath: toPath, maxBytes: partialBytes)
            throw FileSystemError.operationFailed(message)
        case let .throwImmediately(error):
            throw error
        }
    }

    func removeVerifiedMovedSource(atPath path: String) throws {
        lock.lock()
        _removedVerifiedSources.append(path)
        lock.unlock()
        try wrapped.removeVerifiedMovedSource(atPath: path)
    }

    func removePartialFailedDestination(atPath path: String) throws {
        lock.lock()
        _removedPartialDestinations.append(path)
        lock.unlock()
        try wrapped.removePartialFailedDestination(atPath: path)
    }

    func removeEmptyDirectory(atPath path: String) throws -> Bool {
        try wrapped.removeEmptyDirectory(atPath: path)
    }

    private func writePartialCopy(fromPath: String, toPath: String, maxBytes: Int64) throws {
        guard wrapped.lstatIdentity(atPath: fromPath) != nil else {
            throw FileSystemError.sourceMissing(fromPath)
        }
        guard wrapped.lstatIdentity(atPath: toPath) == nil else {
            throw FileSystemError.destinationExists(toPath)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: fromPath))
        let count = Int(min(max(0, maxBytes), Int64(data.count)))
        let slice = data.prefix(count)
        FileManager.default.createFile(atPath: toPath, contents: Data(slice))
    }
}

/// Test `FileTrashing` double that moves files into `.SandboxTrash` via `moveItem` (never `rm` or `removeItem`).
final class TempSandboxTrashService: FileTrashing, @unchecked Sendable {
    let trashDirectoryURL: URL
    private let lock = NSLock()
    private var _trashedURLs: [URL] = []

    init(sandbox: TempSandbox, folderName: String = ".SandboxTrash") {
        self.trashDirectoryURL = sandbox.url(for: folderName)
    }

    var trashedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _trashedURLs
    }

    func moveToTrash(_ urls: [URL]) async throws -> [TrashedFileOutcome] {
        try FileManager.default.createDirectory(at: trashDirectoryURL, withIntermediateDirectories: true)

        var outcomes: [TrashedFileOutcome] = []
        outcomes.reserveCapacity(urls.count)

        for url in urls {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw FileTrashError.fileMissing(url.path)
            }

            let destination = uniqueTrashDestination(for: url.lastPathComponent)
            do {
                try FileManager.default.moveItem(at: url, to: destination)
            } catch {
                throw FileTrashError.recycleFailed(path: url.path, message: error.localizedDescription)
            }

            lock.withLock {
                _trashedURLs.append(url)
            }

            outcomes.append(TrashedFileOutcome(originalPath: url.path, trashedPath: destination.path))
        }

        return outcomes
    }

    private func uniqueTrashDestination(for filename: String) -> URL {
        let initial = trashDirectoryURL.appendingPathComponent(filename)
        if !FileManager.default.fileExists(atPath: initial.path) {
            return initial
        }
        return trashDirectoryURL.appendingPathComponent("\(UUID().uuidString)-\(filename)")
    }
}
