import AppKit
import ShelfCore
import SwiftUI

struct DuplicatesView: View {
    let groups: [DuplicateGroup]
    let isScanning: Bool
    let progress: HashProgress?
    let isTrashing: Bool
    let lastStatusMessage: String?
    let hasVideoItems: Bool
    @Binding var selectedItemPath: String?
    let onScanDuplicates: () -> Void
    let onCancelScan: () -> Void
    let onSetKeeper: (Int64, Int64) -> Void
    let onRequestTrashGroup: (DuplicateGroup) -> Void
    let onRequestTrashAllNonKeepers: () -> Void
    let onScanLibrary: () -> Void

    private var totalNonKeeperCount: Int {
        groups.reduce(0) { $0 + $1.nonKeeperActiveMembers.count }
    }

    private var totalReclaimableBytes: Int64 {
        groups.reduce(Int64(0)) { partial, group in
            partial + group.fileSize * Int64(group.nonKeeperActiveMembers.count)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            if isScanning {
                progressBanner
            }

            if let lastStatusMessage, !lastStatusMessage.isEmpty, !isScanning {
                statusBanner(lastStatusMessage)
            }

            if !hasVideoItems && groups.isEmpty && !isScanning {
                EmptyStateView(
                    systemImage: "square.on.square",
                    title: "No video files indexed.",
                    message: "Scan your folders first, then run a streaming SHA-256 check for byte-identical copies.",
                    actionTitle: "Scan Now",
                    action: onScanLibrary
                )
            } else if groups.isEmpty && !isScanning {
                EmptyStateView(
                    systemImage: "square.on.square",
                    title: "No duplicate copies found.",
                    message: "Only byte-identical files are grouped here. Alternate versions (such as 1080p vs 2160p) are kept.",
                    actionTitle: "Scan for Duplicates",
                    action: onScanDuplicates
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(groups, id: \.sha256) { group in
                            DuplicateGroupCardView(
                                group: group,
                                selectedItemPath: $selectedItemPath,
                                isTrashing: isTrashing,
                                onSetKeeper: onSetKeeper,
                                onRequestTrash: {
                                    onRequestTrashGroup(group)
                                }
                            )
                        }
                    }
                    .padding(16)
                }
            }

            footerBar
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(groups.isEmpty ? "Duplicate check" : "\(groups.count) duplicate group(s)")
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                if totalNonKeeperCount > 0 {
                    Text("\(totalNonKeeperCount) non-keeper copy(ies) (\(formatBytes(totalReclaimableBytes)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            Spacer(minLength: 8)

            if isScanning {
                Button("Cancel") {
                    onCancelScan()
                }
                .controlSize(.small)
            } else {
                if groups.count > 1 && totalNonKeeperCount > 0 {
                    Button("Move All Others to Trash…", role: .destructive) {
                        onRequestTrashAllNonKeepers()
                    }
                    .controlSize(.small)
                    .disabled(isTrashing)
                }

                Button("Scan for Duplicates") {
                    onScanDuplicates()
                }
                .controlSize(.small)
                .disabled(!hasVideoItems || isTrashing)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var progressBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView(value: progress?.fractionCompleted ?? 0, total: 1.0)
                    .progressViewStyle(.linear)
                Text("\(Int(((progress?.fractionCompleted ?? 0) * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Text(stageLabel(progress?.stage ?? .groupingBySize))
                    .font(.caption.weight(.medium))
                if let progress, progress.totalFiles > 0 {
                    Text("\(progress.completedFiles)/\(progress.totalFiles) files")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let progress, progress.totalBytesToHash > 0 {
                    Text("(\(formatBytes(progress.bytesHashed)) / \(formatBytes(progress.totalBytesToHash)))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let current = progress?.currentFilePath, !current.isEmpty {
                    Text(URL(fileURLWithPath: current).lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.06))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func statusBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var footerBar: some View {
        HStack {
            Text("Only byte-identical copies appear here. Alternate versions (1080p, 2160p, editions) are kept. Deletion moves files to macOS Trash only.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private func stageLabel(_ stage: HashFunnelStage) -> String {
        switch stage {
        case .groupingBySize:
            return "Grouping by exact file size…"
        case .partialHash:
            return "Hashing first & last 8 MiB…"
        case .fullHash:
            return "Streaming full SHA-256…"
        case .complete:
            return "Complete"
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

private struct DuplicateGroupCardView: View {
    let group: DuplicateGroup
    @Binding var selectedItemPath: String?
    let isTrashing: Bool
    let onSetKeeper: (Int64, Int64) -> Void
    let onRequestTrash: () -> Void

    private var activeMembers: [DuplicateMember] {
        group.activeMembers
    }

    private var keeperID: Int64? {
        group.keeperMember?.mediaItemID
    }

    private var nonKeeperCount: Int {
        group.nonKeeperActiveMembers.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("SHA-256 \(String(group.sha256.prefix(12)))…")
                            .font(.callout.monospaced().weight(.semibold))
                            .textSelection(.enabled)
                        Text(formatBytes(group.fileSize))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("\(activeMembers.count) copies")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                }

                Spacer(minLength: 8)

                Button(role: .destructive) {
                    onRequestTrash()
                } label: {
                    Label("Move others to Trash", systemImage: "trash")
                }
                .controlSize(.small)
                .disabled(isTrashing || activeMembers.count < 2 || nonKeeperCount == 0)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                ForEach(activeMembers, id: \.mediaItemID) { member in
                    DuplicateMemberRowView(
                        member: member,
                        isKeeper: member.mediaItemID == keeperID,
                        isSelected: member.item?.absolutePath == selectedItemPath && selectedItemPath != nil,
                        canSelectKeeper: group.id != nil && !isTrashing,
                        onSelectRow: {
                            if let path = member.item?.absolutePath {
                                selectedItemPath = path
                            }
                        },
                        onChooseKeeper: {
                            if let groupID = group.id {
                                onSetKeeper(groupID, member.mediaItemID)
                            }
                        }
                    )
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

private struct DuplicateMemberRowView: View {
    let member: DuplicateMember
    let isKeeper: Bool
    let isSelected: Bool
    let canSelectKeeper: Bool
    let onSelectRow: () -> Void
    let onChooseKeeper: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                onChooseKeeper()
            } label: {
                Image(systemName: isKeeper ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isKeeper ? Color.accentColor : Color.secondary)
                    .font(.body)
            }
            .buttonStyle(.borderless)
            .disabled(!canSelectKeeper)
            .accessibilityLabel(isKeeper ? "Selected keeper" : "Keep this copy")
            .help(isKeeper ? "Keeper copy (kept)" : "Mark this copy as Keeper")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(member.item?.filename ?? "Item #\(member.mediaItemID)")
                        .font(.callout.weight(isKeeper ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if isKeeper {
                        Text("Keeper")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.green.opacity(0.14)))
                    } else {
                        Text("Non-keeper")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    }

                    if let resolution = member.item?.effectiveResolution {
                        Text(resolution)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let path = member.item?.absolutePath {
                    Text(path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                if isKeeper, let reason = member.keeperReason, !reason.isEmpty {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            if let path = member.item?.absolutePath, FileManager.default.fileExists(atPath: path) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.02))
        )
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onTapGesture {
            onSelectRow()
        }
    }
}
