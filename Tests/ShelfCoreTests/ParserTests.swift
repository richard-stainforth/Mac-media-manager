import Testing
@testable import ShelfCore

@Suite("Release Parser Tests")
struct ParserTests {
    private let parser = ReleaseParser(currentYear: 2026)
    private let classifier = VideoClassifier(
        minimumFeatureSizeBytes: AppSettings.defaultMinimumFeatureSizeBytes,
        parser: ReleaseParser(currentYear: 2026)
    )

    // MARK: - 10 Mandatory Fixtures (SPEC.md §4)

    @Test("Fixture 1: Canonical movie filename")
    func fixture01CanonicalMovie() {
        let result = classifier.classify(filename: "Avatar (2009).mkv", fileSize: 1_000_000_000)
        #expect(result.classification == .movie)
        #expect(result.reviewStatus == .ready)
        #expect(result.metadata.displayTitle == "Avatar")
        #expect(result.metadata.year == 2009)
        #expect(result.metadata.needsReview == false)
    }

    @Test("Fixture 2: Scene movie strips noise while keeping technical metadata")
    func fixture02SceneMovie() {
        let result = classifier.classify(
            filename: "The.Matrix.1999.1080p.BluRay.x264-GROUP.mkv",
            fileSize: 2_000_000_000
        )
        #expect(result.classification == .movie)
        #expect(result.reviewStatus == .ready)
        #expect(result.metadata.displayTitle == "The Matrix")
        #expect(result.metadata.year == 1999)
        #expect(result.metadata.parsedResolution == "1080p")
        #expect(result.metadata.source == "BluRay")
        #expect(result.metadata.videoCodec == "x264")
        #expect(result.metadata.releaseGroup == "GROUP")
    }

    @Test("Fixture 3: UHD REMUX movie")
    func fixture03RemuxMovie() {
        let result = classifier.classify(
            filename: "Batman.Begins.2005.2160p.REMUX.mkv",
            fileSize: 40_000_000_000
        )
        #expect(result.classification == .movie)
        #expect(result.reviewStatus == .ready)
        #expect(result.metadata.displayTitle == "Batman Begins")
        #expect(result.metadata.year == 2005)
        #expect(result.metadata.parsedResolution == "2160p")
        #expect(result.metadata.source == "REMUX")
    }

    @Test("Fixture 4: Movie with edition tag")
    func fixture04EditionTag() {
        let result = classifier.classify(
            filename: "Blade Runner (1982) {edition-Final Cut}.mkv",
            fileSize: 10_000_000_000
        )
        #expect(result.classification == .movie)
        #expect(result.reviewStatus == .ready)
        #expect(result.metadata.displayTitle == "Blade Runner")
        #expect(result.metadata.year == 1982)
        #expect(result.metadata.edition == "Final Cut")
    }

    @Test("Fixture 5: Standard TV episode")
    func fixture05StandardTVEpisode() {
        let result = classifier.classify(
            filename: "Breaking.Bad.S01E01.720p.mkv",
            fileSize: 800_000_000
        )
        #expect(result.classification == .tvEpisode)
        #expect(result.reviewStatus == .ready)
        #expect(result.metadata.displayTitle == "Breaking Bad")
        #expect(result.metadata.season == 1)
        #expect(result.metadata.episodeRange == 1...1)
        #expect(result.metadata.parsedResolution == "720p")
    }

    @Test("Fixture 6: Chained multi-episode TV release")
    func fixture06ChainedMultiEpisode() {
        let result = classifier.classify(
            filename: "Band.of.Brothers.S01E01E02.mkv",
            fileSize: 2_000_000_000
        )
        #expect(result.classification == .tvEpisode)
        #expect(result.reviewStatus == .ready)
        #expect(result.metadata.displayTitle == "Band of Brothers")
        #expect(result.metadata.season == 1)
        #expect(result.metadata.episodeRange == 1...2)
    }

    @Test("Fixture 7: Daily TV episode preserves air date and hint and flags missing season")
    func fixture07DailyEpisode() {
        let result = classifier.classify(
            filename: "The Colbert Report (2005) - 2011-11-15 - Elijah Wood.avi",
            fileSize: 300_000_000
        )
        #expect(result.classification == .tvEpisode)
        #expect(result.reviewStatus == .needsReview)
        #expect(result.metadata.needsReview == true)
        #expect(result.metadata.displayTitle == "The Colbert Report")
        #expect(result.metadata.year == 2005)
        #expect(result.metadata.season == nil)
        #expect(result.metadata.airDate == "2011-11-15")
        #expect(result.metadata.episodeTitleHint == "Elijah Wood")
    }

