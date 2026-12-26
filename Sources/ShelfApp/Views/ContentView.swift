import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.openSettings) private var openSettings
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        Group {
            if viewModel.isLoading {
                ProgressView("Loading shelf…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !viewModel.hasConfiguredFolders && viewModel.items.isEmpty {
                FirstLaunchSetupView { moviesURL, tvShowsURL, sourceURLs, tmdbAPIKey in
                    Task {
                        await viewModel.completeFirstLaunchSetup(
                            moviesURL: moviesURL,
                            tvShowsURL: tvShowsURL,
                            sourceURLs: sourceURLs,
                            tmdbAPIKey: tmdbAPIKey
                        )
                    }
                }
            } else {
                mainSplitView
            }
        }
        .alert(
            "Error",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .sheet(item: $viewModel.manualMatchItem) { item in
            ManualMatchSheet(
                item: item,
                hasAPIKey: viewModel.hasTMDBKey,
                onSearch: { query, year, mediaType in
                    try await viewModel.manualSearch(query: query, year: year, mediaType: mediaType)
                },
                onAccept: { candidate in
                    await viewModel.acceptCandidate(for: item, candidate: candidate)
                },
                onPinID: { mediaType, tmdbID, seasonOverride, episodeRangeOverride in
                    await viewModel.pinTMDBID(
                        for: item,
                        mediaType: mediaType,
                        tmdbID: tmdbID,
                        seasonOverride: seasonOverride,
                        episodeRangeOverride: episodeRangeOverride
                    )
                },
                onOpenSettings: {
                    openSettings()
                }
            )
        }
        .sheet(item: $viewModel.trashSheetContext) { context in
            TrashConfirmationSheet(
                itemsToTrash: context.itemsToTrash,
                affectedGroups: context.affectedGroups,
                isTrashing: viewModel.isTrashing,
                errorMessage: viewModel.trashErrorMessage,
                onConfirm: { typedCount in
                    await viewModel.confirmTrash(typedConfirmationCount: typedCount)
                }
            )
        }
        .task(id: viewModel.selectedItemPath) {
            await viewModel.loadInspectorMatchesForSelectedItem()
        }
    }

    private var mainSplitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(
                selection: $viewModel.selectedSection,
                counts: viewModel.sectionCounts
            )
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 260)
        } content: {
            contentColumn
                .navigationTitle(viewModel.selectedSection.title)
                .navigationSplitViewColumnWidth(min: 480, ideal: 680)
        } detail: {
            inspectorColumn
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
        }
        .searchable(
            text: $viewModel.searchText,
            placement: .toolbar,
            prompt: searchPrompt
        )
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if viewModel.isScanning {
                    Button {
                        viewModel.cancelScan()
                    } label: {
                        Label("Stop Scan", systemImage: "stop.fill")
                    }
                } else {
                    Button {
                        viewModel.startScan()
                    } label: {
                        Label("Scan", systemImage: "arrow.clockwise")
                    }
                    .disabled(!viewModel.hasConfiguredFolders)
                }
            }

            if viewModel.isScanning {
                ToolbarItem(placement: .status) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Scanning…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var searchPrompt: String {
        switch viewModel.selectedSection {
        case .activity:
            return "Filter activity"
        case .plan:
            return "Filter plan"
        case .duplicates:
            return "Filter duplicates"
        default:
            return "Filter files"
        }
    }

    @ViewBuilder
    private var contentColumn: some View {
        switch viewModel.selectedSection {
        case .needsReview:
            ReviewQueueView(
                items: viewModel.filteredItems,
                candidatesByItemID: viewModel.candidatesByItemID,
                selectedItemPath: $viewModel.selectedItemPath,
                hasTMDBKey: viewModel.hasTMDBKey,
                isMatching: viewModel.isMatchingTMDB,
                matchStatusMessage: viewModel.tmdbStatusMessage,
                ffprobeAvailable: viewModel.ffprobeAvailable,
                ffprobeHint: viewModel.ffprobeHint,
                onMatchNeedsReview: {
                    viewModel.startMatchingNeedsReview()
                },
                onCancelMatch: {
                    viewModel.cancelMatching()
                },
                onAcceptCandidate: { item, candidate in
                    Task {
                        _ = await viewModel.acceptCandidate(for: item, candidate: candidate)
                    }
                },
                onSearchTMDB: { item in
                    viewModel.presentManualMatch(for: item)
                },
                onOpenSettings: {
                    openSettings()
                },
                onScanNow: {
                    viewModel.startScan()
                }
            )

        case .plan:
            PlanDiffView(
                plan: viewModel.filteredPlan,
                selectedMode: viewModel.planMode,
                isDryRun: viewModel.isDryRun,
                isBuilding: viewModel.isBuildingPlan,
                isApplying: viewModel.isApplyingPlan,
                canUndo: viewModel.canUndo,
                lastReportSummary: viewModel.lastPlanReportSummary,
                hasConfiguredFolders: viewModel.hasConfiguredFolders,
                onModeChange: { mode in
                    Task {
                        await viewModel.setPlanMode(mode)
                    }
                },
                onToggleOperation: { op in
                    Task {
                        await viewModel.togglePlanOperation(op)
                    }
                },
                onSetAllSelection: { selected in
                    Task {
                        await viewModel.setAllPlanOperationsSelected(selected)
                    }
                },
                onBuildDryRun: {
                    Task {
                        await viewModel.buildDryRunPlan()
                    }
                },
                onApplySelected: {
                    Task {
                        await viewModel.applySelectedPlanOperations()
                    }
                },
                onApplyAll: {
                    Task {
                        await viewModel.applyAllPlanOperations()
                    }
                },
                onUndoLastApply: {
                    Task {
                        await viewModel.undoLastApply()
                    }
                },
                onOpenSettings: {
                    openSettings()
                }
            )

        case .duplicates:
            DuplicatesView(
                groups: viewModel.filteredDuplicateGroups,
                isScanning: viewModel.isHashingDuplicates,
                progress: viewModel.hashProgress,
                isTrashing: viewModel.isTrashing,
                lastStatusMessage: viewModel.duplicateStatusMessage,
                hasVideoItems: viewModel.hasVideoItems,
                selectedItemPath: $viewModel.selectedItemPath,
                onScanDuplicates: {
                    viewModel.startDuplicateScan()
                },
                onCancelScan: {
                    viewModel.cancelDuplicateScan()
                },
                onSetKeeper: { groupID, mediaItemID in
                    Task {
                        await viewModel.setKeeper(groupID: groupID, mediaItemID: mediaItemID)
                    }
                },
                onRequestTrashGroup: { group in
                    viewModel.requestTrashForGroup(group)
                },
                onRequestTrashAllNonKeepers: {
                    viewModel.requestTrashForAllNonKeepers()
                },
                onScanLibrary: {
                    viewModel.startScan()
                }
            )

        case .activity:
            ActivityView(
                entries: viewModel.filteredActivityEntries,
                selectedRowID: $viewModel.selectedActivityID,
                canUndo: viewModel.canUndo,
                isUndoing: viewModel.isApplyingPlan,
                onUndoLastApply: {
                    Task {
                        await viewModel.undoLastApply()
                    }
                },
                onScanNow: {
                    viewModel.startScan()
                }
            )

        case .sources, .movies, .tvShows:
            let empty = emptyStateCopy(for: viewModel.selectedSection)
            InventoryTableView(
                items: viewModel.filteredItems,
                selectedItemPath: $viewModel.selectedItemPath,
                ffprobeAvailable: viewModel.ffprobeAvailable,
                ffprobeHint: viewModel.ffprobeHint,
                emptyTitle: empty.title,
                emptyMessage: empty.message,
                emptyActionTitle: empty.actionTitle,
                emptyAction: empty.action
            )
        }
    }

    @ViewBuilder
    private var inspectorColumn: some View {
        if viewModel.selectedSection == .activity {
            if let entry = viewModel.selectedActivityEntry {
                ActivityInspectorView(entry: entry)
            } else {
                EmptyStateView(
                    systemImage: "clock",
                    title: "No entry selected.",
                    message: "Select an activity entry to view its details."
                )
            }
        } else if let item = viewModel.selectedItem {
            InspectorView(
                item: item,
                companions: viewModel.selectedItemCompanions,
                itemMatches: viewModel.selectedItemMatches,
                pinnedMatch: viewModel.selectedItemPinnedMatch,
                onSearchOrPinTMDB: {
                    viewModel.presentManualMatch(for: item)
                }
            )
        } else if viewModel.selectedSection == .plan {
            EmptyStateView(
                systemImage: "list.bullet.rectangle",
                title: viewModel.isDryRun ? "Dry-run plan ready." : "Plan overview.",
                message: "Plans default to dry-run. Applying changes is always explicit, never overwrites existing files, and never deletes."
            )
        } else if viewModel.selectedSection == .duplicates {
            EmptyStateView(
                systemImage: "square.on.square",
                title: "No copy selected.",
                message: "Select a duplicate copy to inspect its hash and metadata, or choose a keeper and move others to Trash."
            )
        } else {
            EmptyStateView(
                systemImage: "sidebar.right",
                title: "No file selected.",
                message: "Select a file from the list to inspect its paths and metadata."
            )
        }
    }

    private func emptyStateCopy(
        for section: SidebarSection
    ) -> (title: String, message: String, actionTitle: String?, action: (() -> Void)?) {
        if !viewModel.hasConfiguredFolders {
            return (
                title: "No folders configured.",
                message: "Add your Movies, TV Shows, and source folders to begin.",
                actionTitle: "Choose Folders",
                action: { openSettings() }
            )
        }

        if viewModel.isScanning {
            return (
                title: "Scanning folders…",
                message: "Read-only scan in progress.",
                actionTitle: nil,
                action: nil
            )
        }

        if !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (
                title: "No matching items.",
                message: "No items match the current filter.",
                actionTitle: "Clear Filter",
                action: { viewModel.searchText = "" }
            )
        }

        switch section {
        case .sources:
            return (
                title: "No files found.",
                message: "Run a read-only scan to index your source folders.",
                actionTitle: "Scan Now",
                action: { viewModel.startScan() }
            )
        case .movies:
            return (
                title: "No movies found.",
                message: "Movies and extras found in your folders appear here.",
                actionTitle: "Scan Now",
                action: { viewModel.startScan() }
            )
        case .tvShows:
            return (
                title: "No TV episodes found.",
                message: "TV episodes found in your folders appear here.",
                actionTitle: "Scan Now",
                action: { viewModel.startScan() }
            )
        case .needsReview:
            return (
                title: "Nothing needs review.",
                message: "Ambiguous items and files missing required metadata appear here.",
                actionTitle: nil,
                action: nil
            )
        case .plan:
            return (
                title: "No plan built yet.",
                message: "Build a dry-run plan to inspect proposed operations.",
                actionTitle: "Dry Run",
                action: {
                    Task {
                        await viewModel.buildDryRunPlan()
                    }
                }
            )
        case .duplicates:
            return (
                title: "No duplicate copies found.",
                message: "Run a streaming SHA-256 check to find byte-identical video files.",
                actionTitle: "Scan for Duplicates",
                action: { viewModel.startDuplicateScan() }
            )
        case .activity:
            return (
                title: "No activity yet.",
                message: "Scan your folders to record inventory and probe results.",
                actionTitle: "Scan Now",
                action: { viewModel.startScan() }
            )
        }
    }
}
