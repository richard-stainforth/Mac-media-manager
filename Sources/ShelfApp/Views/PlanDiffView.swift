import ShelfCore
import SwiftUI

struct PlanDiffView: View {
    let plan: OrganisePlan?
    let selectedMode: ApplyMode
    let isDryRun: Bool
    let isBuilding: Bool
    let isApplying: Bool
    let canUndo: Bool
    let lastReportSummary: String?
    let hasConfiguredFolders: Bool
    let onModeChange: (ApplyMode) -> Void
    let onToggleOperation: (PlanOperation) -> Void
    let onSetAllSelection: (Bool) -> Void
    let onBuildDryRun: () -> Void
    let onApplySelected: () -> Void
    let onApplyAll: () -> Void
    let onUndoLastApply: () -> Void
    let onOpenSettings: () -> Void

    private var operations: [PlanOperation] {
        plan?.operations ?? []
    }

    private var folderCount: Int {
        operations.filter { $0.opKind == .createDirectory }.count
    }

    private var fileOpCount: Int {
        operations.filter { $0.opKind != .createDirectory }.count
    }

    private var collisionCount: Int {
        operations.filter {
            $0.collisionStatus == .collision || $0.collisionStatus == .outsideRoot
        }.count
    }

    private var applicableOperations: [PlanOperation] {
        operations.filter { op in
            op.collisionStatus != .collision
                && op.collisionStatus != .outsideRoot
                && op.collisionStatus != .excluded
                && op.executionStatus != .applied
        }
    }

    private var selectedApplicableCount: Int {
        applicableOperations.filter(\.isSelected).count
    }

    var body: some View {
        VStack(spacing: 0) {
            controlHeader

            if let lastReportSummary, !lastReportSummary.isEmpty {
                reportBanner(lastReportSummary)
            }

            if !hasConfiguredFolders {
                EmptyStateView(
                    systemImage: "folder",
                    title: "No folders configured.",
                    message: "Configure Movies, TV Shows, and source folders to build a dry-run plan.",
                    actionTitle: "Open Settings",
                    action: onOpenSettings
                )
            } else if plan == nil {
                EmptyStateView(
                    systemImage: "list.bullet.rectangle",
                    title: "No plan built yet.",
                    message: "Build a dry-run plan to inspect proposed folders, renames, moves, and copies before anything changes.",
                    actionTitle: "Dry Run",
                    action: onBuildDryRun
                )
            } else if operations.isEmpty {
                EmptyStateView(
                    systemImage: "checkmark.circle",
                    title: "No pending operations.",
                    message: "All eligible files already match the \(selectedMode.displayName.lowercased()) layout.",
                    actionTitle: "Dry Run",
                    action: onBuildDryRun
                )
            } else {
                diffTable
                footerBar
            }
        }
    }

