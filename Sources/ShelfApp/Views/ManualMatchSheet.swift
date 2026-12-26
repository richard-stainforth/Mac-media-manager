import ShelfCore
import SwiftUI

struct ManualMatchSheet: View {
    let item: MediaItem
    let hasAPIKey: Bool
    let onSearch: (String, Int?, TMDBMediaType) async throws -> [MatchCandidate]
    let onAccept: (MatchCandidate) async -> Bool
    let onPinID: (TMDBMediaType, Int, Int?, ClosedRange<Int>?) async -> Bool
    let onOpenSettings: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var query: String
    @State private var yearText: String
    @State private var mediaType: TMDBMediaType
    @State private var results: [MatchCandidate] = []
    @State private var isSearching: Bool = false
    @State private var isSubmitting: Bool = false
    @State private var hasSearched: Bool = false
    @State private var searchError: String?

    @State private var pinIDText: String = ""
    @State private var seasonText: String
    @State private var episodeStartText: String
    @State private var episodeEndText: String

    init(
        item: MediaItem,
        hasAPIKey: Bool,
        onSearch: @escaping (String, Int?, TMDBMediaType) async throws -> [MatchCandidate],
        onAccept: @escaping (MatchCandidate) async -> Bool,
        onPinID: @escaping (TMDBMediaType, Int, Int?, ClosedRange<Int>?) async -> Bool,
        onOpenSettings: @escaping () -> Void
    ) {
        self.item = item
        self.hasAPIKey = hasAPIKey
        self.onSearch = onSearch
        self.onAccept = onAccept
        self.onPinID = onPinID
        self.onOpenSettings = onOpenSettings

        _query = State(initialValue: item.parsedTitle ?? "")
        _yearText = State(initialValue: item.parsedYear.map(String.init) ?? "")
        _mediaType = State(initialValue: item.classification == .tvEpisode ? .tv : .movie)
        _seasonText = State(initialValue: item.parsedSeason.map(String.init) ?? "")
        _episodeStartText = State(initialValue: item.parsedEpisodeStart.map(String.init) ?? "")
        _episodeEndText = State(initialValue: item.parsedEpisodeEnd.map(String.init) ?? "")
    }

    private var parsedYear: Int? {
        let trimmed = yearText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let year = Int(trimmed), (1888...2100).contains(year) else {
            return nil
        }
        return year
    }

    private var yearInputInvalid: Bool {
        let trimmed = yearText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && parsedYear == nil
    }

    private var parsedPinID: Int? {
        let trimmed = pinIDText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value > 0 else {
            return nil
        }
        return value
    }

    private var parsedSeasonOverride: Int? {
        let trimmed = seasonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= 0 else {
            return nil
        }
        return value
    }

    private var parsedEpisodeRangeOverride: ClosedRange<Int>? {
        let startTrimmed = episodeStartText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = Int(startTrimmed), start >= 0 else {
            return nil
        }
        let endTrimmed = episodeEndText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let end = Int(endTrimmed), end >= start {
            return start...end
        }
        return start...start
    }

    private var canSearch: Bool {
        hasAPIKey
            && !isSearching
            && !isSubmitting
            && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !yearInputInvalid
    }

