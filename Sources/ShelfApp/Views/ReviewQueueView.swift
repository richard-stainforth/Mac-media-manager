import ShelfCore
import SwiftUI

struct ReviewQueueView: View {
    enum DisplayMode: String, CaseIterable, Identifiable {
        case queue
        case table

        var id: String { rawValue }
        var label: String {
            switch self {
            case .queue:
                return "Queue"
            case .table:
                return "Table"
            }
        }
    }

    let items: [MediaItem]
    let candidatesByItemID: [Int64: [MatchCandidate]]
    @Binding var selectedItemPath: String?
    let hasTMDBKey: Bool
    let isMatching: Bool
    let matchStatusMessage: String?
    let ffprobeAvailable: Bool
    let ffprobeHint: String?
    let onMatchNeedsReview: () -> Void
    let onCancelMatch: () -> Void
    let onAcceptCandidate: (MediaItem, MatchCandidate) -> Void
    let onSearchTMDB: (MediaItem) -> Void
    let onOpenSettings: () -> Void
    let onScanNow: () -> Void

    @State private var displayMode: DisplayMode = .queue

    var body: some View {
        VStack(spacing: 0) {
            if !hasTMDBKey {
                missingKeyBanner
            }

            if !items.isEmpty || isMatching || matchStatusMessage != nil {
                headerBar
            }

            if items.isEmpty {
                EmptyStateView(
                    systemImage: "exclamationmark.triangle",
                    title: "Nothing needs review.",
                    message: "Ambiguous items, missing years, and unconfirmed TMDB matches appear here.",
                    actionTitle: "Scan Now",
                    action: onScanNow
                )
            } else if displayMode == .table {
                InventoryTableView(
                    items: items,
                    selectedItemPath: $selectedItemPath,
                    ffprobeAvailable: ffprobeAvailable,
                    ffprobeHint: ffprobeHint,
                    emptyTitle: "Nothing needs review.",
                    emptyMessage: "Ambiguous items and files missing required metadata appear here."
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(items, id: \.absolutePath) { item in
                            ReviewItemCardView(
                                item: item,
                                candidates: item.id.flatMap { candidatesByItemID[$0] } ?? [],
                                isSelected: selectedItemPath == item.absolutePath,
                                hasTMDBKey: hasTMDBKey,
                                isBusy: isMatching,
                                onSelect: {
                                    selectedItemPath = item.absolutePath
                                },
                                onAccept: { candidate in
                                    onAcceptCandidate(item, candidate)
                                },
                                onSearchTMDB: {
                                    selectedItemPath = item.absolutePath
                                    onSearchTMDB(item)
                                }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private var missingKeyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "key")
                .foregroundStyle(.orange)
            Text("Missing TMDB key — add your TMDB API v3 key in Settings to fetch metadata candidates.")
                .font(.callout)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Button("Open Settings") {
                onOpenSettings()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Text("\(items.count) item(s) need review")
                .font(.callout.weight(.medium))
                .monospacedDigit()

            if isMatching {
                ProgressView()
                    .controlSize(.small)
            }

            if let matchStatusMessage, !matchStatusMessage.isEmpty {
                Text(matchStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Picker("View", selection: $displayMode) {
                ForEach(DisplayMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 132)

            if isMatching {
                Button("Cancel") {
                    onCancelMatch()
                }
                .controlSize(.small)
            } else if hasTMDBKey && !items.isEmpty {
                Button("Match with TMDB") {
                    onMatchNeedsReview()
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

private struct ReviewItemCardView: View {
    let item: MediaItem
    let candidates: [MatchCandidate]
    let isSelected: Bool
    let hasTMDBKey: Bool
    let isBusy: Bool
    let onSelect: () -> Void
    let onAccept: (MatchCandidate) -> Void
    let onSearchTMDB: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.filename)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 8) {
                        if let classification = item.classification {
                            Text(classification.displayLabel)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        }
                        if let parsedTitle = item.parsedTitle, !parsedTitle.isEmpty {
                            Text(parsedTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let year = item.parsedYear {
                            Text(String(year))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if let season = item.parsedSeason, let episode = item.parsedEpisodeStart {
                            Text(String(format: "S%02dE%02d", season, episode))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let reason = item.reviewReason, !reason.isEmpty {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Spacer(minLength: 8)

                Button("Search TMDB…") {
                    onSearchTMDB()
                }
                .controlSize(.small)
            }

            if candidates.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: hasTMDBKey ? "info.circle" : "key")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(hasTMDBKey ? "No candidates saved yet. Use Match with TMDB or Search TMDB…" : "Missing TMDB key. Add a key in Settings to fetch candidates.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(candidates) { candidate in
                        CandidateCardRow(
                            candidate: candidate,
                            isBusy: isBusy,
                            onAccept: {
                                onSelect()
                                onAccept(candidate)
                            }
                        )
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.18), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture {
            onSelect()
        }
    }
}

private struct CandidateCardRow: View {
    let candidate: MatchCandidate
    let isBusy: Bool
    let onAccept: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AsyncImage(url: candidate.thumbnailURL) { phase in
                switch phase {
                case let .success(image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                case .failure, .empty:
                    ZStack {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.14))
                        Image(systemName: candidate.mediaType == .tv ? "tv" : "film")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                @unknown default:
                    Color.secondary.opacity(0.14)
                }
            }
            .frame(width: 40, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(candidate.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)

                    if let year = candidate.year {
                        Text("(\(String(year)))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Text("tmdb-\(candidate.tmdbID)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)

                    Text("\(Int((candidate.confidence * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                }

                if let season = candidate.seasonNumber, let episode = candidate.episodeNumber {
                    let epTitle = candidate.episodeTitle.map { " — \($0)" } ?? ""
                    Text(String(format: "S%02dE%02d%@", season, episode, epTitle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let overview = candidate.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            Button("Accept") {
                onAccept()
            }
            .controlSize(.small)
            .disabled(isBusy)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.03))
        )
    }
}
