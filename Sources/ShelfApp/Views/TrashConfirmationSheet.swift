import ShelfCore
import SwiftUI

struct TrashSheetContext: Identifiable, Sendable, Equatable {
    let id: UUID
    let itemsToTrash: [MediaItem]
    let affectedGroups: [DuplicateGroup]

    init(id: UUID = UUID(), itemsToTrash: [MediaItem], affectedGroups: [DuplicateGroup]) {
        self.id = id
        self.itemsToTrash = itemsToTrash
        self.affectedGroups = affectedGroups
    }
}

struct TrashConfirmationSheet: View {
    let itemsToTrash: [MediaItem]
    let affectedGroups: [DuplicateGroup]
    let isTrashing: Bool
    let errorMessage: String?
    let onConfirm: (String) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var typedCount: String = ""

    private var expectedCount: Int {
        itemsToTrash.count
    }

    private var requestedIDs: Set<Int64> {
        Set(itemsToTrash.compactMap(\.id))
    }

    private var wouldLeaveZeroCopies: Bool {
        guard !affectedGroups.isEmpty else { return true }
        for group in affectedGroups {
            let activeIDs = Set(group.activeMembers.map(\.mediaItemID))
            if activeIDs.intersection(requestedIDs).isEmpty {
                continue
            }
            let remaining = activeIDs.subtracting(requestedIDs)
            if remaining.isEmpty {
                return true
            }
        }
        return false
    }

    private var totalBytes: Int64 {
        itemsToTrash.reduce(Int64(0)) { $0 + $1.fileSize }
    }

    private var canConfirm: Bool {
        !isTrashing
            && expectedCount > 0
            && !wouldLeaveZeroCopies
            && typedCount == String(expectedCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "trash")
                    .font(.title2)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Move \(expectedCount) file(s) to Trash?")
                        .font(.title3.weight(.semibold))
                    Text("These exact duplicate copies (\(formatBytes(totalBytes))) will be moved to macOS Trash via Finder. At least one copy in every group is kept.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if wouldLeaveZeroCopies {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text("Blocked: every duplicate group must keep at least one copy.")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.red.opacity(0.10))
                )
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(itemsToTrash, id: \.absolutePath) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.absolutePath)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            Text(formatBytes(item.fileSize))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        Divider()
                    }
                }
                .padding(10)
            }
            .frame(maxWidth: .infinity, minHeight: 140, maxHeight: 260)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 6) {
                Text("Type \(expectedCount) to confirm:")
                    .font(.callout.weight(.medium))
                TextField("\(expectedCount)", text: $typedCount)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isTrashing)

                Button(role: .destructive) {
                    confirmTrash()
                } label: {
                    if isTrashing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Move to Trash")
                    }
                }
                .disabled(!canConfirm)
            }
        }
        .padding(22)
        .frame(width: 600)
    }

    private func confirmTrash() {
        guard canConfirm else { return }
        let confirmation = typedCount
        Task {
            let ok = await onConfirm(confirmation)
            if ok {
                dismiss()
            }
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