    private var canPin: Bool {
        hasAPIKey && !isSubmitting && parsedPinID != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            if !hasAPIKey {
                missingKeyNotice
            }

            searchControls

            Divider()

            resultsSection

            Divider()

            manualPinSection

            if let searchError, !searchError.isEmpty {
                Text(searchError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 600)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Search / Pin TMDB Match")
                .font(.title3.weight(.semibold))
            Text(item.filename)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var missingKeyNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "key")
                .foregroundStyle(.orange)
            Text("No TMDB API v3 key is saved in Keychain. Add one in Settings to search or pin by ID.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Open Settings…") {
                dismiss()
                onOpenSettings()
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.10))
        )
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField("Title query", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if canSearch {
                            runSearch()
                        }
                    }

                TextField("Year", text: $yearText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 82)
                    .onSubmit {
                        if canSearch {
                            runSearch()
                        }
                    }

                Picker("Type", selection: $mediaType) {
                    Text("Movie").tag(TMDBMediaType.movie)
                    Text("TV Show").tag(TMDBMediaType.tv)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)

                Button {
                    runSearch()
                } label: {
                    if isSearching {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Search")
                    }
                }
                .disabled(!canSearch)
            }

            if yearInputInvalid {
                Text("Enter a 4-digit year between 1888 and 2100, or leave Year blank.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var resultsSection: some View {
        Group {
            if isSearching {
                VStack {
                    ProgressView("Searching TMDB…")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                EmptyStateView(
                    systemImage: "magnifyingglass",
                    title: hasSearched ? "No TMDB matches found." : "Search TMDB by title.",
                    message: hasSearched
                        ? "Try broadening the title, clearing the year, or pinning a numeric TMDB ID below."
                        : "Enter a title and optional release year, then click Search."
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(results) { candidate in
                            resultRow(candidate)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func resultRow(_ candidate: MatchCandidate) -> some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: candidate.thumbnailURL) { phase in
                switch phase {
                case let .success(image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                case .failure:
                    posterPlaceholder(for: candidate.mediaType)
                case .empty:
                    posterPlaceholder(for: candidate.mediaType)
                @unknown default:
                    posterPlaceholder(for: candidate.mediaType)
                }
            }
            .frame(width: 42, height: 63)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(candidate.title)
                        .font(.headline)
                        .lineLimit(1)
                    if let year = candidate.year {
                        Text("(\(String(year)))")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text("tmdb-\(candidate.tmdbID)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                }

                if let overview = candidate.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else {
                    Text("No overview available.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 6) {
                Button("Accept") {
                    accept(candidate)
                }
                .disabled(isSubmitting)

                Button {
                    pin(mediaType: candidate.mediaType, tmdbID: candidate.tmdbID)
                } label: {
                    Label("Pin", systemImage: "pin")
                }
                .controlSize(.small)
                .disabled(isSubmitting || !hasAPIKey)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func posterPlaceholder(for mediaType: TMDBMediaType) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.secondary.opacity(0.15))
            Image(systemName: mediaType == .tv ? "tv" : "film")
                .foregroundStyle(.secondary)
        }
    }

    private var manualPinSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pin exact numeric TMDB ID")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                TextField("TMDB ID (e.g. 272)", text: $pinIDText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)

                if mediaType == .tv {
                    TextField("Season", text: $seasonText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 68)
                    TextField("Ep start", text: $episodeStartText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                    TextField("Ep end", text: $episodeEndText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                }

                Spacer()

                Button {
                    if let id = parsedPinID {
                        pin(mediaType: mediaType, tmdbID: id)
                    }
                } label: {
                    Label("Pin TMDB ID", systemImage: "pin.fill")
                }
                .disabled(!canPin)
            }

            Text("A pinned TMDB ID overrides filename parsing across re-scans.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func runSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, hasAPIKey else { return }

        searchError = nil
        isSearching = true
        hasSearched = true

        Task {
            do {
                let matches = try await onSearch(trimmed, parsedYear, mediaType)
                results = matches
            } catch {
                results = []
                searchError = String(describing: error)
            }
            isSearching = false
        }
    }

    private func accept(_ candidate: MatchCandidate) {
        searchError = nil
        isSubmitting = true
        Task {
            let ok = await onAccept(candidate)
            isSubmitting = false
            if ok {
                dismiss()
            } else {
                searchError = "Could not accept the selected TMDB match."
            }
        }
    }

    private func pin(mediaType: TMDBMediaType, tmdbID: Int) {
        searchError = nil
        isSubmitting = true
        Task {
            let ok = await onPinID(
                mediaType,
                tmdbID,
                mediaType == .tv ? parsedSeasonOverride : nil,
                mediaType == .tv ? parsedEpisodeRangeOverride : nil
            )
            isSubmitting = false
            if ok {
                dismiss()
            } else {
                searchError = "Could not pin TMDB \(mediaType.rawValue) ID \(tmdbID)."
            }
        }
    }
}
