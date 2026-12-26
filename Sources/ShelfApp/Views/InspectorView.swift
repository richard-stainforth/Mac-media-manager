import AppKit
import ShelfCore
import SwiftUI

/// Inspector displaying paths, TMDB match status, probe/parsed metadata, hash status,
/// review reason, companions, and Reveal in Finder. Contains no Trash/delete action.
struct InspectorView: View {
    let item: MediaItem
    let companions: [CompanionFile]
    var itemMatches: [ItemMatchRecord] = []
    var pinnedMatch: PinnedMatch? = nil
    var onSearchOrPinTMDB: (() -> Void)? = nil

    private var canSearchTMDB: Bool {
        item.category == .video && (item.classification == .movie || item.classification == .tvEpisode)
    }

    private var primaryMatch: ItemMatchRecord? {
        itemMatches.first(where: { $0.matchStatus == MatchStatus.pinned.rawValue })
            ?? itemMatches.first(where: { $0.matchStatus == MatchStatus.accepted.rawValue })
            ?? itemMatches.first(where: { $0.matchStatus == MatchStatus.autoAccepted.rawValue })
    }

    private var candidateCount: Int {
        itemMatches.filter { $0.matchStatus == MatchStatus.candidate.rawValue }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection

                Divider()

                pathsSection

                if canSearchTMDB || pinnedMatch != nil || !itemMatches.isEmpty {
                    Divider()
                    tmdbSection
                }

                Divider()

                detailsSection

                if let reviewReason = item.reviewReason, !reviewReason.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Review reason")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(reviewReason)
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                }

