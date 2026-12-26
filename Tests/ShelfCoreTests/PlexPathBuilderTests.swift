import Testing
@testable import ShelfCore

@Suite("Plex Path Builder & Filename Sanitiser Tests")
struct PlexPathBuilderTests {
    @Test("FilenameSanitiser handles colons, forbidden chars, whitespace, preservation, and invalid names")
    func sanitiserRules() {
        #expect(FilenameSanitiser.sanitiseComponent("A: B") == "A - B")
        #expect(FilenameSanitiser.sanitiseComponent("A:B") == "A - B")
        #expect(FilenameSanitiser.sanitiseComponent(":Title") == "Title")
        #expect(FilenameSanitiser.sanitiseComponent("Title:") == "Title")
        #expect(FilenameSanitiser.sanitiseComponent("Title : ") == "Title")
        #expect(FilenameSanitiser.sanitiseComponent("A/B\0C\u{0007}D\u{007F}E") == "ABCDE")
        #expect(FilenameSanitiser.sanitiseComponent("  Multiple   Spaces\tHere  ") == "Multiple Spaces Here")
        #expect(FilenameSanitiser.sanitiseComponent("Schindler's List (1993) {tmdb-424} [Cut-1]") == "Schindler's List (1993) {tmdb-424} [Cut-1]")

        #expect(FilenameSanitiser.sanitiseComponent("") == nil)
        #expect(FilenameSanitiser.sanitiseComponent("   ") == nil)
        #expect(FilenameSanitiser.sanitiseComponent(".") == nil)
        #expect(FilenameSanitiser.sanitiseComponent("..") == nil)
    }

    @Test("Movies: standard, TMDB ID placement, editions, split parts, and versions")
    func movieLayouts() {
        let withTMDB = PlexPathBuilder(writeTMDBID: true)
        let withoutTMDB = PlexPathBuilder(writeTMDBID: false)

        let standard = withTMDB.moviePath(
            context: MovieLayoutContext(title: "Avatar", year: 2009, fileExtension: "mkv")
        )
        #expect(standard.relativePath == "Avatar (2009)/Avatar (2009).mkv")
        #expect(standard.folderRelativePath == "Avatar (2009)")
        #expect(standard.needsReview == false)

        let tmdbOn = withTMDB.moviePath(
            context: MovieLayoutContext(title: "Batman Begins", year: 2005, fileExtension: "mkv", tmdbID: 272)
        )
        #expect(tmdbOn.relativePath == "Batman Begins (2005) {tmdb-272}/Batman Begins (2005) {tmdb-272}.mkv")

        let tmdbOff = withoutTMDB.moviePath(
            context: MovieLayoutContext(title: "Batman Begins", year: 2005, fileExtension: "mkv", tmdbID: 272)
        )
        #expect(tmdbOff.relativePath == "Batman Begins (2005)/Batman Begins (2005).mkv")

        let multiCut = withTMDB.moviePath(
            context: MovieLayoutContext(
                title: "Blade Runner",
                year: 1982,
                fileExtension: "mkv",
                tmdbID: 78,
                edition: "Final Cut",
                distinctEditionCount: 2
            )
        )
        #expect(multiCut.relativePath == "Blade Runner (1982) {tmdb-78} {edition-Final Cut}/Blade Runner (1982) {tmdb-78} {edition-Final Cut}.mkv")

        let singleCut = withTMDB.moviePath(
            context: MovieLayoutContext(
                title: "Blade Runner",
                year: 1982,
                fileExtension: "mkv",
                tmdbID: 78,
                edition: "Final Cut",
                distinctEditionCount: 1
            )
        )
        #expect(singleCut.relativePath == "Blade Runner (1982) {tmdb-78}/Blade Runner (1982) {tmdb-78} {edition-Final Cut}.mkv")

        let part1 = withTMDB.moviePath(
            context: MovieLayoutContext(title: "Movie Name", year: 2020, fileExtension: "mkv", partIndex: 1)
        )
        let part2 = withTMDB.moviePath(
            context: MovieLayoutContext(title: "Movie Name", year: 2020, fileExtension: "mkv", partIndex: 2)
        )
        #expect(part1.relativePath == "Movie Name (2020)/Movie Name (2020) - part1.mkv")
        #expect(part2.relativePath == "Movie Name (2020)/Movie Name (2020) - part2.mkv")

        let v1080 = withTMDB.moviePath(
            context: MovieLayoutContext(
                title: "Movie Name",
                year: 2020,
                fileExtension: "mkv",
                resolution: "1080p",
                needsVersionSuffix: true
            )
        )
        let v2160 = withTMDB.moviePath(
            context: MovieLayoutContext(
                title: "Movie Name",
                year: 2020,
                fileExtension: "mkv",
                resolution: "2160p",
                needsVersionSuffix: true
            )
        )
        #expect(v1080.relativePath == "Movie Name (2020)/Movie Name (2020) - 1080p.mkv")
        #expect(v2160.relativePath == "Movie Name (2020)/Movie Name (2020) - 2160p.mkv")

        let sameResRemux = withTMDB.moviePath(
            context: MovieLayoutContext(
                title: "Movie Name",
                year: 2020,
                fileExtension: "mkv",
                resolution: "1080p",
                source: "REMUX",
                needsVersionSuffix: true,
                disambiguateWithSourceOrCodec: true
            )
        )
        let sameResCodec = withTMDB.moviePath(
            context: MovieLayoutContext(
                title: "Movie Name",
                year: 2020,
                fileExtension: "mkv",
                resolution: "1080p",
                videoCodec: "x264",
                needsVersionSuffix: true,
                disambiguateWithSourceOrCodec: true
            )
        )
        #expect(sameResRemux.relativePath == "Movie Name (2020)/Movie Name (2020) - 1080p REMUX.mkv")
        #expect(sameResCodec.relativePath == "Movie Name (2020)/Movie Name (2020) - 1080p x264.mkv")

        let missingYear = withTMDB.moviePath(
            context: MovieLayoutContext(title: "Inception", year: nil, fileExtension: "mkv")
        )
        #expect(missingYear.relativePath == nil)
        #expect(missingYear.needsReview == true)
    }

