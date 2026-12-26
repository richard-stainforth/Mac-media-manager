import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct PosterDownloadReport: Sendable, Equatable {
    public var downloadedPaths: [String]
    public var skippedExistingPaths: [String]
    public var skippedDisabled: Bool
    public var skippedUnconfirmedCount: Int
    public var errors: [String]

    public init(
        downloadedPaths: [String] = [],
        skippedExistingPaths: [String] = [],
        skippedDisabled: Bool = false,
        skippedUnconfirmedCount: Int = 0,
        errors: [String] = []
    ) {
        self.downloadedPaths = downloadedPaths
        self.skippedExistingPaths = skippedExistingPaths
        self.skippedDisabled = skippedDisabled
        self.skippedUnconfirmedCount = skippedUnconfirmedCount
        self.errors = errors
    }
}

public struct PosterDownloader: Sendable {
    private static let posterFilename = "poster.jpg"
    private static let posterURLPrefix = "https://image.tmdb.org/t/p/w780"

    private let httpClient: HTTPClientProtocol
    private let journal: OperationJournal?
    private let activityRepository: ActivityRepository?
    private let fileSystem: LocalFileSystem

    public init(
        httpClient: HTTPClientProtocol = RestrictedHTTPClient(),
        journal: OperationJournal? = nil,
        activityRepository: ActivityRepository? = nil
    ) {
        self.httpClient = httpClient
        self.journal = journal
        self.activityRepository = activityRepository
        self.fileSystem = LocalFileSystem()
    }

    public func downloadPosters(
        targets: [(item: MediaItem, posterPath: String, destinationRoot: LibraryRoot)],
        downloadPostersEnabled: Bool
    ) async throws -> PosterDownloadReport {
        guard downloadPostersEnabled else {
            return PosterDownloadReport(skippedDisabled: true)
        }

        var report = PosterDownloadReport()
        var journaledDownloads: [(toPath: String, size: Int64, mtimeNs: Int64)] = []
        var processedFolders: Set<String> = []

        for target in targets {
            try Task.checkCancellation()

            guard target.item.reviewStatus == .confirmed else {
                report.skippedUnconfirmedCount += 1
                continue
            }

            guard let folderPath = titleFolderPath(for: target.item, destinationRoot: target.destinationRoot) else {
                report.errors.append("Missing valid proposed title folder for '\(target.item.filename)'.")
                continue
            }

            let canonicalFolder = fileSystem.canonicalPath(forPath: folderPath)
            guard processedFolders.insert(canonicalFolder).inserted else {
                continue
            }

            guard let url = buildPosterURL(from: target.posterPath) else {
                let message = "Invalid TMDB poster path for '\(target.item.filename)'."
                report.errors.append(message)
                await logActivity(level: .warning, message: message)
                continue
            }

            do {
                let outcome = try await fetchAndSavePoster(
                    from: url,
                    intoTitleFolder: folderPath,
                    destinationRootPath: target.destinationRoot.path
                )
                switch outcome {
                case let .downloaded(path, size, mtimeNs):
                    report.downloadedPaths.append(path)
                    journaledDownloads.append((toPath: path, size: size, mtimeNs: mtimeNs))
                    await logActivity(level: .info, message: "Downloaded poster.jpg.", detail: path)
                case let .skippedExisting(path):
                    report.skippedExistingPaths.append(path)
                    await logActivity(level: .info, message: "Skipped existing poster.jpg.", detail: path)
                }
            } catch is CancellationError {
                if !journaledDownloads.isEmpty, let journal {
                    _ = try? await journal.recordPosterDownloads(journaledDownloads)
                }
                throw CancellationError()
            } catch {
                let sanitised = NetworkPolicy.sanitiseError(error)
                let message = "Poster download failed for '\(target.item.filename)': \(sanitised)"
                report.errors.append(message)
                await logActivity(level: .error, message: "Poster download failed.", detail: message)
            }
        }

        if !journaledDownloads.isEmpty, let journal {
            _ = try await journal.recordPosterDownloads(journaledDownloads)
        }

        return report
    }

    public func downloadPoster(
        from url: URL,
        intoTitleFolder folderPath: String,
        destinationRootPath: String,
        isConfirmed: Bool,
        downloadPostersEnabled: Bool
    ) async throws -> Bool {
        guard downloadPostersEnabled else {
            return false
        }
        guard isConfirmed else {
            return false
        }

        let outcome = try await fetchAndSavePoster(
            from: url,
            intoTitleFolder: folderPath,
            destinationRootPath: destinationRootPath
        )

        switch outcome {
        case let .downloaded(path, size, mtimeNs):
            if let journal {
                _ = try await journal.recordPosterDownloads([(toPath: path, size: size, mtimeNs: mtimeNs)])
            }
            await logActivity(level: .info, message: "Downloaded poster.jpg.", detail: path)
            return true
        case let .skippedExisting(path):
            await logActivity(level: .info, message: "Skipped existing poster.jpg.", detail: path)
            return false
        }
    }

    // MARK: - Internal Helpers

    private enum SaveOutcome {
        case downloaded(path: String, size: Int64, mtimeNs: Int64)
        case skippedExisting(path: String)
    }

