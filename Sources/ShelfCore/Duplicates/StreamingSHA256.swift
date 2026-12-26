import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public enum StreamingSHA256Error: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidFileSize(path: String, size: Int64)
    case unexpectedEOF(path: String, expectedBytes: Int64, actualBytes: Int64)

    public var description: String {
        switch self {
        case let .invalidFileSize(path, size):
            return "Invalid negative file size (\(size)) for '\(path)'."
        case let .unexpectedEOF(path, expectedBytes, actualBytes):
            return "Unexpected end of file while hashing '\(path)' (read \(actualBytes) of \(expectedBytes) expected bytes)."
        }
    }
}

public enum StreamingSHA256: Sendable {
    public static let fastChunkSize: Int = 8_388_608
    public static let fastFullThreshold: Int64 = 16_777_216
    public static let streamingChunkSize: Int = 1_048_576

    private static let hexDigits: [Character] = Array("0123456789abcdef")

    /// Computes a partial edge hash (first 8 MiB + last 8 MiB) for files larger than 16 MiB,
    /// or streams the entire file once for files `<= 16 MiB` and reports `isFullHash: true`.
    public static func fastHash(
        fileURL: URL,
        fileSize: Int64,
        onBytesRead: (@Sendable (Int64) -> Void)? = nil
    ) throws -> (hash: String, isFullHash: Bool) {
        try Task.checkCancellation()
        guard fileSize >= 0 else {
            throw StreamingSHA256Error.invalidFileSize(path: fileURL.path, size: fileSize)
        }

        if fileSize <= fastFullThreshold {
            let digest = try fullHash(fileURL: fileURL, onBytesRead: onBytesRead)
            return (hash: digest, isFullHash: true)
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()

        // First 8 MiB
        try feedExactBytes(
            count: fastChunkSize,
            from: handle,
            filePath: fileURL.path,
            into: &hasher,
            onBytesRead: onBytesRead
        )

        // Last 8 MiB
        let tailOffset = UInt64(fileSize - Int64(fastChunkSize))
        try handle.seek(toOffset: tailOffset)
        try feedExactBytes(
            count: fastChunkSize,
            from: handle,
            filePath: fileURL.path,
            into: &hasher,
            onBytesRead: onBytesRead
        )

        try Task.checkCancellation()
        return (hash: hexString(from: hasher.finalize()), isFullHash: false)
    }

    /// Streams the entire file in 1 MiB chunks through SHA-256 and returns the lowercase 64-char hex digest.
    public static func fullHash(
        fileURL: URL,
        onBytesRead: (@Sendable (Int64) -> Void)? = nil
    ) throws -> String {
        try Task.checkCancellation()

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()

        while true {
            try Task.checkCancellation()
            let readCount = try withChunkPool { () -> Int in
                guard let chunk = try handle.read(upToCount: streamingChunkSize), !chunk.isEmpty else {
                    return 0
                }
                hasher.update(data: chunk)
                return chunk.count
            }
            if readCount == 0 {
                break
            }
            onBytesRead?(Int64(readCount))
        }

        try Task.checkCancellation()
        return hexString(from: hasher.finalize())
    }

    private static func feedExactBytes(
        count: Int,
        from handle: FileHandle,
        filePath: String,
        into hasher: inout SHA256,
        onBytesRead: (@Sendable (Int64) -> Void)?
    ) throws {
        var remaining = count
        var totalRead: Int64 = 0

        while remaining > 0 {
            try Task.checkCancellation()
            let toRead = min(remaining, streamingChunkSize)
            let readCount = try withChunkPool { () -> Int in
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                    return 0
                }
                hasher.update(data: chunk)
                return chunk.count
            }
            if readCount == 0 {
                throw StreamingSHA256Error.unexpectedEOF(
                    path: filePath,
                    expectedBytes: Int64(count),
                    actualBytes: totalRead
                )
            }
            remaining -= readCount
            totalRead += Int64(readCount)
            onBytesRead?(Int64(readCount))
        }
    }

    private static func withChunkPool<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    private static func hexString(from digest: SHA256.Digest) -> String {
        var result = String()
        result.reserveCapacity(64)
        for byte in digest {
            result.append(hexDigits[Int(byte >> 4)])
            result.append(hexDigits[Int(byte & 0x0F)])
        }
        return result
    }
}