    @Test("Extras: single-version inline tight hyphen vs multi-version Plex subfolders for all 8 types")
    func extraLayouts() {
        let builder = PlexPathBuilder()
        let cases: [(ExtraType, String, String)] = [
            (.behindTheScenes, "-behindthescenes", "Behind The Scenes"),
            (.deleted, "-deleted", "Deleted Scenes"),
            (.featurette, "-featurette", "Featurettes"),
            (.interview, "-interview", "Interviews"),
            (.scene, "-scene", "Scenes"),
            (.short, "-short", "Shorts"),
            (.trailer, "-trailer", "Trailers"),
            (.other, "-other", "Other")
        ]

        for (type, inlineSuffix, subfolder) in cases {
            let single = builder.extraPath(
                context: ExtraLayoutContext(
                    movieFolderPath: "Avatar (2009)",
                    extraTitle: "Behind the Lens",
                    extraType: type,
                    fileExtension: "mkv",
                    movieFolderVersionCount: 1
                )
            )
            #expect(single.relativePath == "Avatar (2009)/Behind the Lens\(inlineSuffix).mkv")

            let multi = builder.extraPath(
                context: ExtraLayoutContext(
                    movieFolderPath: "Avatar (2009)",
                    extraTitle: "Behind the Lens",
                    extraType: type,
                    fileExtension: "mkv",
                    movieFolderVersionCount: 2
                )
            )
            #expect(multi.relativePath == "Avatar (2009)/\(subfolder)/Behind the Lens.mkv")
        }
    }