    @Test("Fixture 8: Sample token in filename and Sample subfolder")
    func fixture08SampleFile() {
        let byName = classifier.classify(
            filename: "The.Matrix.1999.sample.mkv",
            fileSize: 10_000_000
        )
        #expect(byName.classification == .sample)
        #expect(byName.reviewStatus == .flagged)

        let byFolder = classifier.classify(
            filename: "The.Matrix.1999.mkv",
            parentDirectoryName: "Sample",
            fileSize: 10_000_000
        )
        #expect(byFolder.classification == .sample)
        #expect(byFolder.reviewStatus == .flagged)
    }

    @Test("Fixture 9: Fansub absolute episode stays unknown and needs review without guessing Season 01")
    func fixture09FansubAbsoluteEpisode() {
        let result = classifier.classify(
            filename: "[Group] Show - 12 [1080p].mkv",
            fileSize: 500_000_000
        )
        #expect(result.classification == .unknown)
        #expect(result.reviewStatus == .needsReview)
        #expect(result.metadata.needsReview == true)
        #expect(result.metadata.displayTitle == "Show")
        #expect(result.metadata.season == nil)
        #expect(result.metadata.absoluteEpisode == 12)
        #expect(result.metadata.parsedResolution == "1080p")
        #expect(result.metadata.releaseGroup == "Group")
    }

    @Test("Fixture 10: Split-part movie pair keeps distinct partIndex values")
    func fixture10SplitMoviePair() {
        let part1 = classifier.classify(
            filename: "Movie Name (2020) - part1.mkv",
            fileSize: 1_500_000_000
        )
        let part2 = classifier.classify(
            filename: "Movie Name (2020) - part2.mkv",
            fileSize: 1_500_000_000
        )

        #expect(part1.classification == .movie)
        #expect(part1.reviewStatus == .ready)
        #expect(part1.metadata.displayTitle == "Movie Name")
        #expect(part1.metadata.year == 2020)
        #expect(part1.metadata.partIndex == 1)

        #expect(part2.classification == .movie)
        #expect(part2.reviewStatus == .ready)
        #expect(part2.metadata.displayTitle == "Movie Name")
        #expect(part2.metadata.year == 2020)
        #expect(part2.metadata.partIndex == 2)
    }

    // MARK: - Additional Edge Cases

    @Test("Numeric titles pick the last valid release year")
    func numericTitles() {
        let odyssey = parser.parse(filename: "2001 A Space Odyssey (1968).mkv")
        #expect(odyssey.displayTitle == "2001 A Space Odyssey")
        #expect(odyssey.year == 1968)

        let bladeRunner = parser.parse(filename: "Blade Runner 2049 (2017).mkv")
        #expect(bladeRunner.displayTitle == "Blade Runner 2049")
        #expect(bladeRunner.year == 2017)

        let soleFourDigit = parser.parse(filename: "1917.mkv")
        #expect(soleFourDigit.displayTitle == "1917")
        #expect(soleFourDigit.year == nil)
    }

    @Test("Hyphenated title words are preserved while trailing release group is stripped")
    func hyphenatedTitlePreserved() {
        let parsed = parser.parse(filename: "Spider-Man.2002.1080p.BluRay.x264-GRP.mkv")
        #expect(parsed.displayTitle == "Spider-Man")
        #expect(parsed.year == 2002)
        #expect(parsed.parsedResolution == "1080p")
        #expect(parsed.source == "BluRay")
        #expect(parsed.videoCodec == "x264")
        #expect(parsed.releaseGroup == "GRP")
    }

    @Test("Bracketed movie year and existing TMDB tag extraction")
    func bracketedYearAndTMDBTag() {
        let bracketed = parser.parse(filename: "Movie Name [2020].mkv")
        #expect(bracketed.displayTitle == "Movie Name")
        #expect(bracketed.year == 2020)

        let withTMDB = parser.parse(filename: "Batman Begins (2005) {tmdb-272}.mkv")
        #expect(withTMDB.displayTitle == "Batman Begins")
        #expect(withTMDB.year == 2005)
        #expect(withTMDB.existingTMDBID == 272)
    }

