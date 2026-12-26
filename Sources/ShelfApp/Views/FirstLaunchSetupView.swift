import AppKit
import SwiftUI

/// Plain single-screen first-launch setup (no carousel).
/// Asks for Movies destination, TV Shows destination, 1+ Source folders,
/// and an optional TMDB API v3 key (saved directly to macOS Keychain), then scans.
struct FirstLaunchSetupView: View {
    let onComplete: (URL, URL, [URL], String?) -> Void

    @State private var moviesFolderURL: URL?
    @State private var tvShowsFolderURL: URL?
    @State private var sourceFolderURLs: [URL] = []
    @State private var tmdbAPIKey: String = ""

    private var canStartScan: Bool {
        moviesFolderURL != nil && tvShowsFolderURL != nil && !sourceFolderURLs.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Set up shelf")
                    .font(.largeTitle.weight(.semibold))
                Text("Choose your destination and source folders to run a read-only scan. Scanning never moves, renames, or deletes files.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            Form {
                Section("Destination folders") {
                    folderPickerRow(
                        label: "Movies folder",
                        url: moviesFolderURL,
                        buttonTitle: moviesFolderURL == nil ? "Choose…" : "Change…"
                    ) {
                        if let url = FolderPicker.chooseDirectory(
                            prompt: "Choose Movies Folder",
                            message: "Select your Movies library destination folder."
                        ) {
                            moviesFolderURL = url
                        }
                    }

                    folderPickerRow(
                        label: "TV Shows folder",
                        url: tvShowsFolderURL,
                        buttonTitle: tvShowsFolderURL == nil ? "Choose…" : "Change…"
                    ) {
                        if let url = FolderPicker.chooseDirectory(
                            prompt: "Choose TV Shows Folder",
                            message: "Select your TV Shows library destination folder."
                        ) {
                            tvShowsFolderURL = url
                        }
                    }
                }

                Section {
                    if sourceFolderURLs.isEmpty {
                        Text("No source folders added.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(sourceFolderURLs, id: \.standardizedFileURL.path) { url in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent)
                                        .font(.body)
                                    Text(url.path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button {
                                    removeSource(url)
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
                        addSources(urls)
                    }
                } header: {
                    Text("Source folders")
                } footer: {
                    Text("A source folder can be the same as a destination folder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    SecureField("TMDB API v3 key (optional)", text: $tmdbAPIKey)
                } header: {
                    Text("Metadata lookup")
                } footer: {
                    Text("Saved directly in macOS Keychain (local.shelf.app.tmdb). You can skip this and add it later in Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Start Scan") {
                    guard let moviesFolderURL, let tvShowsFolderURL, !sourceFolderURLs.isEmpty else {
                        return
                    }
                    let trimmedKey = tmdbAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let keyToSave: String? = trimmedKey.isEmpty ? nil : trimmedKey
                    tmdbAPIKey = ""
                    onComplete(moviesFolderURL, tvShowsFolderURL, sourceFolderURLs, keyToSave)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canStartScan)
            }
        }
        .padding(28)
        .frame(minWidth: 540, idealWidth: 600, minHeight: 520, idealHeight: 560)
    }

    private func folderPickerRow(
        label: String,
        url: URL?,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                if let url {
                    Text(url.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("Not selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(buttonTitle, action: action)
        }
    }

    private func addSources(_ urls: [URL]) {
        var existingPaths = Set(sourceFolderURLs.map { $0.standardizedFileURL.path })
        for url in urls {
            let path = url.standardizedFileURL.path
            if existingPaths.insert(path).inserted {
                sourceFolderURLs.append(url)
            }
        }
    }

    private func removeSource(_ url: URL) {
        let target = url.standardizedFileURL.path
        sourceFolderURLs.removeAll { $0.standardizedFileURL.path == target }
    }
}
