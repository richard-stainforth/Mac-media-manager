import Foundation
#if canImport(Dispatch)
import Dispatch
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Runs optional `ffprobe` directly via `Process` (no shell) with JSON parsing and timeout handling.
public struct FFprobeService: Sendable {
    public enum FFprobeError: Error, Sendable, Equatable, CustomStringConvertible {
        case notFound
        case timedOut
        case nonZeroExit(Int32)
        case invalidOutput
        case launchFailed(String)

        public var description: String {
            switch self {
            case .notFound:
                return FFprobeLocator.missingSetupHint
            case .timedOut:
                return "ffprobe timed out while inspecting the file."
            case .nonZeroExit(let code):
                return "ffprobe exited with status \(code)."
            case .invalidOutput:
                return "ffprobe returned invalid or unrecognised JSON output."
            case .launchFailed(let message):
                return "Failed to launch ffprobe: \(message)"
            }
        }
    }

    private static let maxOutputBytes = 16 * 1_048_576
    private static let readChunkSize = 65_536
    private static let killGraceSeconds: TimeInterval = 0.5

    public let executablePath: String?
    public let timeoutSeconds: TimeInterval

    public init(executablePath: String?, timeoutSeconds: TimeInterval = 10.0) {
        self.executablePath = executablePath
        self.timeoutSeconds = timeoutSeconds
    }

    public var isAvailable: Bool {
        guard let executablePath, !executablePath.isEmpty else { return false }
        return FFprobeLocator.isExecutableRegularFile(atPath: executablePath)
    }

    /// Maps pixel dimensions to a canonical resolution tier per SPEC.md §2, checking width first for ultrawide video.
    public static func deriveResolutionTier(width: Int?, height: Int?) -> String? {
        if let width, width >= 3500 {
            return "2160p"
        }
        if let height, height >= 1600 {
            return "2160p"
        }
        if let width, width >= 1800 {
            return "1080p"
        }
        if let height, height >= 900 {
            return "1080p"
        }
        if let width, width >= 1150 {
            return "720p"
        }
        if let height, height >= 600 {
            return "720p"
        }
        if let height, height >= 540 {
            return "576p"
        }
        if let height, height >= 400 {
            return "480p"
        }
        if let height, height > 0 {
            return "\(height)p"
        }
        return nil
    }

    /// Parses `ffprobe -v quiet -print_format json -show_format -show_streams` output.
    public static func parseJSON(_ data: Data) throws -> ProbeResult {
        guard !data.isEmpty else {
            throw FFprobeError.invalidOutput
        }

        let payload: FFprobePayload
        do {
            payload = try JSONDecoder().decode(FFprobePayload.self, from: data)
        } catch {
            throw FFprobeError.invalidOutput
        }

        guard payload.format != nil || payload.streams != nil else {
            throw FFprobeError.invalidOutput
        }

        let streams = payload.streams ?? []

        let videoStreams = streams.filter { stream in
            stream.codecType?.lowercased() == "video" && (stream.disposition?.attachedPic ?? 0) != 1
        }
        let primaryVideo = videoStreams.first { ($0.disposition?.isDefault ?? 0) == 1 } ?? videoStreams.first

        let audioStreams = streams.filter { stream in
            stream.codecType?.lowercased() == "audio"
        }
        let primaryAudio = audioStreams.first { ($0.disposition?.isDefault ?? 0) == 1 } ?? audioStreams.first

        let width = primaryVideo?.width.flatMap { $0 > 0 ? $0 : nil }
        let height = primaryVideo?.height.flatMap { $0 > 0 ? $0 : nil }
        let resolutionTier = deriveResolutionTier(width: width, height: height)

        let videoCodec = nonEmptyTrimmed(primaryVideo?.codecName)
        let audioCodec = nonEmptyTrimmed(primaryAudio?.codecName)

        let durationSeconds = parseDuration(payload.format?.duration)
            ?? parseDuration(primaryVideo?.duration)

        return ProbeResult(
            durationSeconds: durationSeconds,
            width: width,
            height: height,
            resolutionTier: resolutionTier,
            videoCodec: videoCodec,
            audioCodec: audioCodec
        )
    }