    @Test("Yearless movies are flagged for review without fabricating a year")
    func yearlessMoviesNeedReview() {
        let bare = classifier.classify(filename: "Inception.mkv", fileSize: 1_000_000_000)
        #expect(bare.classification == .movie)
        #expect(bare.reviewStatus == .needsReview)
        #expect(bare.metadata.displayTitle == "Inception")
        #expect(bare.metadata.year == nil)
        #expect(bare.metadata.needsReview == true)

        let tagged = classifier.classify(filename: "Inception.1080p.BluRay.mkv", fileSize: 1_000_000_000)
        #expect(tagged.classification == .movie)
        #expect(tagged.reviewStatus == .needsReview)
        #expect(tagged.metadata.displayTitle == "Inception")
        #expect(tagged.metadata.year == nil)
        #expect(tagged.metadata.parsedResolution == "1080p")
        #expect(tagged.metadata.source == "BluRay")
    }

    @Test("TV episode range formats, specials, alternate 1x02, daily dot/dash, and bare absolute")
    func tvAndAbsoluteVariants() {
        let multiE = parser.parse(filename: "Show.S02E18-E19.mkv")
        #expect(multiE.displayTitle == "Show")
        #expect(multiE.season == 2)
        #expect(multiE.episodeRange == 18...19)

        let multiShort = parser.parse(filename: "Show.S01E01-02.mkv")
        #expect(multiShort.displayTitle == "Show")
        #expect(multiShort.season == 1)
        #expect(multiShort.episodeRange == 1...2)

        let special = parser.parse(filename: "Show.S00E01.mkv")
        #expect(special.displayTitle == "Show")
        #expect(special.season == 0)
        #expect(special.episodeRange == 1...1)

        let alternate = parser.parse(filename: "Show.1x02.mkv")
        #expect(alternate.displayTitle == "Show")
        #expect(alternate.season == 1)
        #expect(alternate.episodeRange == 2...2)

        let daily = parser.parse(filename: "Show.Name.2024-03-15.mkv")
        #expect(daily.displayTitle == "Show Name")
        #expect(daily.airDate == "2024-03-15")
        #expect(daily.season == nil)
        #expect(daily.needsReview == true)

        let absolute = parser.parse(filename: "Show - 012.mkv")
        #expect(absolute.displayTitle == "Show")
        #expect(absolute.season == nil)
        #expect(absolute.absoluteEpisode == 12)
        #expect(absolute.needsReview == true)
    }

    @Test("Split part aliases cd1, disc1, disk1, and pt2")
    func splitPartAliases() {
        let cd1 = parser.parse(filename: "Film (2010) cd1.mkv")
        #expect(cd1.partIndex == 1)
        #expect(cd1.displayTitle == "Film")
        #expect(cd1.year == 2010)

        let disc1 = parser.parse(filename: "Film.2010.disc1.mkv")
        #expect(disc1.partIndex == 1)

        let disk1 = parser.parse(filename: "Film.2010.disk1.mkv")
        #expect(disk1.partIndex == 1)

        let pt2 = parser.parse(filename: "Film (2010) - pt2.mkv")
        #expect(pt2.partIndex == 2)
    }

    @Test("Preserves HDR, audio codec, video codec, and avoids mistaking WEB-DL for release group")
    func technicalMetadataPreservation() {
        let parsed = parser.parse(
            filename: "Dune.2021.2160p.WEB-DL.HEVC.DoVi.HDR10+.DTS-HD.TrueHD.Atmos-FLAC-GRP.mkv"
        )
        #expect(parsed.displayTitle == "Dune")
        #expect(parsed.year == 2021)
        #expect(parsed.parsedResolution == "2160p")
        #expect(parsed.source == "WEB-DL")
        #expect(parsed.videoCodec == "HEVC")
        #expect(parsed.hdr?.contains("DoVi") == true)
        #expect(parsed.hdr?.contains("HDR10+") == true)
        #expect(parsed.audioCodec?.contains("DTS-HD") == true)
        #expect(parsed.audioCodec?.contains("TrueHD") == true)
        #expect(parsed.audioCodec?.contains("Atmos") == true)
        #expect(parsed.releaseGroup == "GRP")

        let webDLOnly = parser.parse(filename: "Movie.2020.1080p.WEB-DL.mkv")
        #expect(webDLOnly.source == "WEB-DL")
        #expect(webDLOnly.releaseGroup == nil)
    }

    @Test("Parent-folder vs filename title or year conflict flags needs-review")
    func parentFolderConflictNeedsReview() {
        let yearConflict = parser.parse(
            filename: "Blade Runner (1982).mkv",
            parentDirectoryName: "Blade Runner (2017)"
        )
        #expect(yearConflict.needsReview == true)
        #expect(yearConflict.reviewReason != nil)

        let titleConflict = parser.parse(
            filename: "Alien (1979).mkv",
            parentDirectoryName: "Aliens (1986)"
        )
        #expect(titleConflict.needsReview == true)
        #expect(titleConflict.reviewReason != nil)
    }
}
