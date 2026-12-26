import Testing
@testable import ShelfCore

@Suite("Video Classifier & Subtitle Language Tests")
struct ClassifierTests {
    private let classifier = VideoClassifier(
        minimumFeatureSizeBytes: AppSettings.defaultMinimumFeatureSizeBytes,
        parser: ReleaseParser(currentYear: 2026)
    )
    private let subtitleParser = SubtitleLanguageParser()

    @Test("Sample takes highest precedence over year, S01E01, and extra suffixes")
    func samplePrecedence() {
        let withYear = classifier.classify(
            filename: "The.Matrix.1999.sample.mkv",
            fileSize: 1_000_000
        )
        #expect(withYear.classification == .sample)
        #expect(withYear.reviewStatus == .flagged)

        let withEpisode = classifier.classify(
            filename: "Breaking.Bad.S01E01.SAMPLE.mkv",
            fileSize: 1_000_000
        )
        #expect(withEpisode.classification == .sample)
        #expect(withEpisode.reviewStatus == .flagged)

        let inSampleFolder = classifier.classify(
            filename: "Avatar (2009).mkv",
            parentDirectoryName: "sample",
            fileSize: 5_000_000
        )
        #expect(inSampleFolder.classification == .sample)
        #expect(inSampleFolder.reviewStatus == .flagged)

        let separatorVariants = [
            "Movie.2020.sample.mkv",
            "Movie.2020-sample.mkv",
            "Movie_2020_sample_clip.mkv",
            "Movie (2020) (sample).mkv",
            "sample-Movie.2020.mkv"
        ]
        for variant in separatorVariants {
            let result = classifier.classify(filename: variant, fileSize: 500_000)
            #expect(result.classification == .sample, "Expected sample for \(variant)")
        }
    }

    @Test("All 8 inline Plex extra suffixes classify as extra preserving ExtraType and title")
    func allInlineExtraSuffixes() {
        let expected: [(suffix: String, type: ExtraType)] = [
            ("-behindthescenes", .behindTheScenes),
            ("-deleted", .deleted),
            ("-featurette", .featurette),
            ("-interview", .interview),
            ("-scene", .scene),
            ("-short", .short),
            ("-trailer", .trailer),
            ("-other", .other)
        ]

        for entry in expected {
            let result = classifier.classify(
                filename: "Behind the Lens\(entry.suffix).mkv",
                fileSize: 20_000_000
            )
            #expect(result.classification == .extra, "Failed for \(entry.suffix)")
            #expect(result.reviewStatus == .ready)
            #expect(result.metadata.extraType == entry.type)
            #expect(result.metadata.extraTitle == "Behind the Lens")
        }
    }

    @Test("All 8 Plex extra subfolders classify as extra preserving ExtraType and title")
    func allSubfolderExtras() {
        let expected: [(folder: String, type: ExtraType)] = [
            ("Behind The Scenes", .behindTheScenes),
            ("Deleted Scenes", .deleted),
            ("Featurettes", .featurette),
            ("Interviews", .interview),
            ("Scenes", .scene),
            ("Shorts", .short),
            ("Trailers", .trailer),
            ("Other", .other)
        ]

        for entry in expected {
            let result = classifier.classify(
                filename: "Making Of.mkv",
                parentDirectoryName: entry.folder,
                fileSize: 15_000_000
            )
            #expect(result.classification == .extra, "Failed for \(entry.folder)")
            #expect(result.reviewStatus == .ready)
            #expect(result.metadata.extraType == entry.type)
            #expect(result.metadata.extraTitle == "Making Of")
        }
    }

    @Test("Camera and small untitled clips classify as short-clip")
    func cameraAndUntitledClips() {
        let img = classifier.classify(filename: "IMG_1234.MOV", fileSize: 12_000_000)
        #expect(img.classification == .shortClip)
        #expect(img.reviewStatus == .flagged)

        let dsc = classifier.classify(filename: "DSC_0042.MP4", fileSize: 80_000_000)
        #expect(dsc.classification == .shortClip)
        #expect(dsc.reviewStatus == .flagged)

        let untitledSmall = classifier.classify(filename: "untitled_1.mp4", fileSize: 10_000_000)
        #expect(untitledSmall.classification == .shortClip)
        #expect(untitledSmall.reviewStatus == .flagged)
    }