    /// Probes a single media file using `Process` with concurrent pipe draining and timeout enforcement.
    public func probe(filePath: String) async throws -> ProbeResult {
        guard let executablePath, !executablePath.isEmpty, isAvailable else {
            throw FFprobeError.notFound
        }
        try Task.checkCancellation()

        let effectiveTimeout = max(0.05, timeoutSeconds)
        let box = ProbeExecutionBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = [
                    "-v", "quiet",
                    "-print_format", "json",
                    "-show_format",
                    "-show_streams",
                    filePath
                ]

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                process.standardInput = FileHandle.nullDevice

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: FFprobeError.launchFailed(error.localizedDescription))
                    return
                }

                box.attach(process: process)

                let workQueue = DispatchQueue.global(qos: .utility)

                // Handle cancellation that raced with process launch.
                if box.isCancelled {
                    box.requestTermination()
                    let cancelKillItem = DispatchWorkItem {
                        box.forceKillIfRunning()
                    }
                    box.setCancelKillWorkItem(cancelKillItem)
                    workQueue.asyncAfter(deadline: .now() + Self.killGraceSeconds, execute: cancelKillItem)
                }

                let group = DispatchGroup()

                let timeoutItem = DispatchWorkItem {
                    if box.markTimedOut() {
                        box.requestTermination()
                        let killItem = DispatchWorkItem {
                            box.forceKillIfRunning()
                        }
                        box.setKillWorkItem(killItem)
                        workQueue.asyncAfter(deadline: .now() + Self.killGraceSeconds, execute: killItem)
                    }
                }
                box.setTimeoutWorkItem(timeoutItem)
                workQueue.asyncAfter(deadline: .now() + effectiveTimeout, execute: timeoutItem)

                let stdoutHandle = UncheckedSendable(value: stdoutPipe.fileHandleForReading)
                let stderrHandle = UncheckedSendable(value: stderrPipe.fileHandleForReading)
                let processHandle = UncheckedSendable(value: process)

                group.enter()
                workQueue.async {
                    var output = Data()
                    var exceededCap = false
                    while let chunk = (try? stdoutHandle.value.read(upToCount: Self.readChunkSize)), !chunk.isEmpty {
                        if output.count + chunk.count > Self.maxOutputBytes {
                            exceededCap = true
                            break
                        }
                        output.append(chunk)
                    }
                    // If capped, keep draining to avoid blocking the child before exit.
                    if exceededCap {
                        while let chunk = (try? stdoutHandle.value.read(upToCount: Self.readChunkSize)), !chunk.isEmpty {}
                    }
                    box.setStdout(output, exceededCap: exceededCap)
                    group.leave()
                }

                group.enter()
                workQueue.async {
                    while let chunk = (try? stderrHandle.value.read(upToCount: Self.readChunkSize)), !chunk.isEmpty {}
                    group.leave()
                }

                group.enter()
                workQueue.async {
                    processHandle.value.waitUntilExit()
                    let status = processHandle.value.terminationStatus
                    box.markExited(status: status)
                    group.leave()
                }

                group.notify(queue: workQueue) {
                    let outcome = box.finalize()
                    if outcome.didTimeOut {
                        continuation.resume(throwing: FFprobeError.timedOut)
                    } else if outcome.didCancel {
                        continuation.resume(throwing: CancellationError())
                    } else if outcome.exitStatus != 0 {
                        continuation.resume(throwing: FFprobeError.nonZeroExit(outcome.exitStatus))
                    } else if outcome.stdoutExceededCap {
                        continuation.resume(throwing: FFprobeError.invalidOutput)
                    } else {
                        do {
                            let result = try Self.parseJSON(outcome.stdoutData)
                            continuation.resume(returning: result)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            if box.markCancelled() {
                box.requestTermination()
                let killItem = DispatchWorkItem {
                    box.forceKillIfRunning()
                }
                box.setCancelKillWorkItem(killItem)
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + Self.killGraceSeconds,
                    execute: killItem
                )
            }
        }
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private static func parseDuration(_ value: String?) -> Double? {
        guard let trimmed = nonEmptyTrimmed(value),
              let seconds = Double(trimmed),
              seconds.isFinite,
              seconds >= 0
        else {
            return nil
        }
        return seconds
    }
}

