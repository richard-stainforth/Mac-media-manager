# shelf — Implementation Plan (`PLAN.md`)

Implementation blueprint for **shelf** (`Shelf.app`, bundle ID `local.shelf.app`), a native macOS 14+ Plex media manager written in Swift 6 and SwiftUI. Every contract, rule, schema table, and acceptance bar in this document cross-references [`SPEC.md`](SPEC.md).

---

## 1. Workflow & Safety Guardrails

Development follows three strict beats to protect user media and prevent unreviewed destructive changes.

### Three-Beat Execution Model

1. **Beat 1 — Specification & Plan (Current Step):**
   - Produce `SPEC.md` and `PLAN.md`.
   - **Stop for explicit approval** before writing any Swift source files, `Package.swift`, or Xcode project files.
2. **Beat 2 — Phased Build & Verification (Phases 1 → 5):**
   - Build one phase at a time in strict order (Phase 1 → Phase 2 → Phase 3 → Phase 4 → Phase 5).
   - At the end of each phase: run tests, fix every failure, verify UI visibility matches the phase boundary (zero placeholder or disabled buttons for future phases), summarise what works, and **stop** before starting the next phase.
   - **Hard approval gate before Phase 3:** Phases 1 and 2 are strictly read-only toward user media folders. Phase 3 introduces the first file-mutating organiser code (`PlanApplier`, `OperationJournal`, `UndoService`) and requires explicit approval before implementation begins.
3. **Beat 3 — Temp-Directory-Only Safety Rule:**
   - Never run organise, rename, move, copy, poster download, or Trash/delete operations against a real media library during development or testing.
   - All automated tests and manual dry-run/apply checks execute exclusively inside isolated temporary directories (`FileManager.default.temporaryDirectory`) backed by synthetic fixtures and torn down after each test.

### Environment & Cross-Platform Build Strategy

- **Current development host:** headless Linux VM. In Phase 1, the Swift 6 toolchain and `libsqlite3-dev` will be verified or installed so `swift test` compiles and runs `ShelfCoreTests` deterministically on Linux.
- **Target product host:** macOS 14.0+ (Sonoma), built with Xcode / `xcodebuild` via `Shelf.xcodeproj` to produce signed `Shelf.app`.
- **Platform isolation rule:** `ShelfCore` must remain completely free of `AppKit`, `SwiftUI`, and `Security` imports. Any macOS-only APIs live behind `#if os(macOS)` guards (or inside `ShelfApp` adapters conforming to protocols in `Sources/ShelfCore/Platform/`).
- **Linux vs macOS library notes:**
  - SQLite: define a SwiftPM `.systemLibrary` target **`CSQLite`** (`Sources/CSQLite/module.modulemap`, `Sources/CSQLite/shim.h`, `pkgConfig: "sqlite3"`, `providers: [.apt(["libsqlite3-dev"])]`). Wrap C `sqlite3` behind `SQLiteConnection` using `#if canImport(SQLite3) import SQLite3 #else import CSQLite #endif` (macOS system SDK vs Linux `libsqlite3-dev`).
  - SHA-256: wire `.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))` in `Package.swift` and use `#if canImport(CryptoKit) import CryptoKit #else import Crypto #endif` in `StreamingSHA256` so digests are identical across macOS and Linux.
  - Networking: guard `URLSession` in `RestrictedHTTPClient.swift` with `#if canImport(FoundationNetworking) import FoundationNetworking #endif` on Linux, validate redirects via a `Sendable` `URLSessionTaskDelegate`, and redact `NSURLErrorFailingURLStringErrorKey` (plus any raw query strings) in errors/logs.
  - Filesystem identity: use `stat()`/`lstat()` (`st_dev`, `st_ino` via `Glibc` on Linux / `Darwin` on macOS) in `LocalFileSystem` and `LocalVolumeProvider` (supplementing or paired with `volumeIdentifierKey` / `fileResourceIdentifierKey` on macOS), because Foundation resource keys are not reliably populated on `swift-corelibs-foundation`.
  - Platform services (`BookmarkPersisting`, `SecretStoring`, `FileTrashing`): pure protocols in `ShelfCore`; macOS implementations (`MacBookmarkStore`, `MacKeychainStore`, `MacTrashService`) live strictly in `ShelfApp` under `#if os(macOS)`.
- **Consequence:** Every phase gate validates `ShelfCore` + `ShelfCoreTests` via `swift test` on Linux (and macOS when available), while `ShelfApp` + `ShelfAppTests` are conditionally compiled in `Package.swift` and built/tested via `xcodebuild` / `swift test` on macOS 14+.

---

## 2. Project & Module Architecture

### Swift Package (`Package.swift`)

- Tools version: Swift `6.0` / `6.1` with Swift 6 language mode and strict concurrency checking (`Sendable` everywhere across actor/task boundaries).
- Platforms: `[.macOS(.v14)]` (Linux builds ignore the Apple `platforms` constraint).
- Dependencies: `swift-crypto` (linked conditionally on Linux only via `.when(platforms: [.linux])`; macOS uses native `CryptoKit`). SQLite uses the system `sqlite3` library via the `CSQLite` `.systemLibrary` target (no heavy ORM).
- Targets:
  - **`CSQLite` (`.systemLibrary`):** exposes system `sqlite3` on Linux (`pkgConfig: "sqlite3"`, `providers: [.apt(["libsqlite3-dev"])]`) via `Sources/CSQLite/module.modulemap` and `Sources/CSQLite/shim.h`.
  - **`ShelfCore` (library):** domain models, SQLite connection & schema migrations (`SPEC.md` §9), file scanner & ignore rules (§3), `ffprobe` locator/service (§2), release parser & classifier (§4), filename sanitiser & Plex path builder (§5), TMDB client + strict allowlist HTTP client + SQLite cache + rate limiter + matcher + pinning store (§2, §6), plan builder, safe applier with injectable `VolumeProvider` & `FileSystemProtocol` hooks (§8), operation journal & undo engine (§8), streaming 3-stage SHA-256 duplicate detector (§7), optional poster downloader (§6), and platform service protocols (`BookmarkPersisting`, `SecretStoring`, `FileTrashing`).
  - **`ShelfCoreTests` (test target, Swift Testing `import Testing`):** unit and isolated temp-directory integration suites spanning Phases 1–5.
  - **Conditionally declared in `Package.swift` inside `#if os(macOS)`** (so Linux never attempts to link an executable with no `@main`):
    - **`ShelfApp` (executable target):** native SwiftUI macOS app (`@main ShelfApp`), `MacBookmarkStore` (`withSecurityScope`), `MacKeychainStore` (`Security`), `MacTrashService` (`NSWorkspace.shared.recycle(_:completionHandler:)`), `AppViewModel` (`@Observable @MainActor`), 3-column `NavigationSplitView`, sortable `Table` views, `InspectorView`, `FirstLaunchSetupView`, `ReviewQueueView`, `ManualMatchSheet`, `PlanDiffView`, `DuplicatesView`, `TrashConfirmationSheet`, `ActivityView`, `SettingsView`, and `EmptyStateView` (§10).
    - **`ShelfAppTests` (test target, Swift Testing `import Testing`):** macOS adapter and UI-state tests (bookmark resolution, Keychain mock/round-trip, view-model phase gating).

### Native macOS App Bundle (`Shelf.xcodeproj` & `AppConfig/`)