    @Test("Small-fixture guard prevents downgrading structured movie and TV filenames")
    func smallFixtureGuard() {
        let tinyMovie = classifier.classify(filename: "Avatar (2009).mkv", fileSize: 4)
        #expect(tinyMovie.classification == .movie)
        #expect(tinyMovie.reviewStatus == .ready)

        let tinyEpisode = classifier.classify(filename: "Breaking.Bad.S01E01.720p.mkv", fileSize: 4)
        #expect(tinyEpisode.classification == .tvEpisode)
        #expect(tinyEpisode.reviewStatus == .ready)
    }

    @Test("Ambiguous alternate episode notation and daily show with explicit season")
    func ambiguousAlternateAndSeasonedDaily() {
        let ambiguous = classifier.classify(filename: "Show 16x10.mkv", fileSize: 300_000_000)
        #expect(ambiguous.classification == .tvEpisode)
        #expect(ambiguous.reviewStatus == .needsReview)

        let dailyWithSeason = classifier.classify(
            filename: "Daily Show - S05 - 2024-03-15.mkv",
            fileSize: 400_000_000
        )
        #expect(dailyWithSeason.classification == .tvEpisode)
        #expect(dailyWithSeason.reviewStatus == .ready)
        #expect(dailyWithSeason.metadata.season == 5)
        #expect(dailyWithSeason.metadata.airDate == "2024-03-15")
    }

    @Test("SubtitleLanguageParser handles ISO aliases, modifiers, unknown fallback, and VobSub")
    func subtitleLanguageParsing() {
        let videoStem = "Avatar (2009)"

        let en = subtitleParser.parse(filename: "Avatar (2009).en.srt", videoStem: videoStem)
        #expect(en.languageCode == "en")
        #expect(en.modifiers.isEmpty)
        #expect(en.combinedTag == "en")
        #expect(en.needsReview == false)

        let eng = subtitleParser.parse(filename: "Avatar (2009).eng.srt", videoStem: videoStem)
        #expect(eng.combinedTag == "en")
        #expect(eng.needsReview == false)

        let english = subtitleParser.parse(filename: "Avatar (2009).english.srt", videoStem: videoStem)
        #expect(english.combinedTag == "en")
        #expect(english.needsReview == false)

        let frForced = subtitleParser.parse(filename: "Avatar (2009).fr.forced.srt", videoStem: videoStem)
        #expect(frForced.languageCode == "fr")
        #expect(frForced.modifiers == ["forced"])
        #expect(frForced.combinedTag == "fr.forced")
        #expect(frForced.needsReview == false)

        let enSDH = subtitleParser.parse(filename: "Avatar (2009).en.sdh.srt", videoStem: videoStem)
        #expect(enSDH.combinedTag == "en.sdh")
        #expect(enSDH.needsReview == false)

        let enHI = subtitleParser.parse(filename: "Avatar (2009).en.hi.srt", videoStem: videoStem)
        #expect(enHI.combinedTag == "en.hi")
        #expect(enHI.needsReview == false)

        let enCC = subtitleParser.parse(filename: "Avatar (2009).en.cc.srt", videoStem: videoStem)
        #expect(enCC.combinedTag == "en.cc")
        #expect(enCC.needsReview == false)

        let unknown = subtitleParser.parse(filename: "Avatar (2009).unknownlang.srt", videoStem: videoStem)
        #expect(unknown.languageCode == "und")
        #expect(unknown.needsReview == true)

        let bare = subtitleParser.parse(filename: "Avatar (2009).srt", videoStem: videoStem)
        #expect(bare.languageCode == "und")
        #expect(bare.needsReview == true)

        let vobSub = subtitleParser.parse(filename: "Avatar (2009).en.sub", videoStem: videoStem)
        let vobIdx = subtitleParser.parse(filename: "Avatar (2009).en.idx", videoStem: videoStem)
        #expect(vobSub.combinedTag == "en")
        #expect(vobIdx.combinedTag == "en")
        #expect(vobSub.needsReview == false)
        #expect(vobIdx.needsReview == false)
    }
}
