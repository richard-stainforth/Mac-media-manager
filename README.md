# shelf

`shelf` (`Shelf.app`, bundle ID `local.shelf.app`) is a native macOS 14+ media manager built in Swift 6 and SwiftUI. It scans user-chosen folders, parses and classifies video and companion files, matches metadata with TMDB, previews a Plex-compliant library plan, organises files with journaling and Undo, flags byte-identical duplicates, and optionally downloads `poster.jpg`.

## Features

- **Library Setup & Indexing**: Configures Movies destination, TV Shows destination, and one or more Source folders (overlapping folders, including using the same folder for both source and destination, are supported). Persists folder access with macOS security-scoped bookmarks and stores its local SQLite index at `~/Library/Application Support/Shelf/shelf.sqlite`.
- **Taxonomy & Optional `ffprobe`**: Ignores OS/NAS clutter (`.DS_Store`, `Thumbs.db`, `._*`, `@eaDir`, `#recycle`, `.Trash`, and hidden dot-folders). Classifies `movie`, `tv-episode`, `extra`, `sample`, `short-clip`, and `unknown`; binds subtitles (including VobSub `.sub`+`.idx`), artwork, and `.nfo` files; labels archives/disk images as `packed — not renamed`; and leaves music, audiobooks, and photos untouched. Uses `ffprobe` when installed (`PATH`, `/opt/homebrew/bin/ffprobe`, or `/usr/local/bin/ffprobe`) and shows a one-line setup hint if missing. `ffmpeg`/`ffprobe` are never bundled.
- **TMDB Matching & Review Queue**: Auto-accepts only a single high-confidence hit (normalised title match and exact year). Ambiguous hits, missing years, and unconfirmed TV episode lookups wait in **Needs review** with poster thumbnails, title, year, overview, `Accept`, manual `Search TMDB…`, and explicit numeric TMDB ID pinning (pins win over filename parsing across re-scans).
- **Dry-Run Plan, Safe Organiser & Undo**: Builds a Plex-compliant diff plan (`create_directory`, `rename`, `move`, `copy`) with Move/Copy mode switching, collision checks, symlink-resolved destination containment checks, verified cross-volume moves, SQLite journaling, and **Undo Last Apply** (from **Plan** or **Activity**).
- **Duplicate Detection vs Versions**: Uses a cancellable 3-stage streaming SHA-256 funnel (exact byte size → first/last `8 MiB` partial hash, or single full hash for files `<= 16 MiB` → full `1 MiB`-chunk SHA-256) to find byte-identical copies while keeping alternate versions (`1080p`, `2160p`, editions) separate.
- **Opt-In Artwork Download**: Disabled by default. When enabled in **Settings**, downloads `poster.jpg` from `image.tmdb.org` into confirmed title folders without overwriting existing `poster.jpg` files.

## Build and Test

### Core library tests (Linux and macOS)

Requires Swift 6.0+. On Linux, install `libsqlite3-dev` first (`swift-crypto` is pulled automatically on Linux; macOS uses `CryptoKit` and the system `SQLite3`).

```bash
swift test
```

### macOS app (`Shelf.app`, macOS 14.0+ / Xcode)

Open `Shelf.xcodeproj` in Xcode and run the `Shelf` scheme, or build from the command line:

```bash
xcodebuild -project Shelf.xcodeproj -scheme Shelf -destination 'platform=macOS' build
```

On macOS, `swift test` also runs `ShelfAppTests` (bookmark resolution, secret-store contract checks, and navigation/safe-default checks).

> **Note:** `Shelf.app` ships without App Sandbox (`com.apple.security.app-sandbox`) by default so `ffprobe` in `/opt/homebrew/bin/ffprobe` or `/usr/local/bin/ffprobe` can be executed directly via `Process`. See `AppConfig/Shelf.entitlements` and `SPEC.md` §2.

## TMDB API v3 Key Location

Paste your TMDB API v3 key during first-launch setup or anytime in **Settings → TMDB API v3 Key** (`Cmd+,`).

- Stored exclusively in the macOS Keychain (`kSecClassGenericPassword`, service `local.shelf.app.tmdb`, account `tmdb-api-v3-key`).
- Never written to `UserDefaults`, SQLite, logs, or this repository.
- Outbound HTTPS requests are restricted to `api.themoviedb.org` and `image.tmdb.org` only (and only stripped title queries, optional years, and numeric TMDB IDs are sent to TMDB).
- Without a key, scanning, parsing, dry-run planning, and duplicate detection continue to work offline.

## Dry-Run Default Guarantee

- **Dry-run is the default state.** Scanning never auto-applies a plan and never modifies, moves, renames, copies, or deletes any file.
- Applying changes always requires clicking **Apply Selected** or **Apply All** in the **Plan** view.
- Organise refuses to write outside configured destination roots (using symlink-resolved containment checks), refuses to overwrite existing files, verifies `destSize == sourceSize` before removing a cross-volume Move source, and never deletes files.
- **Undo Last Apply** reverses renames/moves in reverse order (removing created folders only if empty) and skips modified or occupied paths. Undo **never** deletes copied files or downloaded `poster.jpg` files — they remain on disk and are logged as skipped.

## Deletion Policy (Duplicates View via macOS Trash Only)

- Organise never deletes files and never empties Trash.
- Deletion exists **exclusively** in the **Duplicates** view for byte-identical copies (never in the Inspector, Inventory table, Review queue, or Plan view, and never for alternate versions such as `1080p` vs `2160p`).
- Moving non-keepers to macOS Trash calls `NSWorkspace.shared.recycle(_:completionHandler:)` (never `rm` or `removeItem`), keeps at least one copy in every duplicate group, displays every exact affected file path, and requires typing the exact integer file count before enabling the destructive **Move to Trash** button.