    private var controlHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker(
                    "Mode",
                    selection: Binding(
                        get: { selectedMode },
                        set: { newMode in
                            if newMode != selectedMode {
                                onModeChange(newMode)
                            }
                        }
                    )
                ) {
                    ForEach(ApplyMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 140)
                .disabled(isApplying || isBuilding)

                statusPill

                Spacer(minLength: 8)

                if isBuilding || isApplying {
                    ProgressView()
                        .controlSize(.small)
                }

                Button("Dry Run") {
                    onBuildDryRun()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!hasConfiguredFolders || isApplying || isBuilding)

                Button("Apply Selected") {
                    onApplySelected()
                }
                .disabled(isApplying || isBuilding || selectedApplicableCount == 0)

                Button("Apply All") {
                    onApplyAll()
                }
                .disabled(isApplying || isBuilding || applicableOperations.isEmpty)

                if canUndo {
                    Button {
                        onUndoLastApply()
                    } label: {
                        Label("Undo Last Apply", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(isApplying || isBuilding)
                }
            }

            HStack(spacing: 16) {
                summaryMetric(label: "Folders", value: "\(folderCount)")
                summaryMetric(label: "File ops", value: "\(fileOpCount)")
                summaryMetric(label: "Selected", value: "\(selectedApplicableCount)")
                summaryMetric(
                    label: "Collisions",
                    value: "\(collisionCount)",
                    tint: collisionCount > 0 ? .orange : .secondary
                )

                Spacer(minLength: 8)

                if !applicableOperations.isEmpty {
                    Button("Select All") {
                        onSetAllSelection(true)
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                    .disabled(isApplying)

                    Button("Select None") {
                        onSetAllSelection(false)
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                    .disabled(isApplying)
                }
            }
            .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var statusPill: some View {
        let text: String
        let fg: Color
        let bg: Color

        if isDryRun {
            text = "DRY RUN"
            fg = .accentColor
            bg = Color.accentColor.opacity(0.14)
        } else if let status = plan?.status {
            switch status {
            case .applied:
                text = "Applied"
                fg = .green
                bg = Color.green.opacity(0.14)
            case .partiallyApplied:
                text = "Partially applied"
                fg = .orange
                bg = Color.orange.opacity(0.14)
            case .draft:
                text = "Draft"
                fg = .secondary
                bg = Color.secondary.opacity(0.14)
            case .superseded:
                text = "Superseded"
                fg = .secondary
                bg = Color.secondary.opacity(0.14)
            case .cancelled:
                text = "Cancelled"
                fg = .secondary
                bg = Color.secondary.opacity(0.14)
            }
        } else {
            text = "DRY RUN"
            fg = .accentColor
            bg = Color.accentColor.opacity(0.14)
        }

        return Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(bg))
    }

    private func summaryMetric(label: String, value: String, tint: Color = .secondary) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(tint == .secondary ? Color.primary : tint)
        }
    }

    private func reportBanner(_ message: String) -> some View {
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

    private struct PlanOperationRow: Identifiable {
        let id: String
        let operation: PlanOperation

        init(operation: PlanOperation) {
            if let opID = operation.id {
                self.id = "op-\(opID)"
            } else {
                self.id = "seq-\(operation.sequenceNo)-\(operation.opKind.rawValue)-\(operation.toPath)"
            }
            self.operation = operation
        }
    }

    private var operationRows: [PlanOperationRow] {
        operations.map(PlanOperationRow.init(operation:))
    }

    private var diffTable: some View {
        Table(operationRows) {
            TableColumn("") { row in
                let op = row.operation
                let isBlocked = op.collisionStatus == .collision
                    || op.collisionStatus == .outsideRoot
                    || op.collisionStatus == .excluded
                    || op.executionStatus == .applied
                Toggle(
                    isOn: Binding(
                        get: { op.isSelected && !isBlocked },
                        set: { _ in
                            onToggleOperation(op)
                        }
                    )
                ) {
                    EmptyView()
                }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(isBlocked || isApplying)
            }
            .width(26)

            TableColumn("Action") { row in
                let op = row.operation
                HStack(spacing: 4) {
                    Image(systemName: iconName(for: op.opKind))
                        .foregroundStyle(.secondary)
                    Text(op.opKind.displayLabel)
                        .lineLimit(1)
                }
                .font(.callout)
            }
            .width(min: 100, ideal: 118, max: 145)

            TableColumn("From") { row in
                let op = row.operation
                if let fromPath = op.fromPath, !fromPath.isEmpty {
                    Text(fromPath)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(fromPath)
                } else {
                    Text("—")
                        .foregroundStyle(.secondary)
                }
            }
            .width(min: 150, ideal: 240)

            TableColumn("To") { row in
                let op = row.operation
                Text(op.toPath)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(op.toPath)
            }
            .width(min: 170, ideal: 270)

            TableColumn("Reason") { row in
                let op = row.operation
                Text(op.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(op.reason)
            }
            .width(min: 120, ideal: 180)

            TableColumn("Status") { row in
                statusBadge(for: row.operation)
            }
            .width(min: 88, ideal: 112, max: 145)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
    }

    private var footerBar: some View {
        HStack {
            Text("Dry run makes no changes. Organise never overwrites existing files and never deletes.")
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

    private func iconName(for kind: PlanOperationKind) -> String {
        switch kind {
        case .createDirectory:
            return "folder.badge.plus"
        case .rename:
            return "pencil"
        case .move:
            return "arrow.right"
        case .copy:
            return "doc.on.doc"
        }
    }

    private func statusBadge(for op: PlanOperation) -> some View {
        let label: String
        let fg: Color
        let bg: Color

        if op.executionStatus == .applied {
            label = "Applied"
            fg = .green
            bg = Color.green.opacity(0.14)
        } else if op.executionStatus == .failed {
            label = "Failed"
            fg = .red
            bg = Color.red.opacity(0.14)
        } else if op.executionStatus == .skipped {
            label = "Skipped"
            fg = .secondary
            bg = Color.secondary.opacity(0.14)
        } else {
            switch op.collisionStatus {
            case .none:
                label = "Ready"
                fg = .green
                bg = Color.green.opacity(0.14)
            case .collision:
                label = "Collision"
                fg = .orange
                bg = Color.orange.opacity(0.16)
            case .caseOnlyRename:
                label = "Case-only"
                fg = .accentColor
                bg = Color.accentColor.opacity(0.14)
            case .outsideRoot:
                label = "Outside root"
                fg = .red
                bg = Color.red.opacity(0.14)
            case .excluded:
                label = "Excluded"
                fg = .secondary
                bg = Color.secondary.opacity(0.14)
            }
        }

        let helpText = op.errorMessage ?? op.collisionDetail ?? label

        return Text(label)
            .font(.caption.weight(.medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(bg))
            .lineLimit(1)
            .help(helpText)
    }
}
