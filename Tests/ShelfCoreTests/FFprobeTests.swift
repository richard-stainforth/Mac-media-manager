import Foundation
import Testing
@testable import ShelfCore

@Suite("FFprobe Locator & Service Tests")
struct FFprobeTests {
    @Test("Missing ffprobe returns nil and exact setup hint")
    func missingExecutableFallback() async {
        let locator = FFprobeLocator(searchPaths: ["/nonexistent/shelf-bin"], fallbackPaths: ["/nonexistent/ffprobe"])
        #expect(locator.locate() == nil)
        #expect(
            FFprobeLocator.missingSetupHint
                == "ffprobe not found — install ffmpeg (e.g. brew install ffmpeg) to inspect duration, resolution, and codecs."
        )

        let service = FFprobeService(executablePath: nil)
        #expect(service.isAvailable == false)
        await #expect(throws: FFprobeService.FFprobeError.notFound) {
            try await service.probe(filePath: "/nonexistent/video.mkv")
        }
    }

    @Test("FFprobeLocator checks searchPaths then fallbackPaths and skips directories and non-executables")
    func locatorSearchOrder() throws {
        let sandbox = try TempSandbox(prefix: "shelf-ffprobe-locator")
        defer { sandbox.cleanup() }

        // Directory named ffprobe and non-executable ffprobe must be skipped.
        let dirWithName = try sandbox.createDirectory("dir_with_subdir/ffprobe")
        _ = dirWithName
        let nonExec = try sandbox.writeFile("non_exec/ffprobe", contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o644))],
            ofItemAtPath: nonExec.path
        )

        let fallbackExec = try sandbox.writeExecutableScript("fallback/ffprobe", script: "#!/bin/sh\nexit 0\n")

        let foundFallback = FFprobeLocator(
            searchPaths: [sandbox.path(for: "dir_with_subdir"), sandbox.path(for: "non_exec")],
            fallbackPaths: [fallbackExec.path]
        ).locate()
        #expect(foundFallback == fallbackExec.path)

        let pathExec = try sandbox.writeExecutableScript("path_bin/ffprobe", script: "#!/bin/sh\nexit 0\n")
        let foundPath = FFprobeLocator(
            searchPaths: [sandbox.path(for: "non_exec"), sandbox.path(for: "path_bin")],
            fallbackPaths: [fallbackExec.path]
        ).locate()
        #expect(foundPath == pathExec.path)
    }

    @Test("deriveResolutionTier maps standard and ultrawide thresholds accurately")
    func resolutionTierThresholds() {
        #expect(FFprobeService.deriveResolutionTier(width: 3840, height: 2160) == "2160p")
        #expect(FFprobeService.deriveResolutionTier(width: 3840, height: 1600) == "2160p")
        #expect(FFprobeService.deriveResolutionTier(width: 1920, height: 1080) == "1080p")
        #expect(FFprobeService.deriveResolutionTier(width: 1920, height: 800) == "1080p")
        #expect(FFprobeService.deriveResolutionTier(width: 1280, height: 720) == "720p")
        #expect(FFprobeService.deriveResolutionTier(width: 1280, height: 534) == "720p")
        #expect(FFprobeService.deriveResolutionTier(width: 720, height: 576) == "576p")
        #expect(FFprobeService.deriveResolutionTier(width: 640, height: 480) == "480p")
        #expect(FFprobeService.deriveResolutionTier(width: nil, height: nil) == nil)
    }

    @Test("parseJSON ignores attached_pic video, prefers default audio, and falls back to stream duration")
    func parseJSONSelectionRules() throws {
        let json = """
        {
          "format": {},
          "streams": [
            {
              "codec_type": "video",
              "codec_name": "mjpeg",
              "width": 600,
              "height": 900,
              "disposition": { "attached_pic": 1, "default": 1 }
            },
            {
              "codec_type": "video",
              "codec_name": "hevc",
              "width": 3840,
              "height": 1600,
              "duration": "7321.5",
              "disposition": { "attached_pic": 0, "default": 1 }
            },
            {
              "codec_type": "audio",
              "codec_name": "ac3",
              "disposition": { "default": 0 }
            },
            {
              "codec_type": "audio",
              "codec_name": "truehd",
              "disposition": { "default": 1 }
            }
          ]
        }
        """

        let parsed = try FFprobeService.parseJSON(Data(json.utf8))
        #expect(parsed.durationSeconds == 7321.5)
        #expect(parsed.width == 3840)
        #expect(parsed.height == 1600)
        #expect(parsed.resolutionTier == "2160p")
        #expect(parsed.videoCodec == "hevc")
        #expect(parsed.audioCodec == "truehd")

        #expect(throws: FFprobeService.FFprobeError.invalidOutput) {
            try FFprobeService.parseJSON(Data())
        }
        #expect(throws: FFprobeService.FFprobeError.invalidOutput) {
            try FFprobeService.parseJSON(Data("not json".utf8))
        }
    }

    @Test("Real subprocess execution parses canned JSON output")
    func subprocessParsesCannedJSON() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-ffprobe-run")
        defer { sandbox.cleanup() }

        let mockScript = try sandbox.writeExecutableScript(
            "bin/ffprobe",
            script: """
            #!/usr/bin/env bash
            cat <<'EOF'
            {
              "format": { "duration": "5400.25" },
              "streams": [
                {
                  "codec_type": "video",
                  "codec_name": "h264",
                  "width": 1920,
                  "height": 1080,
                  "disposition": { "default": 1, "attached_pic": 0 }
                },
                {
                  "codec_type": "audio",
                  "codec_name": "eac3",
                  "disposition": { "default": 1 }
                }
              ]
            }
            EOF
            """
        )
        let dummyVideo = try sandbox.writeFile("video.mkv")

        let service = FFprobeService(executablePath: mockScript.path, timeoutSeconds: 5.0)
        let result = try await service.probe(filePath: dummyVideo.path)

        #expect(result.durationSeconds == 5400.25)
        #expect(result.width == 1920)
        #expect(result.height == 1080)
        #expect(result.resolutionTier == "1080p")
        #expect(result.videoCodec == "h264")
        #expect(result.audioCodec == "eac3")
    }

    @Test("Real subprocess execution enforces timeout cleanly")
    func subprocessEnforcesTimeout() async throws {
        let sandbox = try TempSandbox(prefix: "shelf-ffprobe-timeout")
        defer { sandbox.cleanup() }

        let slowScript = try sandbox.writeExecutableScript(
            "bin/ffprobe",
            script: """
            #!/usr/bin/env bash
            exec sleep 5
            """
        )
        let dummyVideo = try sandbox.writeFile("slow.mkv")

        let service = FFprobeService(executablePath: slowScript.path, timeoutSeconds: 0.25)
        await #expect(throws: FFprobeService.FFprobeError.timedOut) {
            try await service.probe(filePath: dummyVideo.path)
        }
    }
}