                if let probeError = item.probeError, !probeError.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Probe warning")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(probeError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                if !companions.isEmpty {
                    Divider()
                    companionsSection
                }

                Divider()

                Button {
                    revealInFinder()
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .disabled(!FileManager.default.fileExists(atPath: item.absolutePath))
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.filename)
                .font(.headline)
                .textSelection(.enabled)

            HStack(spacing: 6) {
                Text(typeLabel)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))

                Text(item.statusBadge)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(statusForegroundColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(statusBackgroundColor))
            }
        }
    }

    private var pathsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            pathBlock(title: "Current path", value: item.absolutePath, isPlaceholder: false)
            if let proposed = item.proposedPath, !proposed.isEmpty {
                pathBlock(title: "Proposed path", value: proposed, isPlaceholder: false)
            } else {
                pathBlock(title: "Proposed path", value: proposedPathPlaceholder, isPlaceholder: true)
            }
        }
    }

    private var tmdbSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TMDB match")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let pinnedMatch {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    inspectorRow("Status", value: "Pinned")
                    inspectorRow("Title", value: pinnedMatch.canonicalTitle)
                    if let year = pinnedMatch.releaseYear {
                        inspectorRow("Year", value: String(year))
                    }
                    inspectorRow("TMDB ID", value: "\(pinnedMatch.tmdbMediaType.rawValue)-\(pinnedMatch.tmdbID)")
                    if let epTitle = pinnedMatch.episodeTitle, !epTitle.isEmpty {
                        inspectorRow("Episode title", value: epTitle)
                    }
                }
                .font(.callout)
            } else if let primaryMatch {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    inspectorRow("Status", value: matchStatusLabel(primaryMatch.matchStatus))
                    inspectorRow("Title", value: primaryMatch.canonicalTitle)
                    if let year = primaryMatch.releaseYear {
                        inspectorRow("Year", value: String(year))
                    }
                    inspectorRow("TMDB ID", value: "\(primaryMatch.tmdbMediaType)-\(primaryMatch.tmdbID)")
                    if let epTitle = primaryMatch.episodeTitle, !epTitle.isEmpty {
                        inspectorRow("Episode title", value: epTitle)
                    }
                }
                .font(.callout)
            } else if candidateCount > 0 {
                Text("\(candidateCount) candidate match(es) awaiting review.")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else {
                Text("Not matched yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if canSearchTMDB, let onSearchOrPinTMDB {
                Button {
                    onSearchOrPinTMDB()
                } label: {
                    Label("Search / Pin TMDB…", systemImage: "magnifyingglass")
                }
                .controlSize(.small)
            }
        }
    }

    private func pathBlock(title: String, value: String, isPlaceholder: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(isPlaceholder ? Color.secondary : Color.primary)
                .textSelection(.enabled)
        }
    }

    private var detailsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Details")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                if let title = item.parsedTitle, !title.isEmpty {
                    inspectorRow("Parsed title", value: title)
                }
                if let year = item.parsedYear {
                    inspectorRow("Year", value: String(year))
                }
                if let season = item.parsedSeason {
                    if let start = item.parsedEpisodeStart {
                        let end = item.parsedEpisodeEnd ?? start
                        let epText = end > start
                            ? String(format: "S%02dE%02d-E%02d", season, start, end)
                            : String(format: "S%02dE%02d", season, start)
                        inspectorRow("Episode", value: epText)
                    } else {
                        inspectorRow("Season", value: String(format: "Season %02d", season))
                    }
                } else if let absoluteEp = item.parsedAbsoluteEp {
                    inspectorRow("Absolute episode", value: String(absoluteEp))
                }
                if let airDate = item.parsedAirDate {
                    inspectorRow("Air date", value: airDate)
                }
                if let edition = item.parsedEdition {
                    inspectorRow("Edition", value: edition)
                }
                if let part = item.parsedPartIndex {
                    inspectorRow("Part", value: "part\(part)")
                }
                if let extraType = item.parsedExtraType {
                    inspectorRow("Extra type", value: extraType.rawValue)
                }

                inspectorRow("Resolution", value: resolutionDisplay)
                inspectorRow("Duration", value: durationDisplay)
                inspectorRow("Video codec", value: item.videoCodec ?? item.parsedVideoCodec ?? "Unknown")
                inspectorRow("Audio codec", value: item.audioCodec ?? item.parsedAudioCodec ?? "Unknown")
                inspectorRow("File size", value: formatFileSize(item.fileSize))
                inspectorRow("Hash status", value: hashStatusDisplay)
            }
            .font(.callout)
        }
    }

    private var companionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Companion files (\(companions.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(companions, id: \.absolutePath) { companion in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(companion.filename)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if let lang = companion.languageCode {
                            Text(lang)
                                .font(.caption2.monospaced())
                                .foregroundStyle(companion.needsReview ? Color.orange : Color.secondary)
                        }
                    }
                    if let proposed = companion.proposedPath {
                        Text(proposed)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
    }

    private func inspectorRow(_ label: String, value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .textSelection(.enabled)
        }
    }

    private var typeLabel: String {
        if let classification = item.classification {
            return classification.displayLabel
        }
        return item.category.rawValue
    }

    private var proposedPathPlaceholder: String {
        if item.category == .packed {
            return "Not renamed (packed archive or disk image)"
        }
        if item.category == .music || item.category == .audiobook || item.category == .photo {
            return "Left untouched"
        }
        if item.classification == .sample {
            return "Excluded (sample)"
        }
        return "None"
    }

    private var resolutionDisplay: String {
        if let effective = item.effectiveResolution {
            if let width = item.width, let height = item.height {
                return "\(effective) (\(width) × \(height))"
            }
            return effective
        }
        if let width = item.width, let height = item.height {
            return "\(width) × \(height)"
        }
        return "Unknown"
    }

    private var durationDisplay: String {
        guard let seconds = item.durationSeconds, seconds.isFinite, seconds >= 0 else {
            return "Unknown"
        }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
        formatter.zeroFormattingBehavior = .pad
        return formatter.string(from: seconds) ?? "Unknown"
    }

    private var hashStatusDisplay: String {
        let prefixSource = item.fullHashSHA256 ?? item.fastHashSHA256
        if let prefixSource, !prefixSource.isEmpty {
            return "\(item.hashStatus.rawValue) (\(String(prefixSource.prefix(12)))…)"
        }
        return item.hashStatus.rawValue
    }

    private func matchStatusLabel(_ raw: String) -> String {
        switch raw {
        case MatchStatus.autoAccepted.rawValue:
            return "Auto-accepted"
        case MatchStatus.accepted.rawValue:
            return "Accepted"
        case MatchStatus.pinned.rawValue:
            return "Pinned"
        case MatchStatus.candidate.rawValue:
            return "Candidate"
        case MatchStatus.rejected.rawValue:
            return "Rejected"
        default:
            return raw
        }
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private var statusForegroundColor: Color {
        if item.category == .packed {
            return .secondary
        }
        switch item.reviewStatus {
        case .needsReview:
            return .orange
        case .flagged:
            return .secondary
        case .ready, .confirmed:
            return .green
        case .pending, .ignored:
            return .secondary
        }
    }

    private var statusBackgroundColor: Color {
        if item.category == .packed {
            return Color.secondary.opacity(0.14)
        }
        switch item.reviewStatus {
        case .needsReview:
            return Color.orange.opacity(0.15)
        case .ready, .confirmed:
            return Color.green.opacity(0.14)
        case .flagged, .pending, .ignored:
            return Color.secondary.opacity(0.14)
        }
    }

    private func revealInFinder() {
        let url = URL(fileURLWithPath: item.absolutePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