private struct FFprobePayload: Decodable {
    struct Format: Decodable {
        let duration: String?
    }

    struct Disposition: Decodable {
        let attachedPic: Int?
        let isDefault: Int?

        enum CodingKeys: String, CodingKey {
            case attachedPic = "attached_pic"
            case isDefault = "default"
        }
    }

    struct Stream: Decodable {
        let codecType: String?
        let codecName: String?
        let width: Int?
        let height: Int?
        let duration: String?
        let disposition: Disposition?

        enum CodingKeys: String, CodingKey {
            case codecType = "codec_type"
            case codecName = "codec_name"
            case width
            case height
            case duration
            case disposition
        }
    }

    let format: Format?
    let streams: [Stream]?
}

private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

private struct ProbeOutcome: Sendable {
    let didTimeOut: Bool
    let didCancel: Bool
    let exitStatus: Int32
    let stdoutData: Data
    let stdoutExceededCap: Bool
}

private final class ProbeExecutionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var timeoutWorkItem: DispatchWorkItem?
    private var killWorkItem: DispatchWorkItem?
    private var cancelKillWorkItem: DispatchWorkItem?
    private var didTimeOut = false
    private var didCancel = false
    private var hasExited = false
    private var exitStatus: Int32 = -1
    private var stdoutData = Data()
    private var stdoutExceededCap = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didCancel
    }

    func attach(process: Process) {
        lock.lock()
        defer { lock.unlock() }
        self.process = process
    }

    func setTimeoutWorkItem(_ item: DispatchWorkItem) {
        lock.lock()
        defer { lock.unlock() }
        timeoutWorkItem = item
    }

    func setKillWorkItem(_ item: DispatchWorkItem) {
        lock.lock()
        defer { lock.unlock() }
        killWorkItem?.cancel()
        killWorkItem = item
    }

    func setCancelKillWorkItem(_ item: DispatchWorkItem) {
        lock.lock()
        defer { lock.unlock() }
        cancelKillWorkItem?.cancel()
        cancelKillWorkItem = item
    }

    func markTimedOut() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !hasExited && !didCancel && !didTimeOut else { return false }
        didTimeOut = true
        return true
    }

    func markCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !hasExited && !didCancel else { return false }
        didCancel = true
        return true
    }

    func requestTermination() {
        lock.lock()
        defer { lock.unlock() }
        guard !hasExited, let process, process.isRunning else { return }
        process.terminate()
    }

    func forceKillIfRunning() {
        lock.lock()
        defer { lock.unlock() }
        guard !hasExited, let process, process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 {
            #if canImport(Darwin)
            _ = Darwin.kill(pid, SIGKILL)
            #else
            _ = Glibc.kill(pid, SIGKILL)
            #endif
        }
    }

    func setStdout(_ data: Data, exceededCap: Bool) {
        lock.lock()
        defer { lock.unlock() }
        stdoutData = data
        stdoutExceededCap = exceededCap
    }

    func markExited(status: Int32) {
        lock.lock()
        defer { lock.unlock() }
        hasExited = true
        exitStatus = status
    }

    func finalize() -> ProbeOutcome {
        lock.lock()
        defer { lock.unlock() }
        timeoutWorkItem?.cancel()
        killWorkItem?.cancel()
        cancelKillWorkItem?.cancel()
        timeoutWorkItem = nil
        killWorkItem = nil
        cancelKillWorkItem = nil
        process = nil
        return ProbeOutcome(
            didTimeOut: didTimeOut,
            didCancel: didCancel,
            exitStatus: exitStatus,
            stdoutData: stdoutData,
            stdoutExceededCap: stdoutExceededCap
        )
    }
}