    @Test("TV shows: TMDB ID on show folder only, season padding, multi-episode, daily, unconfirmed titles, versions")
    func tvLayouts() {
        let builder = PlexPathBuilder(writeTMDBID: true)

        let standard = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Show Name",
                showYear: 2020,
                tmdbID: 12345,
                season: 1,
                episodeRange: 1...1,
                confirmedEpisodeTitles: ["Pilot"],
                fileExtension: "mkv"
            )
        )
        #expect(standard.relativePath == "Show Name (2020) {tmdb-12345}/Season 01/Show Name (2020) - s01e01 - Pilot.mkv")
        #expect(standard.needsReview == false)

        let special = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Show Name",
                showYear: 2020,
                season: 0,
                episodeRange: 1...1,
                confirmedEpisodeTitles: ["Holiday Special"],
                fileExtension: "mkv"
            )
        )
        #expect(special.relativePath == "Show Name (2020)/Season 00/Show Name (2020) - s00e01 - Holiday Special.mkv")

        let season100 = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Long Show",
                showYear: 1990,
                season: 100,
                episodeRange: 1...1,
                fileExtension: "mkv"
            )
        )
        #expect(season100.relativePath == "Long Show (1990)/Season 100/Long Show (1990) - s100e01.mkv")
        #expect(season100.needsReview == true)

        let multiDefaultOmit = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Show Name",
                showYear: 2020,
                season: 1,
                episodeRange: 1...2,
                confirmedEpisodeTitles: ["Part One", "Part Two"],
                fileExtension: "mkv"
            )
        )
        #expect(multiDefaultOmit.relativePath == "Show Name (2020)/Season 01/Show Name (2020) - s01e01-e02.mkv")
        #expect(multiDefaultOmit.needsReview == false)

        let multiJoined = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Show Name",
                showYear: 2020,
                season: 2,
                episodeRange: 18...19,
                confirmedEpisodeTitles: ["Part A", "Part B"],
                fileExtension: "mkv",
                includeJoinedMultiEpisodeTitle: true
            )
        )
        #expect(multiJoined.relativePath == "Show Name (2020)/Season 02/Show Name (2020) - s02e18-e19 - Part A & Part B.mkv")
        #expect(multiJoined.needsReview == false)

        let dailyConfirmed = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "The Colbert Report",
                showYear: 2005,
                season: 7,
                airDate: "2011-11-15",
                confirmedEpisodeTitles: ["Elijah Wood"],
                fileExtension: "avi"
            )
        )
        #expect(dailyConfirmed.relativePath == "The Colbert Report (2005)/Season 07/The Colbert Report (2005) - 2011-11-15 - Elijah Wood.avi")
        #expect(dailyConfirmed.needsReview == false)

        let dailyMissingSeason = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "The Colbert Report",
                showYear: 2005,
                season: nil,
                airDate: "2011-11-15",
                fileExtension: "avi"
            )
        )
        #expect(dailyMissingSeason.relativePath == nil)
        #expect(dailyMissingSeason.needsReview == true)

        let tvVersion1080 = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Show Name",
                showYear: 2020,
                season: 1,
                episodeRange: 1...1,
                confirmedEpisodeTitles: ["Pilot"],
                fileExtension: "mkv",
                resolution: "1080p",
                needsVersionSuffix: true
            )
        )
        let tvVersion2160 = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Show Name",
                showYear: 2020,
                season: 1,
                episodeRange: 1...1,
                confirmedEpisodeTitles: ["Pilot"],
                fileExtension: "mkv",
                resolution: "2160p",
                needsVersionSuffix: true
            )
        )
        #expect(tvVersion1080.relativePath == "Show Name (2020)/Season 01/Show Name (2020) - s01e01 - Pilot - 1080p.mkv")
        #expect(tvVersion2160.relativePath == "Show Name (2020)/Season 01/Show Name (2020) - s01e01 - Pilot - 2160p.mkv")

        let missingShowYear = builder.tvEpisodePath(
            context: TVEpisodeLayoutContext(
                showTitle: "Show Name",
                showYear: nil,
                season: 1,
                episodeRange: 1...1,
                fileExtension: "mkv"
            )
        )
        #expect(missingShowYear.relativePath == nil)
        #expect(missingShowYear.needsReview == true)
    }

    @Test("Subtitles and VobSub pairs follow video stem naming")
    func subtitleLayouts() {
        let builder = PlexPathBuilder()
        let videoPath = "Avatar (2009)/Avatar (2009).mkv"

        #expect(builder.subtitlePath(videoProposedPath: videoPath, languageTag: "en", fileExtension: "srt") == "Avatar (2009)/Avatar (2009).en.srt")
        #expect(builder.subtitlePath(videoProposedPath: videoPath, languageTag: "en.forced", fileExtension: "srt") == "Avatar (2009)/Avatar (2009).en.forced.srt")
        #expect(builder.subtitlePath(videoProposedPath: videoPath, languageTag: "und", fileExtension: "srt") == "Avatar (2009)/Avatar (2009).und.srt")
        #expect(builder.subtitlePath(videoProposedPath: videoPath, languageTag: "en", fileExtension: "sub") == "Avatar (2009)/Avatar (2009).en.sub")
        #expect(builder.subtitlePath(videoProposedPath: videoPath, languageTag: "en", fileExtension: "idx") == "Avatar (2009)/Avatar (2009).en.idx")
    }
}
