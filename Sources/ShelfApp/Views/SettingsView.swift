import ShelfCore
import SwiftUI

/// Settings window (`Cmd+,`): folders, TMDB API v3 key (Keychain only),
/// scanning options, organiser defaults, poster opt-in, and read-only `ffprobe` status.
struct SettingsView: View {
    @Bindable var viewModel: AppViewModel
    @State private var minimumSizeMiB: Int = Int(AppSettings.defaultMinimumFeatureSizeBytes / 1_048_576)
    @State private var tmdbAPIKeyDraft: String = ""

    var body: some View {
        Form {
            Section {
                destinationRow(
                    title: "Movies destination",
                    root: viewModel.moviesRoot,
                    role: .moviesDestination
                )
                destinationRow(
                    title: "TV Shows destination",
                    root: viewModel.tvShowsRoot,
                    role: .tvShowsDestination
                )
            } header: {
                Text("Library destinations")
            }

            Section {
                if viewModel.sourceRoots.isEmpty {
                    Text("No source folders configured.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.sourceRoots, id: \.path) { root in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(root.displayName)
                                Text(root.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button {
                                Task {
                                    await viewModel.removeRoot(root)
                                }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove source folder")
                        }
                    }
                }

                Button("Add Source Folder…") {
                    let urls = FolderPicker.chooseDirectories(
                        prompt: "Add Source Folder",
                        message: "Select one or more folders to scan."
                    )
                    guard !urls.isEmpty else { return }
                    Task {
                        await viewModel.addSourceFolders(urls)
                    }
                }
            } header: {
                Text("Source folders")
            } footer: {
                Text("A source folder can be the same as a destination folder. Scanning is read-only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Text("Status")
                    Spacer()
                    if viewModel.hasTMDBKey {
                        Label("Saved in Keychain", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text("Not set")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    SecureField("Paste TMDB API v3 key", text: $tmdbAPIKeyDraft)
                    Button("Save Key") {
                        let keyToSave = tmdbAPIKeyDraft
                        tmdbAPIKeyDraft = ""
                        viewModel.saveTMDBAPIKey(keyToSave)
                    }
                    .disabled(tmdbAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if viewModel.hasTMDBKey {
                    Button("Clear Key", role: .destructive) {
                        tmdbAPIKeyDraft = ""
                        viewModel.clearTMDBAPIKey()
                    }
                }
            } header: {
                Text("TMDB API v3 Key")
            } footer: {
                Text("Stored exclusively in macOS Keychain (\(SecretStoreAccount.serviceName) / \(SecretStoreAccount.tmdbAPIv3Key.rawValue)). Never written to UserDefaults, SQLite, or logs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Stepper(value: $minimumSizeMiB, in: 1...10_240, step: 5) {
                    HStack {
                        Text("Minimum feature size")
                        Spacer()
                        Text("\(minimumSizeMiB) MiB")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: minimumSizeMiB) { _, newValue in
                    Task {
                        await viewModel.updateMinimumFeatureSizeMiB(newValue)
                    }
                }

                HStack(alignment: .firstTextBaseline) {
                    Text("ffprobe")
                    Spacer()
                    if viewModel.ffprobeAvailable {
                        Text(viewModel.ffprobePath ?? "Available")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Not found")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if !viewModel.ffprobeAvailable, let hint = viewModel.ffprobeHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Scanning")
            } footer: {
                Text("Untitled clips smaller than the minimum feature size are flagged as short-clip. Files with a valid year or episode token are not downgraded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(
                    "Write {tmdb-id} in folder and file names",
                    isOn: Binding(
                        get: { viewModel.settings.writeTMDBID },
                        set: { newValue in
                            Task {
                                await viewModel.updateWriteTMDBID(newValue)
                            }
                        }
                    )
                )

                Picker(
                    "Default apply mode",
                    selection: Binding(
                        get: { ApplyMode(rawValue: viewModel.settings.defaultApplyMode) ?? .move },
                        set: { newMode in
                            Task {
                                await viewModel.updateDefaultApplyMode(newMode)
                            }
                        }
                    )
                ) {
                    ForEach(ApplyMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Toggle(
                    "Download poster.jpg into title folders",
                    isOn: Binding(
                        get: { viewModel.settings.downloadPosters },
                        set: { newValue in
                            Task {
                                await viewModel.updateDownloadPosters(newValue)
                            }
                        }
                    )
                )
            } header: {
                Text("Organising")
            } footer: {
                Text("Plans default to dry-run and never overwrite existing files. Posters are off by default and download only from image.tmdb.org for confirmed matches without overwriting existing poster.jpg files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 600)
        .onAppear {
            minimumSizeMiB = viewModel.minimumFeatureSizeMiB
            viewModel.refreshTMDBKeyStatus()
        }
    }

    private func destinationRow(title: String, root: LibraryRoot?, role: LibraryRootRole) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let root {
                    Text(root.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("Not configured")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(root == nil ? "Choose…" : "Change…") {
                if let url = FolderPicker.chooseDirectory(
                    prompt: "Choose \(title)",
                    message: "Select the \(title) folder."
                ) {
                    Task {
                        await viewModel.setDestinationFolder(role: role, url: url)
                    }
                }
            }
        }
    }
}
