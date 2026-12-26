import Foundation
import ShelfCore
import Testing
@testable import ShelfApp

@Suite("Navigation and Safe Defaults")
struct PhaseGatingTests {
    @Test("Sidebar exposes all seven sections in SPEC order")
    func sidebarContainsAllSevenSections() {
        let sections = SidebarSection.allCases
        #expect(sections == [.sources, .movies, .tvShows, .needsReview, .plan, .duplicates, .activity])

        let titles = sections.map(\.title)
        #expect(titles == ["Sources", "Movies", "TV Shows", "Needs review", "Plan", "Duplicates", "Activity"])
    }

    @MainActor
    @Test("AppViewModel defaults to dry-run with posters disabled and filters all sections cleanly")
    func viewModelDefaultsAndSectionFiltering() {
        let viewModel = AppViewModel(
            bookmarkStore: PlainPathBookmarkStore(),
            secretStore: InMemorySecretStore()
        )
        #expect(viewModel.selectedSection == .sources)
        #expect(viewModel.hasConfiguredFolders == false)
        #expect(viewModel.minimumFeatureSizeMiB == 50)
        #expect(viewModel.isDryRun == true)
        #expect(viewModel.settings.downloadPosters == false)
        #expect(viewModel.settings.writeTMDBID == true)
        #expect(viewModel.planMode == .move)
        #expect(viewModel.canUndo == false)

        let sourceRoot = LibraryRoot(
            id: 1,
            role: .source,
            displayName: "Downloads",
            path: "/tmp/downloads"
        )
        viewModel.roots = [sourceRoot]

        let movie = MediaItem(
            id: 1,
            rootID: 1,
            absolutePath: "/tmp/downloads/Avatar (2009).mkv",
            relativePath: "Avatar (2009).mkv",
            filename: "Avatar (2009).mkv",
            fileExtension: "mkv",
            category: .video,
            classification: .movie,
            reviewStatus: .ready,
            fileSize: 1024,
            mtimeNs: 1,
            parsedTitle: "Avatar",
            parsedYear: 2009,
            coveringRoles: [.source]
        )
        let episode = MediaItem(
            id: 2,
            rootID: 1,
            absolutePath: "/tmp/downloads/Breaking.Bad.S01E01.mkv",
            relativePath: "Breaking.Bad.S01E01.mkv",
            filename: "Breaking.Bad.S01E01.mkv",
            fileExtension: "mkv",
            category: .video,
            classification: .tvEpisode,
            reviewStatus: .needsReview,
            fileSize: 1024,
            mtimeNs: 1,
            parsedTitle: "Breaking Bad",
            parsedSeason: 1,
            parsedEpisodeStart: 1,
            parsedEpisodeEnd: 1,
            coveringRoles: [.source]
        )
        let archive = MediaItem(
            id: 3,
            rootID: 1,
            absolutePath: "/tmp/downloads/disc.iso",
            relativePath: "disc.iso",
            filename: "disc.iso",
            fileExtension: "iso",
            category: .packed,
            classification: nil,
            reviewStatus: .flagged,
            fileSize: 2048,
            mtimeNs: 1,
            coveringRoles: [.source]
        )

        viewModel.items = [movie, episode, archive]

        #expect(viewModel.sectionCounts[.sources] == 3)
        #expect(viewModel.sectionCounts[.movies] == 1)
        #expect(viewModel.sectionCounts[.tvShows] == 1)
        #expect(viewModel.sectionCounts[.needsReview] == 1)
        #expect(viewModel.sectionCounts[.plan] == 0)
        #expect(viewModel.sectionCounts[.duplicates] == 0)
        #expect(archive.statusBadge == "packed — not renamed")

        viewModel.selectedSection = .movies
        #expect(viewModel.filteredItems.map(\.filename) == ["Avatar (2009).mkv"])

        viewModel.selectedSection = .tvShows
        #expect(viewModel.filteredItems.map(\.filename) == ["Breaking.Bad.S01E01.mkv"])

        viewModel.selectedSection = .needsReview
        #expect(viewModel.filteredItems.map(\.filename) == ["Breaking.Bad.S01E01.mkv"])
    }
}
