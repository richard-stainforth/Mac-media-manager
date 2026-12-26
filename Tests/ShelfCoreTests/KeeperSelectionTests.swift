import Foundation
import Testing
@testable import ShelfCore

@Suite("Keeper Selection Priority Tests")
struct KeeperSelectionTests {
    private let selector = KeeperSelector()
    private let sourceRoot = LibraryRoot(id: 1, role: .source, displayName: "Source", path: "/sandbox/Source")
    private let moviesRoot = LibraryRoot(id: 2, role: .moviesDestination, displayName: "Movies", path: "/sandbox/Movies")

    private func makeItem(
        id: Int64,
        rootID: Int64,
        path: String,
        proposedPath: String? = nil,
        tmdbID: Int? = nil,
        edition: String? = nil,
        year: Int? = nil,
        resolution: String? = nil,
        source: String? = nil,
        codec: String? = nil
    ) -> MediaItem {
        let url = URL(fileURLWithPath: path)
        return MediaItem(
            id: id,
            rootID: rootID,
            absolutePath: path,
            relativePath: url.lastPathComponent,
            filename: url.lastPathComponent,
            fileExtension: url.pathExtension.lowercased(),
            category: .video,
            classification: .movie,
            reviewStatus: .confirmed,
            fileSize: 1_000_000,
            mtimeNs: 1,
            parsedYear: year,
            parsedEdition: edition,
            parsedTMDBID: tmdbID,
            parsedResolution: resolution,
            parsedSource: source,
            parsedVideoCodec: codec,
            proposedPath: proposedPath
        )
    }

    @Test("Prefers canonical Plex library path over non-canonical destination path and source folder")
    func prefersCanonicalLibraryPath() {
        let canonicalRel = "Avatar (2009) {tmdb-19995}/Avatar (2009) {tmdb-19995}.mkv"
        let canonical = makeItem(
            id: 1,
            rootID: 2,
            path: "/sandbox/Movies/\(canonicalRel)",
            proposedPath: canonicalRel
        )
        let insideDestNonCanonical = makeItem(
            id: 2,
            rootID: 2,
            path: "/sandbox/Movies/Unsorted/Avatar.2009.1080p.BluRay.x264.mkv",
            proposedPath: canonicalRel
        )
        let inSourceInformative = makeItem(
            id: 3,
            rootID: 1,
            path: "/sandbox/Source/Avatar (2009) {tmdb-19995} {edition-Extended} 2160p BluRay x265.mkv",
            proposedPath: canonicalRel
        )

        let recommendation = selector.recommendKeeper(
            among: [inSourceInformative, insideDestNonCanonical, canonical],
            roots: [sourceRoot, moviesRoot]
        )
        #expect(recommendation.mediaItemID == 1)
        #expect(recommendation.reason.lowercased().contains("canonical"))
    }

    @Test("Prefers copy inside destination root over copy outside even if outside has a richer filename")
    func prefersDestinationRootOverSource() {
        let insideDest = makeItem(
            id: 10,
            rootID: 2,
            path: "/sandbox/Movies/unsorted/movie.mkv"
        )
        let outsideDest = makeItem(
            id: 11,
            rootID: 1,
            path: "/sandbox/Source/Movie (2020) {tmdb-123} {edition-Director's Cut} 2160p BluRay x265.mkv"
        )

        let recommendation = selector.recommendKeeper(
            among: [outsideDest, insideDest],
            roots: [sourceRoot, moviesRoot]
        )
        #expect(recommendation.mediaItemID == 10)
        #expect(recommendation.reason.lowercased().contains("destination"))
    }

    @Test("Prefers more informative filename ({tmdb-id}, {edition}, year, resolution, source, codec) when tier matches")
    func prefersInformativeFilename() {
        let bare = makeItem(
            id: 20,
            rootID: 1,
            path: "/sandbox/Source/blade.mkv"
        )
        let withYearAndRes = makeItem(
            id: 21,
            rootID: 1,
            path: "/sandbox/Source/Blade Runner (1982) 1080p.mkv"
        )
        let richest = makeItem(
            id: 22,
            rootID: 1,
            path: "/sandbox/Source/Blade Runner (1982) {tmdb-78} {edition-Final Cut} 2160p BluRay x265.mkv"
        )

        let recommendation = selector.recommendKeeper(
            among: [bare, withYearAndRes, richest],
            roots: [sourceRoot, moviesRoot]
        )
        #expect(recommendation.mediaItemID == 22)
        #expect(recommendation.reason.lowercased().contains("informative"))
    }

    @Test("Breaks ties deterministically by shortest path then lexical order")
    func shortestPathThenLexicalTieBreak() {
        let longer = makeItem(id: 30, rootID: 1, path: "/sandbox/Source/deep/folder/film.mkv")
        let shorter = makeItem(id: 31, rootID: 1, path: "/sandbox/Source/a/film.mkv")

        let shortestWin = selector.recommendKeeper(among: [longer, shorter], roots: [sourceRoot, moviesRoot])
        #expect(shortestWin.mediaItemID == 31)

        let lexB = makeItem(id: 40, rootID: 1, path: "/sandbox/Source/b/film.mkv")
        let lexA = makeItem(id: 41, rootID: 1, path: "/sandbox/Source/a/film.mkv")

        let lexicalWin = selector.recommendKeeper(among: [lexB, lexA], roots: [sourceRoot, moviesRoot])
        #expect(lexicalWin.mediaItemID == 41)
    }
}
