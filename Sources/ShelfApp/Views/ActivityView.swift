import ShelfCore
import SwiftUI

struct ActivityRow: Identifiable, Sendable, Equatable, Hashable {
    let id: String
    let entry: ActivityEntry

    init(entry: ActivityEntry, fallbackIndex: Int) {
        if let dbID = entry.id {
            self.id = "activity-\(dbID)"
        } else {
            self.id = "activity-local-\(fallbackIndex)"
        }
        self.entry = entry
    }
}

struct ActivityView: View {
    let entries: [ActivityEntry]
    @Binding var selectedRowID: String?
    var canUndo: Bool = false
    var isUndoing: Bool = false
    var onUndoLastApply: (() -> Void)? = nil
    var onScanNow: () -> Void

    private var rows: [ActivityRow] {
        entries.enumerated().map { index, entry in
            ActivityRow(entry: entry, fallbackIndex: index)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if canUndo, let onUndoLastApply {
                HStack(spacing: 10) {
                    Text("An applied batch can be undone in reverse order.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        onUndoLastApply()
                    } label: {
                        Label("Undo Last Apply", systemImage: "arrow.uturn.backward")
                    }
                    .controlSize(.small)
                    .disabled(isUndoing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.bar)
                .overlay(alignment: .bottom) {
                    Divider()
                }
            }

            if rows.isEmpty {
                EmptyStateView(
                    systemImage: "clock",
                    title: "No activity yet.",
                    message: "Scan your folders to record inventory, TMDB, plan, and duplicate activity.",
                    actionTitle: "Scan Now",
                    action: onScanNow
                )
            } else {
                List(rows, selection: $selectedRowID) { row in
                    ActivityEntryRowView(entry: row.entry)
                        .tag(row.id)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }
}

private struct ActivityEntryRowView: View {
    let entry: ActivityEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .frame(width: 16)
                .accessibilityLabel(entry.level.rawValue)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(entry.category.rawValue.uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(entry.createdAt.formatted(date: .abbreviated, time: .standard))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(entry.message)
                    .font(.body)
                if let detail = entry.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    private var iconName: String {
        switch entry.level {
        case .info:
            return "info.circle"
        case .warning:
            return "exclamationmark.triangle"
        case .error:
            return "xmark.octagon"
        }
    }

    private var iconColor: Color {
        switch entry.level {
        case .info:
            return .secondary
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }
}

struct ActivityInspectorView: View {
    let entry: ActivityEntry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.category.rawValue.capitalized)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(entry.message)
                        .font(.headline)
                        .textSelection(.enabled)
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Level")
                            .foregroundStyle(.secondary)
                        Text(entry.level.rawValue)
                    }
                    GridRow {
                        Text("Category")
                            .foregroundStyle(.secondary)
                        Text(entry.category.rawValue)
                    }
                    GridRow {
                        Text("Time")
                            .foregroundStyle(.secondary)
                        Text(entry.createdAt.formatted(date: .long, time: .standard))
                            .monospacedDigit()
                    }
                }
                .font(.callout)

                if let detail = entry.detail, !detail.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Detail")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(detail)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
