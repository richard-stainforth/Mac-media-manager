import ShelfCore
import SwiftUI

struct InventoryTableRow: Identifiable, Sendable, Equatable, Hashable {
    let id: String
    let item: MediaItem
    let typeSortKey: String
    let titleSortKey: String
    let yearSortKey: Int
    let proposedPathSortKey: String
    let statusSortKey: String

    init(item: MediaItem) {
        self.id = item.absolutePath
        self.item = item
        self.typeSortKey = item.classification?.displayLabel ?? item.category.rawValue
        self.titleSortKey = item.parsedTitle ?? item.filename
        self.yearSortKey = item.parsedYear ?? 0
        self.proposedPathSortKey = item.proposedPath ?? ""
        self.statusSortKey = item.statusBadge
    }
}

struct InventoryTableView: View {
    let items: [MediaItem]
    @Binding var selectedItemPath: String?
    let ffprobeAvailable: Bool
    let ffprobeHint: String?
    let emptyTitle: String
    let emptyMessage: String
    var emptyActionTitle: String? = nil
    var emptyAction: (() -> Void)? = nil

    @State private var sortOrder: [KeyPathComparator<InventoryTableRow>] = [
        KeyPathComparator(\.titleSortKey)
    ]

    private var sortedRows: [InventoryTableRow] {
        items.map(InventoryTableRow.init(item:)).sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !ffprobeAvailable, let ffprobeHint, !ffprobeHint.isEmpty {
                ffprobeBanner(ffprobeHint)
            }

            if items.isEmpty {
                EmptyStateView(
                    systemImage: "doc.text.magnifyingglass",
                    title: emptyTitle,
                    message: emptyMessage,
                    actionTitle: emptyActionTitle,
                    action: emptyAction
                )
            } else {
                Table(sortedRows, selection: $selectedItemPath, sortOrder: $sortOrder) {
                    TableColumn("Type", value: \.typeSortKey) { row in
                        Text(row.typeSortKey)
                            .font(.callout)
                            .foregroundStyle(row.item.category == .packed ? Color.secondary : Color.primary)
                            .lineLimit(1)
                    }
                    .width(min: 88, ideal: 110, max: 150)

                    TableColumn("Title", value: \.titleSortKey) { row in
                        Text(row.titleSortKey)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.item.filename)
                    }
                    .width(min: 140, ideal: 220)

                    TableColumn("Year", value: \.yearSortKey) { row in
                        Text(row.item.parsedYear.map(String.init) ?? "—")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(row.item.parsedYear == nil ? Color.secondary : Color.primary)
                    }
                    .width(min: 52, ideal: 62, max: 80)

                    TableColumn("Proposed Path", value: \.proposedPathSortKey) { row in
                        if let proposed = row.item.proposedPath, !proposed.isEmpty {
                            Text(proposed)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(proposed)
                        } else {
                            Text("—")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .width(min: 180, ideal: 280)

                    TableColumn("Status", value: \.statusSortKey) { row in
                        StatusBadgeView(item: row.item)
                    }
                    .width(min: 110, ideal: 165, max: 230)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }

    private func ffprobeBanner(_ hint: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

private struct StatusBadgeView: View {
    let item: MediaItem

    var body: some View {
        Text(item.statusBadge)
            .font(.caption.weight(.medium))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(backgroundColor))
            .lineLimit(1)
    }

    private var foregroundColor: Color {
        if item.category == .packed || item.category == .music || item.category == .audiobook || item.category == .photo {
            return .secondary
        }
        if item.classification == .sample {
            return .secondary
        }
        switch item.reviewStatus {
        case .needsReview:
            return .orange
        case .ready, .confirmed:
            return .green
        case .flagged, .pending, .ignored:
            return .secondary
        }
    }

    private var backgroundColor: Color {
        if item.category == .packed || item.category == .music || item.category == .audiobook || item.category == .photo {
            return Color.secondary.opacity(0.14)
        }
        if item.classification == .sample {
            return Color.secondary.opacity(0.14)
        }
        switch item.reviewStatus {
        case .needsReview:
            return Color.orange.opacity(0.16)
        case .ready, .confirmed:
            return Color.green.opacity(0.14)
        case .flagged, .pending, .ignored:
            return Color.secondary.opacity(0.14)
        }
    }
}