- `Shelf.xcodeproj/project.pbxproj`: native Xcode project that references this repo as a local SwiftPM package depending on `ShelfCore`, and builds the `Shelf.app` (`local.shelf.app`) bundle directly from the `Sources/ShelfApp/` source tree (single ownership of `@main ShelfApp` — SwiftPM's `#if os(macOS)` `ShelfApp` target is for CLI `swift build` / `ShelfAppTests` only and is **not** linked into the Xcode app target, avoiding duplicate `@main` compilation).
- `AppConfig/Info.plist`: sets `LSMinimumSystemVersion = 14.0`, bundle identifier `local.shelf.app`, display name `shelf`, copyright, and document metadata.
- `AppConfig/Shelf.entitlements` (non-sandboxed local / Developer ID utility by default so `ffprobe` executes cleanly — see `SPEC.md` §2):
  - **No `com.apple.security.app-sandbox` by default:** macOS App Sandbox blocks launching arbitrary `/opt/homebrew/bin/ffprobe` or `/usr/local/bin/ffprobe` binaries via `Process`. Shipping without App Sandbox lets `FFprobeService` run Homebrew/system `ffprobe` directly while **shelf** still enforces security-scoped bookmark persistence, Keychain-only secret storage, and `RestrictedHTTPClient`'s outbound allowlist.
  - `com.apple.security.files.user-selected.read-write` (`true`)
  - `com.apple.security.files.bookmarks.app-scope` (`true`)
  - `com.apple.security.network.client` (`true`) — paired with `RestrictedHTTPClient` enforcing `api.themoviedb.org` and `image.tmdb.org` only (`SPEC.md` §2).
  - *Sandboxed opt-in fallback:* if a build enables `com.apple.security.app-sandbox`, `ffprobe` requires either the user selecting the `ffprobe` executable via open panel (persisted as a security-scoped bookmark) or falling back gracefully to extension/size/filename scanning with the one-line setup hint.

### Documentation (`README.md`)

Covers four mandatory topics verified at Phase 5 (`SPEC.md` §11):
1. Build and test instructions (`xcodebuild` / Xcode for `Shelf.app` on macOS 14+; `swift test` for `ShelfCoreTests` and macOS `ShelfAppTests`).
2. Where the TMDB API v3 key goes (**Settings → TMDB API Key**, stored exclusively in macOS Keychain under service `local.shelf.app.tmdb`, account `tmdb-api-v3-key`).
3. Dry-run default guarantee (first view after scan is a read-only plan; organising never auto-applies, never deletes, and never overwrites).
4. Deletion policy (only from the **Duplicates** view, via macOS Trash using `NSWorkspace.shared.recycle(_:completionHandler:)` with typed count confirmation; never `rm` or unverified `removeItem`).

### Module Dependency Diagram

```mermaid
flowchart TD
    XcodeApp["Shelf.app (Shelf.xcodeproj -> Sources/ShelfApp)"]
    ShelfApp["ShelfApp (Package.swift #if os(macOS))"]
    Adapters["Mac Adapters (Bookmark / Keychain / Trash)"]
    ShelfCore["ShelfCore (Pure Swift 6 / Sendable)"]
    CSQLite["CSQLite (.systemLibrary / Linux sqlite3)"]
    ShelfCoreTests["ShelfCoreTests (Swift Testing + TempSandbox)"]
    ShelfAppTests["ShelfAppTests (Swift Testing / #if os(macOS))"]

    subgraph CoreDeps["ShelfCore System & Package Dependencies"]
        SQLite["SQLite3 (macOS SDK / Linux CSQLite)"]
        Foundation["Foundation / POSIX stat + lstat"]
        Crypto["CryptoKit (macOS) / swift-crypto (Linux)"]
        Proc["Process (ffprobe, no shell)"]
        Net["URLSession / FoundationNetworking (TMDB Allowlist)"]
    end

    XcodeApp --> ShelfCore
    ShelfApp --> Adapters
    ShelfApp --> ShelfCore
    Adapters --> ShelfCore
    ShelfCoreTests --> ShelfCore
    ShelfAppTests --> ShelfApp
    ShelfAppTests --> ShelfCore

    ShelfCore --> SQLite
    SQLite --> CSQLite
    ShelfCore --> Foundation
    ShelfCore --> Crypto
    ShelfCore --> Proc
    ShelfCore --> Net
```

---

## 3. Complete File-by-File Map Across Modules

Every file planned for Phases 1–5 is listed below with its single responsibility and primary `SPEC.md` cross-reference.

### Root & App Configuration

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Package.swift` | Swift 6.0/6.1 manifest declaring `CSQLite`, `ShelfCore`, `ShelfCoreTests`, Linux-conditional `swift-crypto`, and `#if os(macOS)` `ShelfApp`/`ShelfAppTests`. | §2 |
| `README.md` | Build/test instructions, TMDB Keychain setup, dry-run guarantee, and Trash-only deletion policy. | §11 |
| `AppConfig/Info.plist` | macOS bundle metadata (`local.shelf.app`, `LSMinimumSystemVersion = 14.0`). | §1, §2 |
| `AppConfig/Shelf.entitlements` | User-selected read-write, app-scope bookmarks, and network client entitlements (no App Sandbox by default so `ffprobe` runs cleanly). | §2 |
| `Shelf.xcodeproj/project.pbxproj` | Native Xcode project referencing local `ShelfCore` package and building `Shelf.app` from `Sources/ShelfApp/` (no duplicate `@main`). | §2 |

### `Sources/CSQLite/` (Linux `.systemLibrary` target)

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/CSQLite/module.modulemap` | SwiftPM system module map exposing system `sqlite3` headers/library to `ShelfCore` on Linux. | §2, §9 |
| `Sources/CSQLite/shim.h` | C shim header `#include <sqlite3.h>` consumed by `module.modulemap`. | §2, §9 |

### `Sources/ShelfCore/Models/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Models/LibraryRoot.swift` | `LibraryRoot`, `LibraryRootRole` (`source` ↔ `'source'`, `moviesDestination` ↔ `'movies_destination'`, `tvShowsDestination` ↔ `'tv_destination'`), bookmark data & staleness state. | §2, §9 |
| `Sources/ShelfCore/Models/MediaItem.swift` | Scanned inventory record including path, size, mtime, `ffprobe` metadata (`resolution_tier`), `parsed_resolution`, classification, `review_status` (`'pending'`/`'ready'`/`needs-review` ↔ `'needs_review'`/`'confirmed'`/`'flagged'`/`'ignored'`), and proposed path. | §3, §4, §9 |
| `Sources/ShelfCore/Models/CompanionFile.swift` | Subtitle (with ISO language code / forced/SDH tag / VobSub pairing), artwork (`poster.jpg`/`fanart.jpg`/`folder.jpg`), and `.nfo` records bound to a parent video. | §3, §5, §9 |
| `Sources/ShelfCore/Models/MediaClassification.swift` | `MediaClassification` (`movie`, `tv-episode`, `extra`, `sample`, `short-clip`, `unknown`), `ExtraType`, `FileCategory` (video/subtitle/artwork/nfo/packed/music/audiobook/photo/other), and review flags. | §3, §4 |
| `Sources/ShelfCore/Models/ParsedReleaseMetadata.swift` | `displayTitle`, `year`, `season`, `episodeRange` (`episode_number`..`episode_end`), `absoluteEpisode`, `airDate`, `partIndex`, `edition`, `tmdbIDHint`, `parsedResolution` (`parsed_resolution`), source/codec/HDR/audio/release-group tokens, and ambiguity reasons. | §4 |
| `Sources/ShelfCore/Models/TMDBModels.swift` | Codable TMDB API DTOs (movie/TV search results, episode details, poster URLs), `MatchCandidate`, `MatchDecision`, and `PinnedMatch` (incl. `episode_end`). | §6, §9 |
| `Sources/ShelfCore/Models/PlanModels.swift` | `OrganisePlan`, `PlanMode` (`dryRun`, `move`, `copy`), `PlanOperationKind` (`createDirectory` ↔ `'create_directory'`, `rename`, `move`, `copy`), `PlanOperation`, collision metadata, and apply report. | §8, §9 |
| `Sources/ShelfCore/Models/JournalModels.swift` | `JournalBatch` (incl. mode `'poster_download'`), `JournalEntry` (`op_kind`: `'create_directory'`, `'rename'`, `'move'`, `'copy'`, `'poster_download'`; `undo_status` incl. `'skipped_copy'`, `'skipped_download'`), and `UndoReport`. | §8, §9 |
| `Sources/ShelfCore/Models/DuplicateModels.swift` | `DuplicateGroup` (updating/pruning `member_count` post-trash), `DuplicateMember`, hash stage progress (`size`, `fastHash`, `fullHash`), `HashProgress`, and `TrashRequest`/`TrashResult`. | §7, §9 |
| `Sources/ShelfCore/Models/AppSettings.swift` | Non-secret settings: `minimumFeatureSizeBytes` (default `52_428_800` / 50 MiB), `writeTMDBID` (`true`), `downloadPosters` (`false`), `defaultApplyMode` (`move`). | §2, §9 |
| `Sources/ShelfCore/Models/ActivityEntry.swift` | Structured activity log entry for scans, TMDB lookups, plans, applies, undos (incl. skipped copies/downloads), duplicate scans, Trash actions, and poster downloads. | §9, §10 |

### `Sources/ShelfCore/Database/` (All 14 SQLite tables explicitly owned)

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Database/SQLiteConnection.swift` | Thread-safe `actor` wrapping C `sqlite3` (`#if canImport(SQLite3)` / `#else import CSQLite #endif`; `WAL`, `foreign_keys = ON`, parameterized queries, transactions). | §2, §9 |
| `Sources/ShelfCore/Database/SchemaMigrations.swift` | Versioned DDL migrations creating and indexing all 14 tables from `SPEC.md` §9 (incl. `library_roots` `UNIQUE (role, path)`, `media_items.review_status` with `'pending'`, `media_items.parsed_resolution`, `episode_end`, and `journal_entries` `'poster_download'`/`'skipped_download'`). | §9 |
| `Sources/ShelfCore/Database/LibraryRootRepository.swift` | Owns **`library_roots`**: CRUD, stale bookmark BLOB refresh, and overlapping-root (`source == destination`) lookup precedence. | §2, §9 |
| `Sources/ShelfCore/Database/MediaInventoryRepository.swift` | Owns **`media_items`**, **`companion_files`**, and **`item_matches`** (incl. `parsed_resolution` and `episode_end`): upsert, canonical-path dedupe across overlapping roots, query, filter, sort. | §3, §9 |
| `Sources/ShelfCore/Database/PlanRepository.swift` | Owns **`plans`** and **`plan_operations`**: persists dry-run/saved plans, operation rows, collision states, and apply statuses. | §8, §9 |
| `Sources/ShelfCore/Database/DuplicateRepository.swift` | Owns **`duplicate_groups`** and **`duplicate_members`**: persists hash-confirmed groups, keeper selections, and recomputes/prunes `member_count` post-trash. | §7, §9 |
| `Sources/ShelfCore/Database/SettingsRepository.swift` | Owns **`settings`**: typed key-value persistence for non-secret preferences (rejects secret keys). | §2, §9 |
| `Sources/ShelfCore/Database/ActivityRepository.swift` | Owns **`activity_log`**: append and paginated fetch. | §9, §10 |

*(Remaining 4 tables owned by feature stores below: `tmdb_cache` → `TMDBCache.swift`, `pinned_matches` → `PinnedMatchStore.swift`, `journal_batches` & `journal_entries` → `OperationJournal.swift`.)*

### `Sources/ShelfCore/Scanning/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Scanning/IgnoreRules.swift` | Exact filename ignores (`.DS_Store`, `Thumbs.db`, `._*`) and pruned directory rules (`@eaDir`, `#recycle`, `.Trash`, `.Trashes`, `.Spotlight-V100`, `.fseventsd`, `.TemporaryItems`, `.DocumentRevisions-V100`, leading `.`). | §3 |
| `Sources/ShelfCore/Scanning/FileTaxonomy.swift` | Case-insensitive extension classification for video, subtitles, artwork/NFO, packed archives (`"packed — not renamed"`), music, audiobooks, photos, and other. | §3 |
| `Sources/ShelfCore/Scanning/FileScanner.swift` | Recursive directory traversal with pruning, symlink-loop safety, canonical-path dedupe for overlapping roots, companion/VobSub pairing, parent extra folder detection, and cancellation support. | §3, §4 |
| `Sources/ShelfCore/Scanning/FFprobeLocator.swift` | Resolves `ffprobe` via `PATH`, `/opt/homebrew/bin/ffprobe`, then `/usr/local/bin/ffprobe`; returns missing-tool setup hint text when absent. | §2 |
| `Sources/ShelfCore/Scanning/FFprobeService.swift` | Runs `ffprobe -v quiet -print_format json -show_format -show_streams <file>` via `Process` (no shell, 10s timeout) and parses duration, width/height → resolution tier, video codec, and primary audio codec. | §2 |

### `Sources/ShelfCore/Parsing/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Parsing/ReleaseTokenRules.swift` | Compiled regexes and vocabularies for years, resolutions, sources, codecs, HDR/audio tags, release groups, split parts, Plex extra suffixes/folders, and `[Group]` fansub patterns. | §4 |
| `Sources/ShelfCore/Parsing/ReleaseParser.swift` | Strips noise tokens from `displayTitle`, picks last valid release year (`1888...currentYear+2`) before quality tokens, extracts `{edition-...}`, `{tmdb-...}`, `SxxExx`, multi-ep (`episode_number`..`episode_end`), daily dates, absolute episodes, split parts, and preserves `parsed_resolution`. | §4 |
| `Sources/ShelfCore/Parsing/VideoClassifier.swift` | Applies precedence rules (`sample` → `extra` → ambiguous/anime → `tv-episode` → `movie` → `short-clip`/`unknown`) and assigns `needs-review` (`needs_review` in SQL) without fabricating years or seasons. | §4 |
| `Sources/ShelfCore/Parsing/SubtitleLanguageParser.swift` | Maps filename language tokens (`en`/`eng`/`english` → `en`, etc.) to ISO codes, preserves forced/SDH tags, handles VobSub `.sub`+`.idx` pairing, and returns `und` + review flag when unknown/absent. | §5 |

### `Sources/ShelfCore/Layout/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Layout/FilenameSanitiser.swift` | Replaces `:` with `" - "` (collapsing whitespace), drops `/`, `\0`, and control chars (`U+0001`–`U+001F`, `U+007F`), collapses spaces, preserves case, apostrophes, `{...}`, `(...)`, and brackets. | §5 |
| `Sources/ShelfCore/Layout/PlexPathBuilder.swift` | Builds deterministic Plex-correct paths for movies (`{tmdb-id}` on folder+file, editions, split parts, versions, inline/subfolder extras), TV shows (`{tmdb-id}` on show folder only, `Season 01`/`Season 00`/`Season 100`, `s01e01-e02`, multi-ep & unconfirmed title rules, daily shows, version suffixes), and subtitles. | §5 |
| `Sources/ShelfCore/Layout/LayoutPlannerTypes.swift` | Value types carrying sibling counts, version counts, edition grouping, and confirmed TMDB state into `PlexPathBuilder`. | §5 |

### `Sources/ShelfCore/TMDB/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/TMDB/NetworkPolicy.swift` | Pure URL validator enforcing `scheme == "https"` and host in `{"api.themoviedb.org", "image.tmdb.org"}`; throws `NetworkPolicyError.disallowedHost` otherwise. | §2 |
| `Sources/ShelfCore/TMDB/RestrictedHTTPClient.swift` | `HTTPClientProtocol` + `URLSession` (`#if canImport(FoundationNetworking)` on Linux) gated by `NetworkPolicy` including a `Sendable` `URLSessionTaskDelegate` redirect check; redacts API keys and `NSURLErrorFailingURLStringErrorKey`. | §2, §6 |
| `Sources/ShelfCore/TMDB/TMDBClient.swift` | TMDB v3 API wrapper (`?api_key=` query param only) sending only stripped titles, optional year, and numeric TMDB IDs for movie/TV search, show details, season/episode names, and poster paths. | §1, §6 |
| `Sources/ShelfCore/TMDB/TMDBCache.swift` | Owns **`tmdb_cache`**: SQLite-backed HTTP/metadata response cache with UTC `expires_at` TTL expiration and cache-hit bypass. | §6, §9 |
| `Sources/ShelfCore/TMDB/TMDBRateLimiter.swift` | Swift `actor` implementing token-bucket pacing and `429 Retry-After` backoff for TMDB calls. | §6 |
| `Sources/ShelfCore/TMDB/MetadataMatcher.swift` | Auto-accepts only a single exact normalised title + exact year hit; queues ambiguous/zero/multi/missing-year hits for review; resolves episode titles (incl. `episode_end`) only after show/episode acceptance. | §6 |
| `Sources/ShelfCore/TMDB/PinnedMatchStore.swift` | Owns **`pinned_matches`** (incl. `episode_end`): persists and resolves user-pinned TMDB IDs overriding parser output across re-scans. | §6, §9 |
| `Sources/ShelfCore/TMDB/PosterDownloader.swift` | Optional Phase 5 downloader fetching `poster.jpg` exclusively from `image.tmdb.org` into confirmed movie/show folders, skipping if `poster.jpg` exists, and journaling `poster_download` entries. | §6 |

### `Sources/ShelfCore/Organiser/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Organiser/FileSystemProtocol.swift` | Injectable filesystem abstraction (POSIX `stat()`/`lstat()` `st_dev`/`st_ino` via `Glibc`/`Darwin` + macOS resource keys, symlink resolution, mkdir, rename, move, copy, size/mtime, post-verify removal) plus live `LocalFileSystem`. | §8 |
| `Sources/ShelfCore/Organiser/VolumeProvider.swift` | Injectable volume-identity provider distinguishing same-volume vs cross-volume ops (live `LocalVolumeProvider` using `stat().st_dev` on Linux/POSIX and `volumeIdentifierKey` on macOS). | §8 |
| `Sources/ShelfCore/Organiser/PlanBuilder.swift` | Converts inventory + confirmed matches into an `OrganisePlan` diff (`dryRun`/`move`/`copy`, persisted via `PlanRepository`), bundling companions, switching inline vs subfolder extras, adding version suffixes, preflighting collisions, and staying safe when `source == destination`. | §5, §8, §9 |
| `Sources/ShelfCore/Organiser/PlanApplier.swift` | Executes selected ops with pre-write guards: `resolvingSymlinksInPath` destination-root containment, inode-aware no-overwrite collision skip, case-only same-inode rename, same-volume atomic move, cross-volume copy + `destSize == sourceSize` verify before source removal (cleaning up partial dest on failure). | §8 |
| `Sources/ShelfCore/Organiser/OperationJournal.swift` | Owns **`journal_batches`** and **`journal_entries`**: persists before/after paths, `op_kind` (`create_directory`, `rename`, `move`, `copy`, `poster_download`), size, mtime, created dirs, and `undo_status`. | §8, §9 |
| `Sources/ShelfCore/Organiser/UndoService.swift` | Replays the last journal batch in reverse: restores `rename`/`move`, removes `create_directory` only if empty, skips modified/occupied entries with reason, and **never deletes files** (`copy` → `'skipped_copy'`, `poster_download` → `'skipped_download'`, reported in Activity). | §8 |

### `Sources/ShelfCore/Duplicates/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Duplicates/StreamingSHA256.swift` | Streaming SHA-256 (`#if canImport(CryptoKit)` / `#else import Crypto #endif`) in `1 MiB` (`1_048_576`-byte) chunks; fast hash of first `8 MiB` + last `8 MiB` (`8_388_608` bytes each; single full hash for files `<= 16 MiB` / `16_777_216` bytes), progress callbacks, cancellation. | §7 |
| `Sources/ShelfCore/Duplicates/DuplicateDetector.swift` | 3-stage funnel (exact file size → fast hash → full streaming SHA-256) strictly excluding multi-resolution/codec/edition versions; persists via `DuplicateRepository`. | §7, §9 |
| `Sources/ShelfCore/Duplicates/KeeperSelector.swift` | Deterministic keeper scoring: canonical library path > inside destination root > more informative release filename (`{tmdb-id}`, `{edition}`, year, resolution, source/codec). | §7 |
| `Sources/ShelfCore/Duplicates/TrashCoordinator.swift` | Validates exact typed integer count, enforces keeping ≥ 1 copy per group, invokes `FileTrashing` (never `rm`/`removeItem`), updates `duplicate_groups`, and logs to `activity_log`. | §7 |

### `Sources/ShelfCore/Platform/`

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfCore/Platform/BookmarkPersisting.swift` | Protocol for creating, resolving, refreshing, and scoping persistent folder bookmarks. | §2 |
| `Sources/ShelfCore/Platform/SecretStoring.swift` | Protocol for reading, writing, and deleting secrets (`tmdb-api-v3-key`) without exposing them in logs/DB. | §2 |
| `Sources/ShelfCore/Platform/FileTrashing.swift` | Protocol for sending selected URLs to the platform Trash (never permanent unlink). | §7 |

### `Sources/ShelfApp/` (`#if os(macOS)` in `Package.swift`; built as `Shelf.app` by `Shelf.xcodeproj`)

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Sources/ShelfApp/ShelfApp.swift` | `@main` SwiftUI entry point, `WindowGroup`, `Settings` scene (`Cmd+,`), service wiring, and graceful bookmark restoration on launch. | §2, §10 |
| `Sources/ShelfApp/AppViewModel.swift` | `@Observable @MainActor` state coordinator mediating `ShelfCore` services, phase-gated feature flags, scan/hash cancellation, selection, and error/hint banners. | §10 |
| `Sources/ShelfApp/Adapters/MacBookmarkStore.swift` | `BookmarkPersisting` via `URL.bookmarkData(options: [.withSecurityScope])`, stale refresh, and balanced `startAccessingSecurityScopedResource`/`stopAccessingSecurityScopedResource`. | §2 |
| `Sources/ShelfApp/Adapters/MacKeychainStore.swift` | `SecretStoring` via Security framework (`kSecClassGenericPassword`, service `local.shelf.app.tmdb`, account `tmdb-api-v3-key`). | §2 |
| `Sources/ShelfApp/Adapters/MacTrashService.swift` | `FileTrashing` via `NSWorkspace.shared.recycle(_:completionHandler:)` (falling back to `FileManager.default.trashItem` only if appropriate; never `removeItem`). | §7 |
| `Sources/ShelfApp/Views/ContentView.swift` | 3-column `NavigationSplitView` shell (Sidebar \| Main content \| Inspector), toolbar actions scoped to current phase, and missing-`ffprobe` banner. | §10 |
| `Sources/ShelfApp/Views/SidebarView.swift` | Phase-aware navigation list: `Sources`, `Movies`, `TV Shows`, `Needs review`, `Plan` (Phase 3+), `Duplicates` (Phase 4+), `Activity`. | §10 |
| `Sources/ShelfApp/Views/FirstLaunchSetupView.swift` | Plain single-screen setup asking for the Movies folder, TV Shows folder, 1+ Source folders, and optional TMDB key (Phase 2+), then scanning; no carousel. | §10 |
| `Sources/ShelfApp/Views/InventoryTableView.swift` | Sortable `Table` showing type, parsed title, year, proposed path, confidence/status, and `"packed — not renamed"` / non-video labels. | §10 |
| `Sources/ShelfApp/Views/InspectorView.swift` | Right-hand inspector: current path, proposed path, `Reveal in Finder`, match (Phase 2+), resolution, duration, size, hash status (Phase 4+), and Pin TMDB ID action (Phase 2+). | §10 |
| `Sources/ShelfApp/Views/ReviewQueueView.swift` | Phase 2+ queue displaying ambiguous/unmatched items alongside top TMDB candidate cards (`w185` poster, title, year, overview) and Accept / Manual Search actions. | §6, §10 |
| `Sources/ShelfApp/Views/ManualMatchSheet.swift` | Phase 2+ sheet for manual TMDB search and explicit numeric TMDB ID pinning. | §6, §10 |
| `Sources/ShelfApp/Views/PlanDiffView.swift` | Phase 3+ diff view defaulting to dry-run mode, showing create/rename/move/copy ops and collisions, with explicit `Apply Selected`, `Apply All`, and `Undo Last Apply`. | §8, §10 |
| `Sources/ShelfApp/Views/DuplicatesView.swift` | Phase 4+ duplicate groups view with hash byte progress, cancel button, keeper radio selector, and `"Move others to Trash"` trigger. | §7, §10 |
| `Sources/ShelfApp/Views/TrashConfirmationSheet.swift` | Phase 4+ sheet listing every path to be trashed and requiring the user to type the exact integer file count before enabling confirmation. | §7, §10 |
| `Sources/ShelfApp/Views/ActivityView.swift` | Chronological log of scans, lookups, plans, applies, undos (incl. `Undo Last Apply` in Phase 3+ and skipped copy/download notices), duplicate scans, and Trash actions. | §9, §10 |
| `Sources/ShelfApp/Views/SettingsView.swift` | Native Settings window: library folders, minimum feature size (`50 MiB` default), plus phase-gated TMDB API key & `writeTMDBID` toggle (Phase 2+), default Move/Copy mode (Phase 3+), and `"Download poster.jpg into title folders"` (Phase 5). | §2, §10 |
| `Sources/ShelfApp/Views/EmptyStateView.swift` | Plain-spoken reusable empty state explaining what is missing and the single next action. | §10 |

### `Tests/ShelfCoreTests/` (Swift Testing `import Testing`)

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Tests/ShelfCoreTests/Support/TempSandbox.swift` | Creates/destroys isolated temp directories under `FileManager.default.temporaryDirectory`, fixture writers, and shared test doubles (`MockVolumeProvider`, `TempSandboxTrashService`). | §1, §11 |
| `Tests/ShelfCoreTests/Support/FakeHTTPClient.swift` | Deterministic `HTTPClientProtocol` double verifying URLs via `NetworkPolicy`, serving canned JSON/JPEG responses, counting calls, and simulating `429 Retry-After` and redirects. | §2, §6 |
| `Tests/ShelfCoreTests/ParserTests.swift` | All 10 mandatory parser fixtures, numeric titles, yearless titles, split parts, edition tags, daily shows, `parsed_resolution`, and noise stripping. | §4, §11 |
| `Tests/ShelfCoreTests/ClassifierTests.swift` | Precedence rules for `sample`, inline/subfolder `extra`, anime/absolute `needs-review`, `tv-episode`, `movie`, `short-clip`, `unknown`, and subtitle language/forced/SDH/`und` parsing. | §4, §5 |
| `Tests/ShelfCoreTests/ScannerTests.swift` | Ignore/prune rules, taxonomy buckets (packed, music, audiobooks, photos), overlapping-root dedupe, companion binding, VobSub pairs, and symlink safety. | §3 |
| `Tests/ShelfCoreTests/FFprobeTests.swift` | `FFprobeLocator` missing-tool fallback + setup hint, mocked `ffprobe` JSON parsing, resolution-tier mapping, and timeout handling. | §2 |
| `Tests/ShelfCoreTests/PlexPathBuilderTests.swift` | Sanitisation, edition folders, `{tmdb-id}` placement, `Season 01`/`00`/`100`, `s01e01-e02`, multi-ep/unconfirmed title rules, daily format, versions, extras, and subtitles. | §5, §11 |
| `Tests/ShelfCoreTests/TMDBAllowlistTests.swift` | Ensures `RestrictedHTTPClient` rejects non-TMDB hosts, redirects, subdomains, and non-HTTPS schemes, and redacts API keys & `NSURLErrorFailingURLStringErrorKey`. | §2, §6 |
| `Tests/ShelfCoreTests/TMDBCacheTests.swift` | Verifies SQLite cache hits bypass network, UTC `expires_at` expiry triggers refresh, and cache isolation across queries. | §6 |
| `Tests/ShelfCoreTests/TMDBRateLimiterTests.swift` | Verifies token-bucket pacing and `429 Retry-After` backoff behavior deterministically. | §6 |
| `Tests/ShelfCoreTests/MetadataMatcherTests.swift` | Single exact hit auto-accept, multi/missing-year review queue, pinned ID override across re-scans (incl. `episode_end`), missing-key graceful skip, and unaccepted TV title omission. | §6 |
| `Tests/ShelfCoreTests/PlanBuilderTests.swift` | Dry-run zero-write guarantee, Move vs Copy plan ops (`plans` & `plan_operations`), companion bundling, inline vs subfolder extras, version suffixing, collision preflight, and `source == destination` safety. | §5, §8 |
| `Tests/ShelfCoreTests/PlanApplierTests.swift` | Same-volume atomic move, cross-volume copy-verify (`MockVolumeProvider`) success & mismatch rollback, collision skip, containment/`..`/symlink escape rejection, case-only same-inode rename, `source == destination` idempotency. | §8, §11 |
| `Tests/ShelfCoreTests/OperationJournalUndoTests.swift` | Reverse replay restoring `rename`/`move`, empty-dir cleanup, skipping modified/occupied files, and leaving `copy` (`'skipped_copy'`) and `poster_download` (`'skipped_download'`) files untouched on disk while reporting in Activity. | §8, §11 |
| `Tests/ShelfCoreTests/DuplicateDetectorTests.swift` | Funnel verification for `<= 16 MiB`, `> 16 MiB`, and mid-file divergence with identical first/last `8 MiB`; exclusion of `1080p`/`2160p` versions; mid-stream cancellation and byte progress. | §7, §11 |
| `Tests/ShelfCoreTests/KeeperSelectionTests.swift` | Canonical library path preference, destination-root preference, and informative filename scoring. | §7 |
| `Tests/ShelfCoreTests/TrashWorkflowTests.swift` | Typed count mismatch rejection, refusal to trash all copies in a group, `member_count` update post-trash, and `TempSandboxTrashService` verification (never `rm`). | §7, §11 |
| `Tests/ShelfCoreTests/PosterDownloaderTests.swift` | Default-off guard, `poster.jpg` download for confirmed items, no-overwrite guard, unconfirmed skip, non-`image.tmdb.org` rejection, and `poster_download` journal logging (`'skipped_download'` on Undo). | §6 |

### `Tests/ShelfAppTests/` (Swift Testing `import Testing`, `#if os(macOS)` in `Package.swift`)

| Path | Responsibility | Spec Ref |
| :--- | :--- | :--- |
| `Tests/ShelfAppTests/BookmarkStoreTests.swift` | Bookmark creation/resolution round-trip, stale refresh handling, and unsigned CLI graceful fallback. | §2 |
| `Tests/ShelfAppTests/KeychainStoreTests.swift` | Keychain store mock/round-trip verifying service `local.shelf.app.tmdb` and account `tmdb-api-v3-key` without leaking into `UserDefaults`/SQLite. | §2 |
| `Tests/ShelfAppTests/PhaseGatingTests.swift` | Asserts sidebar items, settings controls, and inspector actions match the active phase boundary (no hidden/disabled placeholder buttons). | §10 |

---

## 4. Five Build Phases, Phase Gates & Test Specifications

Each phase ships as a clean, tested slice. No unfinished feature from a later phase is rendered as a stub or disabled button.

### Phase 1 — Read-Only Scan, Classify, Parse, Path Preview & Inventory UI

- **(a) Goal & Scope:**
  - Verify/install Swift 6 toolchain and `libsqlite3-dev` on the dev host if needed so `swift test` runs cleanly.
  - Scaffold `Package.swift` (with `CSQLite` `.systemLibrary`, Linux-conditional `swift-crypto`, and `#if os(macOS)` `ShelfApp`/`ShelfAppTests`), `Shelf.xcodeproj`, `AppConfig/Info.plist`, and `AppConfig/Shelf.entitlements` (no App Sandbox by default so `ffprobe` executes cleanly).
  - Implement SQLite connection (`WAL`, `foreign_keys = ON`) and full schema v1 migrations (creating all 14 tables defined in `SPEC.md` §9).
  - Implement `FileScanner`, `IgnoreRules`, and `FileTaxonomy` covering video, subtitles (+ VobSub `.sub`/`.idx` pairing), artwork/NFO, packed archives (`"packed — not renamed"`), music, audiobooks, and photos (untouched).
  - Implement `FFprobeLocator` and `FFprobeService` (`Process`, no shell, 10s timeout) with graceful missing-`ffprobe` fallback and exact setup hint.
  - Implement `ReleaseTokenRules`, `ReleaseParser`, `VideoClassifier`, and `SubtitleLanguageParser`.
  - Implement `FilenameSanitiser` and `PlexPathBuilder` to produce read-only proposed Plex paths (no TMDB lookups and zero filesystem writes).
  - Implement `MacBookmarkStore` and the Phase 1 macOS SwiftUI UI (`FirstLaunchSetupView`, 3-column `NavigationSplitView`, sortable `InventoryTableView`, read-only `InspectorView` with `Reveal in Finder`, `ActivityView`, Phase 1 `SettingsView`).
- **(b) Files Added / Modified:**
  - Root/config: `Package.swift`, `AppConfig/Info.plist`, `AppConfig/Shelf.entitlements`, `Shelf.xcodeproj/project.pbxproj`, initial `README.md` skeleton, `Sources/CSQLite/module.modulemap`, `Sources/CSQLite/shim.h`.
  - Models: `LibraryRoot.swift`, `MediaItem.swift`, `CompanionFile.swift`, `MediaClassification.swift`, `ParsedReleaseMetadata.swift`, `AppSettings.swift`, `ActivityEntry.swift`.
  - Database: `SQLiteConnection.swift`, `SchemaMigrations.swift`, `LibraryRootRepository.swift`, `MediaInventoryRepository.swift`, `SettingsRepository.swift`, `ActivityRepository.swift`.
  - Scanning: `IgnoreRules.swift`, `FileTaxonomy.swift`, `FileScanner.swift`, `FFprobeLocator.swift`, `FFprobeService.swift`.
  - Parsing: `ReleaseTokenRules.swift`, `ReleaseParser.swift`, `VideoClassifier.swift`, `SubtitleLanguageParser.swift`.
  - Layout: `FilenameSanitiser.swift`, `PlexPathBuilder.swift`, `LayoutPlannerTypes.swift`.
  - Platform: `BookmarkPersisting.swift`.
  - `ShelfApp`: `ShelfApp.swift`, `AppViewModel.swift`, `Adapters/MacBookmarkStore.swift`, `Views/ContentView.swift`, `Views/SidebarView.swift`, `Views/FirstLaunchSetupView.swift`, `Views/InventoryTableView.swift`, `Views/InspectorView.swift`, `Views/ActivityView.swift`, `Views/SettingsView.swift`, `Views/EmptyStateView.swift`.
  - Tests: `Support/TempSandbox.swift`, `ParserTests.swift`, `ClassifierTests.swift`, `ScannerTests.swift`, `FFprobeTests.swift`, `PlexPathBuilderTests.swift`, `Tests/ShelfAppTests/BookmarkStoreTests.swift`, `Tests/ShelfAppTests/PhaseGatingTests.swift`.
- **(c) UI Visibility Rule:**
  - Sidebar shows **only**: `Sources`, `Movies`, `TV Shows`, `Needs review`, `Activity`.
  - `FirstLaunchSetupView` asks for the Movies folder, TV Shows folder, and 1+ Source folders only (no TMDB key field yet).
  - `InspectorView` is read-only with `Reveal in Finder` (no Pin TMDB ID button, no hash status).
  - `SettingsView` shows folders and minimum feature size (`50 MiB` = `52_428_800` bytes default) only.
  - **Hidden (not rendered):** `Plan`, `Duplicates`, TMDB API key field, `writeTMDBID` toggle, Move/Copy default mode, Poster download toggle, and any Trash/Apply buttons.
- **(d) Exact Test Cases & Fixtures:**
  - **`ParserTests` — all 10 mandatory fixtures (`SPEC.md` §4):**
    1. `Avatar (2009).mkv` → `movie`, title `"Avatar"`, year `2009`.
    2. `The.Matrix.1999.1080p.BluRay.x264-GROUP.mkv` → `movie`, title `"The Matrix"`, year `1999`, tech tokens preserved (`1080p`, `BluRay`, `x264`, `GROUP`), stripped from `displayTitle`.
    3. `Batman.Begins.2005.2160p.REMUX.mkv` → `movie`, title `"Batman Begins"`, year `2005`, tech tokens preserved (`2160p`, `REMUX`).
    4. `Blade Runner (1982) {edition-Final Cut}.mkv` → `movie`, title `"Blade Runner"`, year `1982`, `edition = "Final Cut"`.
    5. `Breaking.Bad.S01E01.720p.mkv` → `tv-episode`, title `"Breaking Bad"`, season `1`, episode `1`, `720p`.
    6. `Band.of.Brothers.S01E01E02.mkv` → `tv-episode`, title `"Band of Brothers"`, season `1`, range `1...2`.
    7. `The Colbert Report (2005) - 2011-11-15 - Elijah Wood.avi` → `tv-episode` (daily), show `"The Colbert Report"`, year `2005`, `airDate = "2011-11-15"`.
    8. `The.Matrix.1999.sample.mkv` (plus any file `< 50 MiB` / `52_428_800` bytes containing `sample` token or inside `Sample/` subfolder) → `sample`, flagged, never main feature.
    9. `[Group] Show - 12 [1080p].mkv` → `unknown`, `needs-review` (`needs_review` in SQL), `season = nil`, `absoluteEpisode = 12`, **NOT** `Season 01`.
    10. `Movie Name (2020) - part1.mkv` & `Movie Name (2020) - part2.mkv` → `movie` split pair (`partIndex = 1` and `2`, kept split, never merged).
  - **Additional parser/classifier cases (`ParserTests`, `ClassifierTests`):**
    - Numeric titles: `2001 A Space Odyssey (1968).mkv` (year `1968`, title `"2001 A Space Odyssey"`) and `Blade Runner 2049 (2017).mkv` (year `2017`, title `"Blade Runner 2049"`).
    - Yearless movie (`Inception.mkv` and `Inception.1080p.BluRay.mkv`) → `needs-review` (no fabricated year).
    - Short camera/untitled clip (`IMG_1234.MOV`, `< 50 MiB` without year/episode/extra markers) → `short-clip`; tiny fixture file with valid year or `S01E01` is **not** downgraded.
    - All 8 inline extra suffixes (`-behindthescenes`, `-deleted`, `-featurette`, `-interview`, `-scene`, `-short`, `-trailer`, `-other`) and all 8 extra subfolders (`Behind The Scenes`, `Deleted Scenes`, `Featurettes`, `Interviews`, `Scenes`, `Shorts`, `Trailers`, `Other`) → `extra`, preserving `ExtraType` and parent movie association.
    - Subtitle language parser: `.en.srt`, `.eng.srt`, `.english.srt` → `en` (preserving forced/SDH tags where present); VobSub `.sub`+`.idx` paired; missing/unknown token → `und` + review flag.
  - **`ScannerTests`:**
    - Prunes/ignores `.DS_Store`, `Thumbs.db`, `._*`, `@eaDir`, `#recycle`, `.Trash`, `.Trashes`, `.Spotlight-V100`, `.fseventsd`, `.TemporaryItems`, `.DocumentRevisions-V100`, and hidden dot-folders (never indexed).
    - `.iso`, `.img`, `.rar`, `.zip` listed as `"packed — not renamed"`.
    - Music (`.mp3`, `.flac`, `.m4a`, etc.), audiobooks (`.m4b`, `.aa`, `.aax`), and photos (`.jpg`, `.png`, `.heic`, etc., excluding title artwork `poster.jpg`/`fanart.jpg`/`folder.jpg`) detected, labelled, and marked untouched.
    - Companion artwork (`.jpg`), `.nfo`, subtitles bound to parent video.
  - **`PlexPathBuilderTests`:**
    - Colon sanitisation: `"A: B"` and `"A:B"` → `"A - B"`; drops `/`, `\0`, control chars; preserves case, spaces, apostrophes, braces, brackets.
    - `{tmdb-id}` placement: movie puts `{tmdb-272}` on **both** folder and file; TV puts `{tmdb-12345}` on **show folder only**.
    - Editions: multiple cuts get own folder (`Blade Runner (1982) {edition-Final Cut}/...`); single cut with edition keeps `{edition-Final Cut}` on filename; combined `{tmdb-78} {edition-Final Cut}` ordering verified.
    - TV formatting: `Season 01`, `Season 00` (Specials), `Season 100` (unclipped), never `S01`; multi-episode `s01e01-e02` / `s02e18-e19`; daily show format (and `needs-review` when season unknown).
    - Unconfirmed TV episode omits episode title (`Show Name (Year) - s01e01.ext`) and remains `needs-review`.
    - Split parts (`- part1` / `- part2`), version suffixes (`- 1080p` / `- 2160p`, source/codec fallback when resolution matches), subtitle naming (`.en.srt`, `.und.srt`, VobSub `.sub`+`.idx`).
  - **`FFprobeTests`:**
    - Missing `ffprobe` falls back cleanly to extension/size/token scan and emits exact setup hint: `"ffprobe not found — install ffmpeg (e.g. brew install ffmpeg) to inspect duration, resolution, and codecs."`.
    - Mocked `ffprobe` JSON parses duration, width/height → resolution tier (`2160p`, `1080p`, `720p`, `576p`, `480p`), video codec, and primary audio codec.
    - Timeout behavior cancels cleanly without hanging scan.
- **(e) Commands to Verify:**
  - `swift --version`
  - `swift test --filter "ParserTests|ClassifierTests|ScannerTests|FFprobeTests|PlexPathBuilderTests"`
  - *(On macOS)* `xcodebuild -project Shelf.xcodeproj -scheme Shelf -destination 'platform=macOS' build` and `swift test` (including `ShelfAppTests`).
- **(f) Stop Gate:**
  - All Phase 1 tests pass with 0 failures; zero writes performed against any user folder; summarise what works (including Linux vs macOS build status); **STOP before Phase 2**.

---

### Phase 2 — TMDB Metadata, Auto-Accept vs Review Queue, Pinning, Cache & Rate Limiting (Still Read-Only to Media Folders)

- **(a) Goal & Scope:**
  - Implement strict outbound allowlist (`NetworkPolicy` + `RestrictedHTTPClient`) restricting all HTTP requests to `https://api.themoviedb.org` and `https://image.tmdb.org` only (including `URLSessionTaskDelegate` redirect checks and `#if canImport(FoundationNetworking)` on Linux).
  - Implement `TMDBClient` using TMDB v3 `?api_key=` query auth only (sending only stripped search title, optional release year, and numeric TMDB IDs — never file paths, raw filenames, directory trees, or unredacted API keys).
  - Implement `TMDBCache` (SQLite `tmdb_cache` with UTC `expires_at` TTL), `TMDBRateLimiter` (token-bucket pacing + `429 Retry-After` backoff), `MetadataMatcher` (auto-accept only single exact normalised title + exact year hit; everything else queued in `Needs review`), and `PinnedMatchStore` (`pinned_matches` incl. `episode_end`, overriding parser across re-scans).
  - Implement `MacKeychainStore` (`kSecClassGenericPassword`, service `local.shelf.app.tmdb`, account `tmdb-api-v3-key`).
  - Wire Phase 2 UI: TMDB API key field in Settings & First Launch, `writeTMDBID` toggle (default `true`), `ReviewQueueView` with candidate cards (`w185` poster thumbnail, title, year, overview), `ManualMatchSheet`, and Pin TMDB ID action in `InspectorView`. Still **zero** filesystem mutations to media folders.
- **(b) Files Added / Modified:**
  - Models: `TMDBModels.swift`.
  - TMDB: `NetworkPolicy.swift`, `RestrictedHTTPClient.swift`, `TMDBClient.swift`, `TMDBCache.swift`, `TMDBRateLimiter.swift`, `MetadataMatcher.swift`, `PinnedMatchStore.swift`.
  - Platform: `SecretStoring.swift`.
  - `ShelfApp`: `Adapters/MacKeychainStore.swift`, `Views/ReviewQueueView.swift`, `Views/ManualMatchSheet.swift`; update `AppViewModel.swift`, `FirstLaunchSetupView.swift`, `InspectorView.swift`, `SettingsView.swift`, `InventoryTableView.swift`.
  - Tests: `Support/FakeHTTPClient.swift`, `TMDBAllowlistTests.swift`, `TMDBCacheTests.swift`, `TMDBRateLimiterTests.swift`, `MetadataMatcherTests.swift`, `Tests/ShelfAppTests/KeychainStoreTests.swift`; update `Tests/ShelfAppTests/PhaseGatingTests.swift`.
- **(c) UI Visibility Rule:**
  - Added: TMDB API Key entry in `SettingsView` and `FirstLaunchSetupView`, `writeTMDBID` toggle, `Needs review` candidate cards (`ReviewQueueView`), `ManualMatchSheet`, and match/Pin TMDB ID controls in `InspectorView`.
  - Still **hidden**: `Plan` sidebar item, `Duplicates` sidebar item, Move/Copy default mode, Apply/Undo controls, Poster download toggle, and Trash controls.
- **(d) Exact Test Cases & Fixtures:**
  - **`TMDBAllowlistTests`:**
    - Allows `https://api.themoviedb.org/3/...` and `https://image.tmdb.org/t/p/w185/...`.
    - Rejects `http://api.themoviedb.org/...` (non-HTTPS), `https://evil.example.com`, `https://api.themoviedb.org.evil.com`, `https://www.imdb.com`, `file://` URLs, and redirects to disallowed hosts with `NetworkPolicyError.disallowedHost` before touching transport.
    - Error descriptions and logs redact any `api_key=...` query parameter, secret value, and `NSURLErrorFailingURLStringErrorKey`.
  - **`TMDBCacheTests`:**
    - First call hits `FakeHTTPClient` and stores response in SQLite `tmdb_cache`.
    - Second identical call before TTL returns cached response with zero network requests.
    - Expired entry (`expires_at <= now`) refreshes from `FakeHTTPClient` and updates cache.
  - **`TMDBRateLimiterTests`:**
    - Concurrent requests are paced by token-bucket limit.
    - HTTP `429` with `Retry-After` triggers backoff honoring the header before retrying.
  - **`MetadataMatcherTests` (with `FakeHTTPClient`):**
    - Single exact normalised title + exact year hit auto-accepts (writes confirmed match; `PlexPathBuilder` reflects `{tmdb-id}` per `writeTMDBID` setting).
    - Two hits with identical title & year stay in `needs-review` (never auto-guessed).
    - Missing year stays in `needs-review` even if only one candidate is returned.
    - Pinned TMDB ID in `pinned_matches` (incl. `episode_end` for multi-ep TV) overrides parser output and persists across re-scans.
    - Missing TMDB API key disables lookups cleanly with clear status while scan, parse, and path preview continue working.
    - Unaccepted TV match omits episode title and leaves row in `needs-review`; accepted TV match populates TMDB canonical series title, first-air year, and episode title.
  - **`KeychainStoreTests` (`#if os(macOS)`):**
    - Round-trip save/read/delete using service `local.shelf.app.tmdb`, account `tmdb-api-v3-key`; confirms nothing written to SQLite `settings` or `UserDefaults`.
- **(e) Commands to Verify:**
  - `swift test` (runs all Phase 1 + Phase 2 `ShelfCoreTests`).
  - *(On macOS)* `xcodebuild -project Shelf.xcodeproj -scheme Shelf -destination 'platform=macOS' build` + `ShelfAppTests`.
- **(f) Stop Gate:**
  - `swift test` passes with 0 failures; summarise what works (confirming media folders remain strictly untouched); **STOP and explicitly request user approval before Phase 3** because Phase 3 introduces file-mutating organiser code.

---

### Phase 3 — Plan Builder, Safe Applier, Cross-Volume Copy-Verify, Journal & Undo (Temp Directories Only)

- **(a) Goal & Scope:**
  - Implement `PlanRepository` (`plans`, `plan_operations`) and `PlanBuilder` producing explicit `OrganisePlan` diffs (`createDirectory` ↔ `'create_directory'`, `rename`, `move`, `copy`) defaulting to dry-run mode. Handles companion bundling (subtitles, VobSub pairs, artwork, NFO), single-version inline extras vs multi-version subfolder extras, version suffixing (`- 1080p` / `- 2160p`, source/codec fallback), collision preflight, and `source == destination` idempotency. Samples, packed archives, music, audiobooks, photos, and `needs-review` items are never moved into the library.
  - Implement `FileSystemProtocol` + `LocalFileSystem` (POSIX `stat()`/`lstat()` `st_dev`/`st_ino` via `Glibc`/`Darwin`, plus macOS resource keys), `VolumeProvider` + `LocalVolumeProvider`, and `PlanApplier` with pre-write guards re-checked immediately before each operation: destination-root containment (`resolvingSymlinksInPath`), inode-aware no-overwrite guard, case-only same-inode rename support, same-volume atomic move, and cross-volume copy + `destSize == sourceSize` verification before source removal (cleaning up partial destination on verify mismatch while keeping source intact).
  - Implement `OperationJournal` (`journal_batches`, `journal_entries` with `op_kind` `'create_directory'|'rename'|'move'|'copy'|'poster_download'`) and `UndoService` (reverses `rename`/`move`, removes `create_directory` only if empty, skips modified/occupied items with explanation, and **never** silently deletes files — `copy` entries remain on disk marked `'skipped_copy'` and reported in Activity).
  - Wire Phase 3 UI: `Plan` sidebar item, `PlanDiffView` (Dry-Run default button state, explicit `Apply Selected` / `Apply All`, `Undo Last Apply`), `Undo Last Apply` in `ActivityView`, and default Move/Copy preference in `SettingsView`.
- **(b) Files Added / Modified:**
  - Models: `PlanModels.swift`, `JournalModels.swift`.
  - Database: `PlanRepository.swift`.
  - Organiser: `FileSystemProtocol.swift`, `VolumeProvider.swift`, `PlanBuilder.swift`, `PlanApplier.swift`, `OperationJournal.swift`, `UndoService.swift`.
  - `ShelfApp`: `Views/PlanDiffView.swift`; update `AppViewModel.swift`, `SidebarView.swift`, `ContentView.swift`, `ActivityView.swift`, `SettingsView.swift`.
  - Tests: `PlanBuilderTests.swift`, `PlanApplierTests.swift`, `OperationJournalUndoTests.swift` (using `Support/TempSandbox.swift` + `MockVolumeProvider`); update `Tests/ShelfAppTests/PhaseGatingTests.swift`.
- **(c) UI Visibility Rule:**
  - Added: `Plan` in sidebar (`PlanDiffView`), `Undo Last Apply` in `PlanDiffView` and `ActivityView`, default Move/Copy mode in `SettingsView`.
  - Dry-run is the default mode; applying requires an explicit click on `Apply Selected` or `Apply All` (never auto-applies on scan).
  - Still **hidden**: `Duplicates` sidebar item, hash status in `InspectorView`, `"Move others to Trash"` / `TrashConfirmationSheet`, and Poster download toggle.
- **(d) Exact Test Cases & Fixtures (ALL inside isolated `FileManager.default.temporaryDirectory` sandboxes torn down per test):**
  - **`PlanBuilderTests`:**
    - Dry-run plan creates zero directories and moves zero files; persists cleanly via `PlanRepository` (`plans` & `plan_operations`).
    - Move mode emits `move`/`rename`; Copy mode emits `copy` preserving source.
    - Companion bundling emits matched subtitle (including `.sub`+`.idx`), artwork, and `.nfo` ops alongside the parent video.
    - Single-version movie keeps extras inline (`-featurette`, etc.); multi-version movie switches extras to exact Plex subfolders (`Featurettes/`, etc.).
    - Two versions of the same movie receive distinct version suffixes (`- 1080p`, `- 2160p`; source/codec tie-breaker when resolutions match).
    - Pre-existing destination file produces a flagged collision row instead of an overwrite op.
    - `source == destination` root produces safe in-place renames with zero circular/self-move ops and an empty diff on re-plan.
    - Samples, packed archives, non-video media, and `needs-review` items produce zero mutating ops.
  - **`PlanApplierTests`:**
    - Dry-run execution writes zero bytes/entries on disk.
    - Same-volume rename/move completes atomically and journals exact before/after metadata.
    - Simulated cross-volume move (`MockVolumeProvider` returning distinct volume IDs) copies, verifies `destSize == sourceSize`, and removes source only when sizes match.
    - Simulated cross-volume verify mismatch leaves source untouched, removes only the partial destination created by that op, and records the failure.
    - Collision pre-existing at apply time (TOCTOU) skips the row without overwriting.
    - Path outside destination root — including `../escape` traversal and a symlink inside destination root pointing outside — is rejected before writing.
    - Case-only rename (e.g. `avatar (2009).mkv` → `Avatar (2009).mkv` on same inode / `st_ino`) succeeds cleanly without false collision.
    - `source == destination` root organises safely in place and is idempotent.
  - **`OperationJournalUndoTests`:**
    - Undo reverses `rename` and `move` entries in reverse order and removes newly created empty `create_directory` entries (leaving non-empty directories intact).
    - Undo skips and reports (with explanation) any file whose size or mtime changed after apply.
    - Undo skips and reports any item whose original path is now occupied by another file.
    - Undo **never deletes** `copy` entries: leaves the copied destination file intact on disk, marks `undo_status = 'skipped_copy'`, and logs the notice in `activity_log`.
- **(e) Commands to Verify:**
  - `swift test` (runs all Phase 1–3 `ShelfCoreTests`; zero mutations outside temp sandboxes).
  - *(On macOS)* `xcodebuild -project Shelf.xcodeproj -scheme Shelf -destination 'platform=macOS' build` + `ShelfAppTests`.
- **(f) Stop Gate:**
  - All Phase 1–3 tests pass with 0 failures; confirm temp sandboxes cleaned up and zero real directories touched; summarise what works; **STOP before Phase 4**.

---

### Phase 4 — Streaming SHA-256 Duplicate Detection & Trash Workflow (Temp Directories Only)

- **(a) Goal & Scope:**
  - Implement `StreamingSHA256` (`#if canImport(CryptoKit)` / `#else import Crypto #endif`, `1 MiB` = `1_048_576`-byte streaming chunks; fast partial hash using first `8 MiB` + last `8 MiB` = `8_388_608` bytes each, single full hash for files `<= 16 MiB` = `16_777_216` bytes; byte progress + cooperative cancellation).
  - Implement `DuplicateRepository` (`duplicate_groups`, `duplicate_members`, recomputing/pruning `member_count` post-trash) and `DuplicateDetector` executing the 3-stage funnel (exact file size → fast hash → full streaming SHA-256) strictly keeping byte-identical duplicates separate from multi-resolution/codec/edition **versions**.
  - Implement `KeeperSelector` deterministically recommending the keeper: canonical library path > inside destination root > more informative release filename (`{tmdb-id}`, `{edition}`, year, resolution, source/codec).
  - Implement `TrashCoordinator`, `FileTrashing`, `MacTrashService` (`NSWorkspace.shared.recycle(_:completionHandler:)` — never `rm` or `removeItem`), and `TempSandboxTrashService` for headless tests.
  - Wire Phase 4 UI: `Duplicates` sidebar view (progress bar, cancel button, groups, keeper selector, `"Move others to Trash"`), `TrashConfirmationSheet` (full path list + typed exact integer file-count confirmation), and hash status in `InspectorView`.
- **(b) Files Added / Modified:**
  - Models: `DuplicateModels.swift`.
  - Database: `DuplicateRepository.swift`.
  - Duplicates: `StreamingSHA256.swift`, `DuplicateDetector.swift`, `KeeperSelector.swift`, `TrashCoordinator.swift`.
  - Platform: `FileTrashing.swift`.
  - `ShelfApp`: `Adapters/MacTrashService.swift`, `Views/DuplicatesView.swift`, `Views/TrashConfirmationSheet.swift`; update `AppViewModel.swift`, `SidebarView.swift`, `ContentView.swift`, `InspectorView.swift`.
  - Tests: `DuplicateDetectorTests.swift`, `KeeperSelectionTests.swift`, `TrashWorkflowTests.swift` (using `TempSandboxTrashService`); update `Tests/ShelfAppTests/PhaseGatingTests.swift`.
- **(c) UI Visibility Rule:**
  - Added: `Duplicates` in sidebar (`DuplicatesView`), `TrashConfirmationSheet`, hash status in `InspectorView`.
  - Deletion actions exist **exclusively** inside `DuplicatesView` (never in Inventory, Inspector, or Plan).
  - Still **hidden**: `"Download poster.jpg into title folders"` toggle in `SettingsView`.
- **(d) Exact Test Cases & Fixtures (Temp Directories Only):**
  - **`DuplicateDetectorTests`:**
    - Two identical files `<= 16 MiB` (`16_777_216` bytes) hash once in full and group accurately.
    - Two identical files `> 16 MiB` (multi-chunk, e.g. `20 MiB` synthetic pattern files) pass size → fast hash → full streaming SHA-256 and group accurately.
    - Two `> 16 MiB` files sharing identical size, identical first `8 MiB`, and identical last `8 MiB` **that diverge in the middle** collide at Stage 2 (fast hash) and are correctly **separated** at Stage 3 (full streaming SHA-256).
    - Same movie at `1080p` and `2160p` (or different editions/codecs) is classified as **versions** and excluded from duplicate groups.
    - Files with unique sizes skip hashing completely (zero hash reads).
    - Cooperative task cancellation halts mid-stream cleanly without corrupting SQLite hash cache.
  - **`KeeperSelectionTests`:**
    - Prefers copy already at canonical Plex library path over copy in a source/downloads folder.
    - Tie-break prefers copy inside destination root over copy outside.
    - Further tie-break prefers informative release name (`{tmdb-id}`, `{edition}`, year, resolution, source/codec) over bare filename.
    - Deterministic tie-breaking when all metadata scores match.
  - **`TrashWorkflowTests`:**
    - Rejects confirmation when typed count does not exactly match the integer count of selected files (empty, whitespace, wrong number, non-numeric).
    - Refuses any request that would trash all copies in a duplicate group (always keeps ≥ 1).
    - Updates/prunes `duplicate_groups.member_count` cleanly after trashing copies.
    - Invokes injected `FileTrashing` (`TempSandboxTrashService`, moving files to a temp trash dir) and asserts `rm` / `removeItem` is never invoked; logs exact trashed paths to `activity_log`.
- **(e) Commands to Verify:**
  - `swift test` (runs all Phase 1–4 `ShelfCoreTests`).
  - *(On macOS)* `xcodebuild -project Shelf.xcodeproj -scheme Shelf -destination 'platform=macOS' build` + `ShelfAppTests`.
- **(f) Stop Gate:**
  - All Phase 1–4 tests pass with 0 failures; summarise what works; **STOP before Phase 5**.

---

### Phase 5 — Optional Poster Download & Final Polish / README

- **(a) Goal & Scope:**
  - Implement `PosterDownloader`: disabled by default (`downloadPosters == false`), fetches `poster.jpg` exclusively from `image.tmdb.org` (via `RestrictedHTTPClient`), writes into confirmed movie or TV show folders only, strictly skips if `poster.jpg` already exists (never overwrites), and records each created file in `OperationJournal` (`op_kind = 'poster_download'`, batch mode `'poster_download'`). Per `SPEC.md` §8, Undo **never** silently deletes downloaded files: `poster_download` entries remain on disk marked `'skipped_download'` and reported in Activity.
  - Add `"Download poster.jpg into title folders"` toggle to `SettingsView` (default `false`).
  - Complete and verify `README.md` (build/test steps, TMDB Keychain location, dry-run default guarantee, Trash-only deletion from Duplicates).
  - Audit all modules against `SPEC.md` §11 Definition of Done (no placeholder buttons, no non-TMDB traffic, no secret leaks, clean error messages and empty states).
- **(b) Files Added / Modified:**
  - TMDB: `PosterDownloader.swift`.
  - `ShelfApp`: update `SettingsView.swift`, `AppViewModel.swift`.
  - Docs: finalize `README.md`.
  - Tests: `PosterDownloaderTests.swift`; final update to `Tests/ShelfAppTests/PhaseGatingTests.swift`.
- **(c) UI Visibility Rule:**
  - All Phase 1–5 views and controls are now visible and fully backed by real implementations; zero placeholder or disabled future-phase controls remain anywhere in the app.
- **(d) Exact Test Cases & Fixtures (Temp Directories + `FakeHTTPClient`):**
  - **`PosterDownloaderTests`:**
    - Default setting (`downloadPosters == false`) issues zero network requests and writes zero files.
    - Enabled downloads valid JPEG payload from `image.tmdb.org` to `<Confirmed Movie or Show Folder>/poster.jpg`.
    - Pre-existing `poster.jpg` is strictly skipped and byte-for-byte unchanged (never overwritten).
    - Unconfirmed / `needs-review` items never download posters.
    - Non-`image.tmdb.org` URLs (including `api.themoviedb.org` or third-party hosts) are rejected by `NetworkPolicy`.
    - Created `poster.jpg` is recorded in `journal_batches`/`journal_entries` with `op_kind = 'poster_download'`; Undo leaves `poster.jpg` on disk, records `undo_status = 'skipped_download'`, and logs the notice in `activity_log`.
- **(e) Commands to Verify:**
  - `swift test` (full `ShelfCoreTests` suite across Phases 1–5).
  - Static check confirming:
    - `ShelfCore` contains zero imports of `AppKit`, `SwiftUI`, or `Security`.
    - Zero `rm` subprocess calls anywhere, and zero `removeItem` calls in production/Duplicates code outside `PlanApplier`'s verified cross-volume Move source removal / partial-destination failure cleanup (`SPEC.md` §8) and `TempSandbox` test teardown.
  - Review `README.md` against all 4 required topics.
  - *(On macOS)* `xcodebuild -project Shelf.xcodeproj -scheme Shelf -destination 'platform=macOS' build` + `xcodebuild test` / `swift test` covering `ShelfAppTests`.
- **(f) Stop Gate:**
  - Full test suite passes with 0 failures; README and macOS build instructions verified; deliver final release-readiness summary with any macOS-host-only checks clearly flagged if executed on headless Linux.

---

## 5. Cross-Cutting Testing & Risk Matrix

| Risk | Mitigation / Guard | Exact Test(s) Verifying Mitigation |
| :--- | :--- | :--- |
| **`source == destination` loops & self-overwrites** | `library_roots` uses `UNIQUE (role, path)`; inventory dedupes by canonical `path`; compute target relative to destination root; skip no-op paths (`fromPath == toPath`) and preflight in-place cycles safely. | `ScannerTests` (overlapping-root dedupe), `PlanBuilderTests` (idempotent re-plan), `PlanApplierTests` (`source == destination` in-place organise). |
| **Case-only rename on APFS (case-insensitive)** | Compare source and destination inode (`stat().st_ino` / `st_dev` on POSIX; `fileResourceIdentifierKey` on macOS) before declaring a collision; treat matching identity as a case-only rename rather than an overwrite conflict. | `PlanApplierTests` (case-only rename on same inode succeeds without false collision). |
| **Cross-volume partial copies & source loss** | Compare `VolumeProvider` IDs (`st_dev` / `volumeIdentifierKey`); across volumes, copy first, verify `destSize == sourceSize`, and delete source on Move **only** on exact match. On failure, leave source untouched and clean up only the partial destination created by that op. | `PlanApplierTests` (`MockVolumeProvider` cross-volume verify success & mismatch rollback). |
| **Symlinks or `..` escaping destination roots** | Resolve paths with `resolvingSymlinksInPath` and assert containment inside an approved destination root immediately before every write/mkdir in `PlanApplier` and `PosterDownloader`. | `PlanApplierTests` (`../` traversal & symlink pointing outside destination root rejected), `ScannerTests` (symlink loop safety). |
| **App Sandbox blocking `ffprobe`** | Ship local `Shelf.app` without `com.apple.security.app-sandbox` by default so `/opt/homebrew/bin/ffprobe` runs via `Process`; if App Sandbox is ever enabled, require user-selected executable bookmark or graceful missing-tool hint. | `FFprobeTests` (missing-`ffprobe` hint + mocked JSON execution). |
| **TMDB rate limits, downtime, & secret leakage** | `TMDBRateLimiter` (token bucket + `429 Retry-After`); `TMDBCache` (SQLite UTC `expires_at` TTL); `RestrictedHTTPClient` host + redirect allowlist; Keychain-only storage (`local.shelf.app.tmdb`); redaction of `api_key` and `NSURLErrorFailingURLStringErrorKey`. | `TMDBAllowlistTests`, `TMDBCacheTests`, `TMDBRateLimiterTests`, `KeychainStoreTests`. |
| **Linux vs macOS conditional compilation** | `CSQLite` `.systemLibrary` on Linux; `swift-crypto` `.when(platforms: [.linux])` + `#if canImport(CryptoKit)`; `#if canImport(FoundationNetworking)`; POSIX `stat()`/`lstat()`; `#if os(macOS)` inside `Package.swift` for `ShelfApp`/`ShelfAppTests`; zero `AppKit`/`SwiftUI`/`Security` imports in `ShelfCore`. | `swift test` on Linux (Phases 1–5) + `xcodebuild` / `swift test` on macOS 14+. |
| **Accidental destructive deletion** | Organise never deletes; Undo never deletes `copy` or `poster_download` files; Trash exists only in `DuplicatesView` via `NSWorkspace.shared.recycle(_:completionHandler:)` (`FileTrashing`); typed exact integer count gate; refuses to trash all copies in a group. | `OperationJournalUndoTests` (`'skipped_copy'`), `PosterDownloaderTests` (`'skipped_download'`), `TrashWorkflowTests`, `PlanApplierTests`. |
| **False-positive duplicates vs versions / bad TV guesses** | 3-stage streaming SHA-256 funnel (`1 MiB` chunks, `8 MiB` first/last, `16 MiB` threshold) separates byte-identical copies from `1080p`/`2160p` versions; anime absolute episodes and unconfirmed TV matches stay in `needs-review` with no guessed `Season 01` or invented episode title. | `DuplicateDetectorTests` (mid-file divergence + version exclusion), `ParserTests` (fixture #9), `PlexPathBuilderTests` (omitted episode title). |

### Final Definition of Done Checklist (`SPEC.md` §11)

- [ ] **README complete:** documents build/test instructions (`xcodebuild` / Xcode + `swift test`), TMDB key location (Settings → macOS Keychain), dry-run default guarantee, and Trash-only deletion from Duplicates.
- [ ] **Dry-run default:** first view after scan is a read-only plan; organising never auto-applies, never overwrites existing files, and never deletes source files outside `PlanApplier`'s verified cross-volume Move source removal / partial-destination cleanup (`SPEC.md` §8) or the explicit Duplicates Trash workflow.
- [ ] **Trash-only deletion:** deletion lives exclusively in `Duplicates`, uses `NSWorkspace.shared.recycle(_:completionHandler:)` (`FileTrashing`), keeps ≥ 1 copy per group, lists exact paths, and requires typed integer count confirmation. Undo never deletes `copy` or `poster_download` files. No `rm` or unverified `removeItem` deletion paths.
- [ ] **No placeholder buttons:** every phase hides unfinished controls; Phase 5 ships zero stubs or disabled future-phase buttons.
- [ ] **No non-TMDB traffic:** `RestrictedHTTPClient` enforces `https://` and host ∈ `{api.themoviedb.org, image.tmdb.org}` (including redirects) for all requests; only stripped titles, optional year, and numeric TMDB IDs leave the machine.
- [ ] **Keychain-only secret:** TMDB API v3 key is stored exclusively in macOS Keychain (`local.shelf.app.tmdb` / `tmdb-api-v3-key`), never in SQLite, `UserDefaults`, logs, or git.
- [ ] **All mandatory fixtures pass:** all 10 parser fixtures (`SPEC.md` §4), path builder rules (§5), TMDB allowlist/cache/rate-limit/matcher tests (§6), safe applier & Undo tests (§8), 3-stage SHA-256 duplicate & Trash tests (§7), and optional poster tests pass via `swift test` with 0 failures.
- [ ] **Temp-directory discipline:** no development test or manual run touched a real user media library.
- [ ] **macOS 14+ target verified:** `Shelf.xcodeproj`, `AppConfig/Info.plist`, and `AppConfig/Shelf.entitlements` configure `Shelf.app` (`local.shelf.app`, `LSMinimumSystemVersion = 14.0`, Swift 6 strict concurrency, no App Sandbox by default for `ffprobe`).