    private func fetchAndSavePoster(
        from url: URL,
        intoTitleFolder folderPath: String,
        destinationRootPath: String
    ) async throws -> SaveOutcome {
        // Strictly allow image.tmdb.org only (rejects api.themoviedb.org and third-party hosts).
        try NetworkPolicy.validate(url, allowedHosts: NetworkPolicy.imageOnlyHosts)

        let posterFilePath = joinPath(base: folderPath, component: Self.posterFilename)
        guard fileSystem.isPath(folderPath, containedWithin: destinationRootPath) else {
            throw FileSystemError.outsideDestinationRoot(path: folderPath, root: destinationRootPath)
        }
        guard fileSystem.isPath(posterFilePath, containedWithin: destinationRootPath) else {
            throw FileSystemError.outsideDestinationRoot(path: posterFilePath, root: destinationRootPath)
        }

        // Never overwrite an existing poster.jpg.
        if fileSystem.fileExists(atPath: posterFilePath) {
            return .skippedExisting(path: posterFilePath)
        }

        let response: HTTPResponse
        do {
            response = try await httpClient.get(
                url: url,
                allowedHosts: NetworkPolicy.imageOnlyHosts,
                redactSecret: nil
            )
        } catch {
            throw NetworkPolicy.sanitiseError(error)
        }

        guard response.statusCode == 200 else {
            throw NetworkPolicyError.httpStatus(response.statusCode, retryAfterSeconds: nil)
        }

        guard Self.isValidJPEG(response.body) else {
            throw NetworkPolicyError.invalidPayload("Downloaded poster data is not a valid JPEG image.")
        }

        // Re-check symlink-resolved containment immediately prior to creating directories and writing.
        guard fileSystem.isPath(folderPath, containedWithin: destinationRootPath) else {
            throw FileSystemError.outsideDestinationRoot(path: folderPath, root: destinationRootPath)
        }
        guard fileSystem.isPath(posterFilePath, containedWithin: destinationRootPath) else {
            throw FileSystemError.outsideDestinationRoot(path: posterFilePath, root: destinationRootPath)
        }

        if fileSystem.fileExists(atPath: posterFilePath) {
            return .skippedExisting(path: posterFilePath)
        }

        try fileSystem.createDirectory(atPath: folderPath)

        guard fileSystem.isPath(posterFilePath, containedWithin: destinationRootPath) else {
            throw FileSystemError.outsideDestinationRoot(path: posterFilePath, root: destinationRootPath)
        }

        let wrote = try writeExclusively(response.body, toPath: posterFilePath)
        guard wrote else {
            return .skippedExisting(path: posterFilePath)
        }

        guard let identity = fileSystem.lstatIdentity(atPath: posterFilePath) else {
            throw FileSystemError.operationFailed("Could not inspect written poster at '\(posterFilePath)'.")
        }

        return .downloaded(path: posterFilePath, size: identity.size, mtimeNs: identity.mtimeNs)
    }

    private func writeExclusively(_ data: Data, toPath path: String) throws -> Bool {
        let fd = path.withCString { ptr in
            open(ptr, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        }
        if fd < 0 {
            let code = errno
            if code == EEXIST {
                return false
            }
            throw FileSystemError.operationFailed(
                "Failed to create poster '\(path)': \(String(cString: strerror(code))) (errno \(code))."
            )
        }

        var writeError: FileSystemError?
        data.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress, !rawBuffer.isEmpty else { return }
            var writtenTotal = 0
            while writtenTotal < rawBuffer.count {
                let slicePtr = basePtr.advanced(by: writtenTotal)
                let written = write(fd, slicePtr, rawBuffer.count - writtenTotal)
                if written < 0 {
                    let code = errno
                    if code == EINTR {
                        continue
                    }
                    writeError = .operationFailed(
                        "Failed writing poster '\(path)': \(String(cString: strerror(code))) (errno \(code))."
                    )
                    break
                }
                writtenTotal += written
            }
        }

        let closeRC = close(fd)
        if let writeError {
            try? fileSystem.removePartialFailedDestination(atPath: path)
            throw writeError
        }
        if closeRC != 0 {
            let code = errno
            try? fileSystem.removePartialFailedDestination(atPath: path)
            throw FileSystemError.operationFailed(
                "Failed closing poster '\(path)': \(String(cString: strerror(code))) (errno \(code))."
            )
        }
        return true
    }

    private func buildPosterURL(from posterPath: String) -> URL? {
        let trimmed = posterPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("//"),
              !trimmed.contains(".."),
              !trimmed.contains("://"),
              !trimmed.contains("\\"),
              !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: "\(Self.posterURLPrefix)\(trimmed)") else {
            return nil
        }
        return url
    }

    private func titleFolderPath(for item: MediaItem, destinationRoot: LibraryRoot) -> String? {
        guard let proposed = item.proposedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !proposed.isEmpty else {
            return nil
        }

        let components = proposed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard components.count >= 2 else {
            return nil
        }

        // Movies store poster.jpg in the movie folder; TV shows store poster.jpg in the show folder (never Season NN).
        let relativeFolder: String
        switch item.classification {
        case .movie:
            relativeFolder = components.dropLast().joined(separator: "/")
        case .tvEpisode:
            relativeFolder = components[0]
        default:
            return nil
        }

        guard !relativeFolder.isEmpty else { return nil }
        return joinPath(base: destinationRoot.path, component: relativeFolder)
    }

    private func joinPath(base: String, component: String) -> String {
        var cleanBase = base
        while cleanBase.count > 1 && cleanBase.hasSuffix("/") {
            cleanBase.removeLast()
        }
        let cleanComponent = component.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanComponent.isEmpty else { return cleanBase }
        return cleanBase == "/" ? "/\(cleanComponent)" : "\(cleanBase)/\(cleanComponent)"
    }

    private static func isValidJPEG(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        let header = Array(data.prefix(3))
        return header[0] == 0xFF && header[1] == 0xD8 && header[2] == 0xFF
    }

    private func logActivity(level: ActivityLevel, message: String, detail: String? = nil) async {
        guard let activityRepository else { return }
        _ = try? await activityRepository.append(level: level, category: .poster, message: message, detail: detail)
    }
}
