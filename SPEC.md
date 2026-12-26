# shelf — Technical Specification

`shelf` (`Shelf.app`, bundle ID `local.shelf.app`) is a native macOS 14+ media manager written in Swift 6 and SwiftUI. It scans user-chosen folders, works out what each video and companion file is, proposes a Plex-correct library layout, fetches TMDB metadata so names and years are right, and flags byte-identical duplicates.

---

## 1. Overview & Non-Goals

### Goals
- Index Movies, TV Shows, and Source folders chosen by the user without moving anything on scan.
- Classify video files accurately, keeping extras, samples, short clips, and ambiguous items separate from features and episodes.
- Generate Plex-compliant target paths and show a full diff plan before writing anything to disk.
- Match titles against TMDB when an API key is configured, auto-accepting only unambiguous hits and queuing everything else for review.
- Distinguish byte-identical duplicate files from alternate versions (different resolution, codec, or edition).
- Journal every file operation and support Undo for the last applied batch.

### Explicit Non-Goals ("Do Not" Invariants)
- **No playback or transcoding.** `shelf` inspects and organises files; it never plays, converts, or remuxes media.
- **No external service integrations.** No Plex Media Server API integration, no Sonarr/Radarr integration, no torrent/usenet downloader, and no menu-bar extra.
- **No accounts or telemetry.** No user accounts, analytics, crash-reporting SDKs, telemetry, or cloud/iCloud sync.
- **Single metadata provider.** TMDB only. Do not add secondary providers.
- **Never auto-apply on scan.** Scanning and matching only update the local index and propose a plan.
- **Organise never deletes or overwrites.** Organise never deletes files, never overwrites an existing file at a destination path, and never empties Trash.
- **Strict outbound privacy.** Never send file paths, raw filenames, directory trees, or the API key anywhere except `api.themoviedb.org` and `image.tmdb.org`. Send only stripped search query titles, optional release year, and numeric TMDB IDs to TMDB.
- **No placeholder controls.** Never leave disabled or stub buttons for unbuilt phases; hide incomplete actions until their phase ships.
- **Safe development.** During development and testing, never run organise, rename, or delete against a real media library. Use temporary directories and synthetic fixtures only.

---

## 2. Platform, Persistence & Security Architecture

### Platform & Concurrency
- **Minimum OS:** macOS 14.0 (Sonoma).
- **Language & UI:** Swift 6 with strict concurrency checking (`Sendable`), SwiftUI, and minimal AppKit bridges where SwiftUI has no equivalent (`NSWorkspace`, `NSOpenPanel`).
- **App Sandbox vs `ffprobe` & Entitlements:**
  - macOS App Sandbox (`com.apple.security.app-sandbox`) blocks executing arbitrary user-installed binaries such as `/opt/homebrew/bin/ffprobe` or `/usr/local/bin/ffprobe` via `Process`.
  - Because `shelf` is a local, non-App-Store macOS utility, `Shelf.app` ships **without** `com.apple.security.app-sandbox` by default (still persisting security-scoped bookmarks for folder access, storing secrets only in Keychain, and enforcing `RestrictedHTTPClient` for all outbound traffic).
  - Entitlements when building with App Sandbox disabled are minimal (no App Sandbox entitlement required; hardened runtime allowed with no extra exceptions).
  - If a build enables App Sandbox (`com.apple.security.files.user-selected.read-write`, `com.apple.security.files.bookmarks.app-scope`, `com.apple.security.network.client`), `ffprobe` cannot be launched from `/opt/homebrew/bin` or `/usr/local/bin` without an explicit user-selected executable URL persisted via security-scoped bookmark (or an unsandboxed helper); otherwise the app must fall back gracefully to extension/filename scanning and display the one-line setup hint.
- Core logic (`ShelfCore`) stays free of AppKit, SwiftUI, and Security imports so it can be unit-tested deterministically outside the macOS app bundle.

### Security-Scoped Bookmarks
- Persist library locations in SQLite (`library_roots`) with roles (Swift enum <-> SQL value):
  - `moviesDestination` <-> `'movies_destination'` (one Movies destination folder)
  - `tvShowsDestination` <-> `'tv_destination'` (one TV Shows destination folder)
  - `source` <-> `'source'` (one or more Source folders)
- Store each folder as a security-scoped bookmark BLOB created via `URL.bookmarkData(options: [.withSecurityScope])`. In unsigned CLI test contexts where security-scoped bookmarks are unavailable, fall back gracefully to a plain bookmark or stored path so headless tests continue to work.
- On launch, resolve stored bookmarks via `URL(resolvingBookmarkData:options: [.withSecurityScope], bookmarkDataIsStale:)`.
  - When `bookmarkDataIsStale` is `true`, regenerate and persist the refreshed bookmark BLOB in `library_roots`.
  - Balance every `startAccessingSecurityScopedResource()` call with a matching `stopAccessingSecurityScopedResource()`.
  - Bookmarks must survive app relaunch.
- **Overlapping roots:** A Source folder and a Destination folder may be the exact same directory, or one may be nested inside the other. `library_roots` enforces `UNIQUE (role, path)` so identical paths can be persisted under distinct roles. During scanning, deduplicate inventory rows by canonical `absolute_path` so each file is indexed only once; when multiple roots cover the same file, assign `root_id` to the most specific destination root (`movies_destination` or `tv_destination` over `source`, deepest matching path wins) while still reporting the file under every overlapping view in the UI. Scanning, classification, planning, and applying must remain safe and idempotent in all overlap configurations.

### Keychain Storage
- Store the TMDB API v3 key exclusively in the macOS Keychain:
  - Item class: `kSecClassGenericPassword`
  - Service: `"local.shelf.app.tmdb"`
  - Account: `"tmdb-api-v3-key"`
- Never write the API key to `UserDefaults`, SQLite, logs, crash dumps, test fixtures, or git.
- Redact the API key (and any `api_key=...` query parameter) from every error description, log line, UI message, and `URLError` `userInfo` field including `NSURLErrorFailingURLStringErrorKey` (and `NSURLErrorFailingURLErrorKey`).

### Strict Outbound Network Allowlist
- All outbound HTTP traffic passes through `RestrictedHTTPClient` (using `#if canImport(FoundationNetworking) import FoundationNetworking #endif` when compiled on Linux).
- Before creating or executing any `URLSession` request, validate:
  - `url.scheme?.lowercased() == "https"`
  - `url.host?.lowercased()` is in `{"api.themoviedb.org", "image.tmdb.org"}`
- Any URL failing validation immediately throws `NetworkPolicyError.disallowedHost` without touching the network.
- Enforce the same check on HTTP redirects via a `Sendable` `URLSessionTaskDelegate` implementing `urlSession(_:task:willPerformHTTPRedirection:newRequest:)` so a server redirect cannot escape the allowlist (rejecting disallowed targets and throwing `NetworkPolicyError.disallowedHost`).
- Request payloads to `api.themoviedb.org` may contain only:
  - Stripped search query title (`query`)
  - Optional 4-digit release year (`year` / `first_air_date_year`)
  - Numeric TMDB IDs (movie, series, season, episode)
  - TMDB v3 API key query parameter (`?api_key=<key>`; Bearer auth is v4 and is not used here)
- Requests to `image.tmdb.org` fetch poster assets using TMDB-returned relative paths (for example `/t/p/w185/...` for review thumbnails and `/t/p/w500/...` or `/t/p/original/...` for optional `poster.jpg` downloads).

### SQLite Database
- Single local database at `~/Library/Application Support/Shelf/shelf.sqlite`.
- Open every connection with:
  ```sql
  PRAGMA journal_mode = WAL;
  PRAGMA foreign_keys = ON;
  ```
- Stores library roots, scanned inventory, `ffprobe` probe metadata, parsed attributes, pinned and cached TMDB matches, HTTP response cache, dry-run/saved plans, operation journal batches and entries for Undo, duplicate hash cache, and activity log.
- Non-secret application preferences live in the `settings` table:
  - `minimum_feature_size_bytes`: integer, default `52428800` (`50 MiB` = `52_428_800` bytes).
  - `write_tmdb_id`: boolean (`"true"` / `"false"`), default `"true"`.
  - `download_posters`: boolean (`"true"` / `"false"`), default `"false"`.
  - `default_apply_mode`: `"move"` or `"copy"`, default `"move"`.
- `UserDefaults` may be used only for ephemeral UI layout state (such as window frame, split-view widths, and sort column), never for secrets or library records.

### Optional `ffprobe` Integration
- Never bundle `ffmpeg` or `ffprobe`.
- Locate `ffprobe` in this exact order (first executable match wins):
  1. Each directory in `PATH`
  2. `/opt/homebrew/bin/ffprobe`
  3. `/usr/local/bin/ffprobe`
  *(In an optionally sandboxed build, check a user-selected security-scoped `ffprobe` bookmark first.)*
- Execute directly via `Process` (no shell wrapper, no string interpolation) with exact argument vector:
  ```
  ffprobe -v quiet -print_format json -show_format -show_streams <filePath>
  ```
- Enforce a per-file timeout of **10 seconds**; terminate runaway processes and record a probe error without failing the scan.
- Extract from JSON output:
  - `duration_seconds` (from `format.duration`, falling back to video stream `duration`)
  - `width`, `height` (from primary non-attached-pic video stream)
  - Canonical `resolution_tier` derived from pixel dimensions (checking width first for ultrawide aspect ratios):
    - `width >= 3500` or `height >= 1600` -> `2160p`
    - `width >= 1800` or `height >= 900` -> `1080p`
    - `width >= 1150` or `height >= 600` -> `720p`
    - `height >= 540` -> `576p`
    - `height >= 400` -> `480p`
    - Otherwise `<height>p` (or `nil` if dimensions are missing)
  - `video_codec` (primary video stream `codec_name`)
  - `audio_codec` (primary audio stream `codec_name`, preferring default disposition)
- When `ffprobe` is not found:
  - Continue scanning using file extension, file size, and filename tokens.
  - Display this one-line setup hint in the UI:
    `ffprobe not found — install ffmpeg (e.g. brew install ffmpeg) to inspect duration, resolution, and codecs.`

---

## 3. File Discovery & Taxonomy

Traversal walks each configured `library_roots` entry recursively, skipping symlinked directories that would leave the root or form cycles. File extension matching is case-insensitive.

### Ignored & Pruned Entries
These entries are never indexed, renamed, moved, hashed, or deleted:
- **Files:** `.DS_Store`, `Thumbs.db`, and any filename beginning with `._` (AppleDouble resource forks).
- **Directories (pruned before descending):** `@eaDir`, `#recycle`, `.Trash`, `.Trashes`, `.Spotlight-V100`, `.fseventsd`, `.TemporaryItems`, `.DocumentRevisions-V100`, and any hidden system directory whose name begins with `.`.

### Recognised Categories

| Category | Extensions / Filenames (case-insensitive) | Handling |
|---|---|---|
| **Video** | `mkv`, `mp4`, `m4v`, `avi`, `mov`, `wmv`, `ts`, `m2ts`, `mpg`, `mpeg`, `webm` | Indexed, probed (if `ffprobe` available), classified, parsed, eligible for planning and duplicate hashing. |
| **Subtitles** | `srt`, `ass`, `ssa`, `vtt`, and VobSub `sub` + `idx` pairs | Bound to matching video item by directory and stem prefix; moved/renamed together with the video. |
| **Companion Artwork & NFO** | `poster.jpg`, `fanart.jpg`, `folder.jpg`, and `*.nfo` | Bound to sibling/parent video title and kept together on organise. Never overwrites an existing file at the destination. |
| **Packed Archives & Disk Images** | `iso`, `img`, `rar`, `zip` | Not treated as playable media. Listed in inventory with status `"packed — not renamed"`. Never renamed, moved, or trashed by Organise. |
| **Music** (non-video media) | `mp3`, `flac`, `m4a`, `aac`, `ogg`, `opus`, `wav`, `aiff`, `alac`, `wma` | Detected and labelled as `music`; left untouched. No music renamer. |
| **Audiobooks** (non-video media) | `m4b`, `aa`, `aax` | Detected and labelled as `audiobook`; left untouched. |
| **Photos** (non-video media) | `jpg`, `jpeg`, `png`, `heic`, `heif`, `gif`, `tiff`, `tif`, `webp`, `raw`, `cr2`, `nef`, `arw`, `dng` (excluding `poster.jpg`, `fanart.jpg`, `folder.jpg` belonging to a video title) | Detected and labelled as `photo`; left untouched. |
| **Other** | Anything else | Ignored and left untouched. |

---

## 4. Video Classification & Release Name Parser

Every discovered video file receives exactly one classification from:
`movie` | `tv-episode` | `extra` | `sample` | `short-clip` | `unknown`

Independently, each item carries a review state (`needs_review` in SQL / Swift enum, shown as `needs-review` in UI labels) when certainty is insufficient to propose a final library move without human confirmation. `shelf` never fabricates a year, season number, or episode title to force a clean path.

### Classification Precedence
Rules are evaluated in strict order; the first match wins:

1. **`sample`**
   - Filename contains `sample` as a case-insensitive token/boundary/separator match (e.g. `.sample.`, `-sample`, `_sample_`, `(sample)`, `sample-`), OR the file resides inside a folder named `Sample` (case-insensitive).
   - Includes files smaller than `minimum_feature_size_bytes` (default `50 MiB` = `52_428_800` bytes) that contain `sample` in the name.
   - Flagged in inventory; never treated as the main feature and never moved into the Movies or TV Shows library.

2. **`extra`**
   - File stem ends with an exact Plex inline extra suffix (case-insensitive):
     `-behindthescenes`, `-deleted`, `-featurette`, `-interview`, `-scene`, `-short`, `-trailer`, `-other`
   - OR immediate parent directory matches an exact Plex extra subfolder (case-insensitive):
     `Behind The Scenes`, `Deleted Scenes`, `Featurettes`, `Interviews`, `Scenes`, `Shorts`, `Trailers`, `Other`
   - Preserves `extraType`, the descriptive extra title (stem minus suffix), and the parent movie association. Extras are never promoted to main features.

3. **Ambiguous / Anime Absolute Episode (`unknown` + `needs-review`)**
   - Leading `[Group]` fansub tag and/or bare absolute episode number without a season token (e.g. `[Group] Show - 12 [1080p].mkv`, `Show - 012.mkv`).
   - Recorded with `season = nil`, `absoluteEpisode = 12` (or parsed integer), `classification = unknown`, and `needsReview = true`.
   - Never guess `Season 01` or a release year.

4. **`tv-episode`**
   - **Standard & specials:** `S01E02`, `s01e01`, `S00E01` (case-insensitive). Also parse `1x02` (`<season>x<episode>`) cleanly; if the numeric token is ambiguous (e.g. clashes with title dimensions or lacks clear separator context), flag `needsReview = true`.
   - **Multi-episode:** `S01E01E02`, `S01E01-E02`, `S01E01-02`, `S02E18-E19` -> contiguous range `startEpisode...endEpisode` (e.g. `1...2`, `18...19`).
   - **Daily shows:** `YYYY-MM-DD` or `YYYY.MM.DD` (e.g. `The Colbert Report (2005) - 2011-11-15 - Elijah Wood.avi`, `Show.Name.2024-03-15.mkv`) -> `airDate = "2011-11-15"`, trailing text after separator preserved as parsed episode title hint (still subject to TMDB/review rules before writing final name).

5. **`movie`**
   - Canonical Plex filenames: `Avatar (2009).mkv`, `Batman Begins (2005) {tmdb-272}.mkv`, `Blade Runner (1982) {edition-Final Cut}.mkv`.
   - Scene, dot-separated, and bracketed releases: `The.Matrix.1999.1080p.BluRay.x264-GROUP.mkv`, `Batman.Begins.2005.2160p.REMUX.mkv`, `Movie Name [2020].mkv`.
   - **Year selection rule:** Valid release years fall in `1888...(currentYear + 2)`. When multiple 4-digit numbers appear before quality tokens, select the **last** valid release year before quality tokens so numeric titles parse accurately:
     - `2001 A Space Odyssey (1968).mkv` -> title `"2001 A Space Odyssey"`, year `1968`
     - `Blade Runner 2049 (2017).mkv` -> title `"Blade Runner 2049"`, year `2017`
   - **Split parts:** Recognise trailing/delimited `cd1`/`cd2`, `disc1`/`disc2`, `disk1`/`disk2`, `part1`/`part2`, `pt1`/`pt2` (case-insensitive, optional separator before digit) -> `partIndex = 1, 2, ...`.
   - **Edition tag:** Extract `{edition-<Name>}` verbatim (e.g. `edition = "Final Cut"`).
   - **Existing TMDB tag:** Extract `{tmdb-<digits>}` verbatim (e.g. `existingTMDBID = 272`).

6. **`short-clip` / `unknown` & Ambiguity Flags**
   - Camera and untitled clips (e.g. `IMG_1234.MOV`, `DSC_0042.MP4`, `CLIP001.MP4`), or untitled files smaller than `minimum_feature_size_bytes` (or short duration when probed) that have **no** year, episode, or extra markers -> `short-clip`.
   - **Small-fixture guard:** A clearly structured movie or TV filename containing a valid year or `SxxExx` marker is **not** downgraded to `short-clip` solely because the file is small.
   - Missing release year on an apparent movie, conflicting folder vs filename titles, two plausible title parses, or an unrecognisable stem -> `needsReview = true` (classification `movie` when clearly feature-like without year, otherwise `unknown`). Never fabricate a year or season.

### Noise Stripping vs Preserved Technical Metadata
Strip release noise tokens when computing `displayTitle`, while retaining them in `ParsedReleaseMetadata` for version disambiguation and Inspector display:
- **Resolution:** `2160p`, `1080p`, `720p`, `576p`, `480p`, `4K`, `UHD`
- **Source:** `BluRay`, `BDRip`, `BRRip`, `REMUX`, `WEB-DL`, `WEBRip`, `HDTV`, `DVDRip`
- **Video / HDR / Audio codecs:** `x264`, `x265`, `H.264`, `H264`, `H.265`, `H265`, `HEVC`, `AV1`, `DV`, `DoVi`, `HDR`, `HDR10`, `HDR10+`, `DTS`, `DTS-HD`, `TrueHD`, `Atmos`, `AAC`, `AC3`, `EAC3`, `FLAC`
- **Release group:** trailing `-GROUP` (when preceded by release metadata, never stripping real hyphenated title words)

### Mandatory Parser Fixtures

| # | Input Filename | Classification | Key Parsed Fields | Review State |
|---|---|---|---|---|
| 1 | `Avatar (2009).mkv` | `movie` | `title: "Avatar"`, `year: 2009` | Ready |
| 2 | `The.Matrix.1999.1080p.BluRay.x264-GROUP.mkv` | `movie` | `title: "The Matrix"`, `year: 1999`, `resolution: "1080p"`, `source: "BluRay"`, `videoCodec: "x264"`, `releaseGroup: "GROUP"` | Ready |
| 3 | `Batman.Begins.2005.2160p.REMUX.mkv` | `movie` | `title: "Batman Begins"`, `year: 2005`, `resolution: "2160p"`, `source: "REMUX"` | Ready |
| 4 | `Blade Runner (1982) {edition-Final Cut}.mkv` | `movie` | `title: "Blade Runner"`, `year: 1982`, `edition: "Final Cut"` | Ready |
| 5 | `Breaking.Bad.S01E01.720p.mkv` | `tv-episode` | `title: "Breaking Bad"`, `season: 1`, `episodeRange: 1...1`, `resolution: "720p"` | Ready to match (episode title omitted until TMDB accepted) |
| 6 | `Band.of.Brothers.S01E01E02.mkv` | `tv-episode` | `title: "Band of Brothers"`, `season: 1`, `episodeRange: 1...2` | Ready to match (episode title omitted until TMDB accepted) |
| 7 | `The Colbert Report (2005) - 2011-11-15 - Elijah Wood.avi` | `tv-episode` | `title: "The Colbert Report"`, `year: 2005`, `airDate: "2011-11-15"`, `episodeTitleHint: "Elijah Wood"` | Needs review if season unknown |
| 8 | `The.Matrix.1999.sample.mkv` (sample token in name or inside `Sample/`) | `sample` | Flagged as sample, excluded from library move | Flagged (`sample`) |
| 9 | `[Group] Show - 12 [1080p].mkv` | `unknown` | `title: "Show"`, `season: nil`, `absoluteEpisode: 12`, `resolution: "1080p"`, `releaseGroup: "Group"` | `needs-review` (must NOT guess `Season 01`) |
| 10 | `Movie Name (2020) - part1.mkv` & `Movie Name (2020) - part2.mkv` (split-pair fixture for `Movie Name (Year) - part1/part2`) | `movie` (split pair) | `title: "Movie Name"`, `year: 2020`, `partIndex: 1` and `partIndex: 2` | Ready (kept split, never merged) |

Additional required edge-case fixtures: `2001 A Space Odyssey (1968).mkv`, `Blade Runner 2049 (2017).mkv`, `Show - 012.mkv`, a yearless movie (`Inception.mkv`), inline and subfolder extras, and `IMG_1234.MOV`.

---

## 5. Exact Plex Layout & Path Builder Rules

All paths below are relative to the user's configured Movies or TV Shows destination root.

### Filesystem Component Sanitisation
Apply to every individual path component (never across path separators):
1. Replace `:` with `" - "`, collapsing surrounding whitespace so both `"A: B"` and `"A:B"` produce `"A - B"`. If replacement produces a leading or trailing `"- "` / `" -"` (for example `":Title"` or `"Title:"`), trim that orphan separator after whitespace collapse so components never start or end with a dangling hyphen separator.
2. Drop characters rejected by macOS/APFS/POSIX: `/` (`U+002F`), NUL (`U+0000`), and ASCII control characters (`U+0001`–`U+001F`, `U+007F`).
3. Collapse consecutive whitespace to a single ASCII space and trim leading/trailing whitespace.
4. Preserve original casing. Never lowercase. Never replace spaces with dots. Preserve apostrophes, hyphens, braces `{...}`, parentheses `(...)`, and brackets `[...]`.
5. Reject empty components or `.` / `..` results as invalid rather than emitting a path.

### Movies
- **Standard:**
  `Movies/Movie Name (Year)/Movie Name (Year).ext`
- **Confirmed TMDB ID (`write_tmdb_id == true`):** place `{tmdb-<id>}` on **both** folder and file:
  `Movies/Batman Begins (2005) {tmdb-272}/Batman Begins (2005) {tmdb-272}.mkv`
- **Editions:**
  - When **more than one cut** exists for the same movie, give each cut its own folder:
    `Movies/Blade Runner (1982) {edition-Final Cut}/Blade Runner (1982) {edition-Final Cut}.mkv`
  - With `write_tmdb_id == true` and multiple cuts:
    `Movies/Blade Runner (1982) {tmdb-78} {edition-Final Cut}/Blade Runner (1982) {tmdb-78} {edition-Final Cut}.mkv`
  - When only a **single cut** exists and carries `{edition-<Name>}`, keep the standard movie folder and preserve `{edition-<Name>}` on the filename:
    `Movies/Blade Runner (1982)/Blade Runner (1982) {edition-Final Cut}.mkv`
    (With `write_tmdb_id == true`: `Movies/Blade Runner (1982) {tmdb-78}/Blade Runner (1982) {tmdb-78} {edition-Final Cut}.mkv`.)
- **Split files** (only when the source is already split; never merge):
  ```
  Movies/Movie Name (Year)/Movie Name (Year) - part1.ext
  Movies/Movie Name (Year)/Movie Name (Year) - part2.ext
  ```
- **Versions** (different resolution, source/codec, or edition of the same film; keep all versions, never mark as duplicates):
  ```
  Movies/Movie Name (Year)/Movie Name (Year) - 1080p.mkv
  Movies/Movie Name (Year)/Movie Name (Year) - 2160p.mkv
  ```
  If two versions share the same resolution tier, append source or codec to disambiguate (for example `- 1080p REMUX` vs `- 1080p x264`).
- **Extras:**
  - **Single version** in movie folder -> inline suffix with hyphen tight against the type word:
    `<Extra Title>-behindthescenes.ext`, `-deleted.ext`, `-featurette.ext`, `-interview.ext`, `-scene.ext`, `-short.ext`, `-trailer.ext`, `-other.ext`
  - **More than one version** in movie folder -> exact Plex subfolders:
    `Behind The Scenes`, `Deleted Scenes`, `Featurettes`, `Interviews`, `Scenes`, `Shorts`, `Trailers`, `Other`

### TV Shows
- **Standard:**
  `TV Shows/Show Name (Year)/Season 01/Show Name (Year) - s01e01 - Episode Title.ext`
- **Confirmed TMDB ID (`write_tmdb_id == true`):** place `{tmdb-<id>}` on the **show folder only** (never on season folders or episode filenames):
  `TV Shows/Show Name (Year) {tmdb-12345}/Season 01/Show Name (Year) - s01e01 - Episode Title.ext`
- **Season folders:** Always the English word `"Season "` followed by a zero-padded 2-digit number (`Season 01`, `Season 00` for Specials, `Season 100` unclipped). Never `S01`.
- **Episode token:** Zero-padded lowercase `s01e01`, `s00e01` (season/episode >= 100 unclipped).
- **Multi-episode:** Hyphenated lowercase range: `s02e18-e19`. When all episodes in the range are confirmed on TMDB, default to omitting the episode title (`Show Name (Year) - s02e18-e19.ext`) or join unique sanitised titles with `" & "` (never `/`, which is rejected by macOS filenames); always omit the title if any episode in the range is unconfirmed.
- **TV episode versions** (different resolution, source, or codec of the same episode; keep both, never treat as duplicates):
  ```
  TV Shows/Show Name (Year)/Season 01/Show Name (Year) - s01e01 - Episode Title - 1080p.mkv
  TV Shows/Show Name (Year)/Season 01/Show Name (Year) - s01e01 - Episode Title - 2160p.mkv
  ```
  (If resolutions match, fall back to source/codec qualifier, e.g. `- 1080p WEB-DL` vs `- 1080p BluRay`.)
- **Daily shows:** Inside the TMDB-confirmed or existing canonical season folder:
  `TV Shows/Show Name (Year)/Season NN/Show Name (Year) - 2011-11-15 - Episode Title.ext`
  If the season number is unknown, leave the item in `needs-review`.
- **Unconfirmed episode titles:** Never invent episode titles. Include the episode title only after a TMDB episode match is accepted. Without an accepted match, omit the title (`Show Name (Year) - s01e01.ext`) and keep the item in `needs-review`.
- **Reboots:** Use TMDB's canonical series title and first-air year on both the show folder and episode filename prefix so remakes/reboots do not collide.

### Subtitles & Companion Files
- Subtitles match the video's destination base name plus `.<lang>.<ext>`:
  `Movies/Movie Name (Year)/Movie Name (Year).en.srt`
- Preserve Plex subtitle modifier tags when present in the source filename (`forced`, `sdh`, `hi`, `cc`), placed between language code and extension (for example `.en.forced.srt`, `.en.sdh.srt`).
- VobSub `.sub` and `.idx` pairs move together with the same base name and language code.
- Extract the ISO 639-1 language code from the existing filename (e.g. `en`, `eng`, `english` -> `en`; `fr`/`fre`/`fra`/`french` -> `fr`; `es`/`spa`/`spanish` -> `es`; etc.). If absent or unrecognised, use `und` and flag the subtitle for review.
- Companion `poster.jpg`, `fanart.jpg`, `folder.jpg`, and `.nfo` files move alongside their bound title/video folder without overwriting any existing file at the destination.

---

## 6. TMDB Metadata, Review Queue, Pinning & Caching

### API Key & Graceful Degradation
- Users paste their TMDB API v3 key in Settings (or optionally on first launch). It is saved directly to macOS Keychain.
- When no key is stored, TMDB lookups are disabled cleanly. Local scanning, parsing, `ffprobe` inspection, path previews, and duplicate detection continue to work without error.

### Auto-Accept vs Review Queue
- Normalise titles conservatively for comparison: lowercase, fold diacritics, convert punctuation such as `:`/`-`/`&` consistently, collapse whitespace, trim. Do not strip numbers or subtitles so sequels and remakes stay distinct.
- **Auto-accept** only when TMDB returns **exactly one** high-confidence match: normalised title matches **and** year matches exactly (for movies: release year; for TV: first-air year).
- Everything else stays in **Needs review**:
  - Zero exact matches
  - Two or more plausible/exact matches
  - Missing release year on the local file
  - Failed or missing TMDB episode lookup
- Review queue cards show the top candidates with:
  - Poster thumbnail from `https://image.tmdb.org/t/p/w185<poster_path>`
  - Canonical title
  - Release / first-air year
  - Overview snippet

### Manual Search & Pinning
- From Needs review or the Inspector, the user can run a manual TMDB search and pin a specific TMDB ID (persisted in `pinned_matches`).
- A pinned match takes absolute precedence over parser guesses on every future re-scan until the user explicitly unpins it.

### Caching, Rate Limiting & Errors
- Cache TMDB API responses in `tmdb_cache` with a UTC expiration timestamp (`expires_at`).
  - Default TTLs: 7 days for search queries and title details; 30 days for confirmed TV season/episode listings.
  - Cache hits bypass the network completely. Expired entries refresh on next lookup.
- `TMDBRateLimiter` enforces pacing within TMDB limits and honours HTTP `429` responses using the `Retry-After` header (with bounded backoff when the header is absent).
- Network errors, invalid API keys (`401`), and rate-limit failures surface clearly in the UI and Activity log, remain retryable, and never crash or expose the API key.

### Optional Poster Download (Phase 5)
- Off by default (`download_posters = false`).
- When enabled, fetches `poster.jpg` from `image.tmdb.org` into the confirmed movie or show folder.
- Never downloads posters for unconfirmed (`needs-review`) items.
- Never overwrites an existing `poster.jpg`.
- Journals every created `poster.jpg` in `journal_entries` with `op_kind = 'poster_download'`. Undo never silently deletes downloaded posters; it leaves them in place and marks them `'skipped_download'`.

---

## 7. Duplicate Detection vs Versions & Trash Workflow

### Two Strictly Distinct Concepts
1. **Byte-identical copies (Duplicates):**
   Discovered by a 3-stage streaming SHA-256 funnel running off the main actor:
   - **Stage 1 (Exact size):** Group eligible video files by exact byte size. Unique sizes are skipped immediately.
   - **Stage 2 (Partial hash):** For colliding sizes, compute SHA-256 over the first 8 MiB (`8_388_608` bytes) + last 8 MiB (`8_388_608` bytes). Files `<= 16 MiB` (`16_777_216` bytes) are hashed once in full in this stage and advance directly as confirmed hashes.
   - **Stage 3 (Full streaming SHA-256):** For files still colliding after Stage 2, stream the entire file in **1 MiB** (`1_048_576` bytes) chunks through SHA-256.
   - Cache completed partial and full hashes on `media_items` keyed by size + `mtime` so unchanged files are not re-read.
   - Must support cooperative cancellation and publish byte-level progress so multi-gigabyte remuxes never freeze the UI.
2. **Versions:**
   Files representing the same movie or episode with different resolutions, codecs, sources, or editions (for example `1080p` vs `2160p`, or `Theatrical` vs `Final Cut`). They are kept, named using version or edition rules, and **never** placed in a duplicate-deletion group.

### Keeper Recommendation
Within each byte-identical duplicate group, recommend exactly one keeper using this deterministic priority order:
1. A copy already sitting at its canonical Plex library path.
2. A copy located inside a configured destination root (`movies_destination` or `tv_destination`).
3. The copy with the more informative filename (scoring `{tmdb-id}`, `{edition-...}`, release year, resolution, source/codec).
4. Deterministic tie-breaker: shortest path, then lexicographical path order.

Non-keepers are flagged only; `shelf` never auto-removes them.

### Trash Workflow (Duplicates View Only)
- Moving files to Trash is available exclusively from the **Duplicates** view — never from Organise, Plan, or the Inspector of non-duplicate files.
- Always uses macOS Trash (`NSWorkspace.shared.recycle(_:completionHandler:)` or `FileManager.trashItem`). Never calls `rm`, `unlink`, or `FileManager.removeItem`.
- Requires an explicit confirmation sheet that:
  1. Displays the full list of file paths to be moved to Trash.
  2. Guarantees at least **one** copy remains in every duplicate group (refuses requests that would leave zero copies).
  3. Requires the user to type the exact integer count of files to move to Trash before enabling confirmation.
- Records every Trashed path in `activity_log`, marks the row `'trashed'` in `duplicate_members`, and recomputes `duplicate_groups.member_count` from active members (removing the `duplicate_groups` row once fewer than 2 active copies remain so the group clears cleanly from Duplicates while history stays in `activity_log`).

---

## 8. Organiser Safety, Cross-Volume Move, Journal & Undo

### Dry-Run Default
- The default mode is **dry-run**.
- The first view after scanning is a proposed **Plan**, not a disk write.
- Applying a plan always requires an explicit user action (`Apply Selected` or `Apply All`).

### Plan Operations
Every row in a plan uses one of four operation kinds (Swift enum <-> SQL value):
- `createDirectory` <-> `'create_directory'`
- `rename` <-> `'rename'`
- `move` <-> `'move'`
- `copy` <-> `'copy'`

Each operation records `from_path` (null for `create_directory`), `to_path`, human-readable `reason`, `collision_status`, and optional `companion_file_id` / `media_item_id`.

### Pre-Write Guards
Re-check every guard immediately before executing each operation (never trust stale scan-time checks):
1. **Destination containment:** Resolve symlinks (`resolvingSymlinksInPath`) on the deepest existing ancestor of `to_path` and append remaining normalized path components. Refuse to write anywhere outside the configured destination root (`movies_destination` or `tv_destination`). Reject `..` escapes and symlinks pointing outside the root.
2. **No-overwrite collision guard:** If `to_path` already exists, compare file identity (on macOS: `URLResourceKey.fileResourceIdentifierKey`; on Linux/POSIX where Foundation resource keys are not reliably populated: `stat()`/`lstat()` `st_dev` + `st_ino` via `Glibc`/`Darwin`).
   - Different file identity -> record collision, skip the row, never overwrite.
   - Same file identity AND case-only difference (e.g. `avatar (2009).mkv` -> `Avatar (2009).mkv` on case-insensitive APFS) -> perform a safe case-only rename.
3. **Same-volume execution:** Perform an atomic rename or move within the volume.
4. **Cross-volume execution:** Detect distinct volume identifiers before writing (on macOS: `URLResourceKey.volumeIdentifierKey`; on Linux/POSIX: `stat()` `st_dev`).
   - Copy source to destination.
   - Verify `destSize == sourceSize`.
   - Only when verification succeeds **and** the user selected `move`, remove the source file (the sole sanctioned `removeItem` call in production organiser code, strictly gated on verified cross-volume copy completion).
   - If copy or size verification fails: leave the source untouched, delete only a partial destination file created by this operation, and record the failure.
5. **Exclusion invariant:** Samples (`sample`) and packed archives (`iso`, `img`, `rar`, `zip`) are never scheduled for rename, move, or copy by Organise.

### Operation Journal & Undo
- Record every applied operation in a `journal_batches` row and ordered `journal_entries` rows (`sequence_no`), capturing `applied_dest_size`, `applied_dest_mtime_ns`, and `from_path` / `to_path`. Optional Phase 5 poster downloads are also journaled (`mode = 'poster_download'`, `op_kind = 'poster_download'`).
- **Undo Last Apply** walks the most recent undoable batch in **reverse** `sequence_no` order:
  - For `rename` / `move`: inspect the destination file's current size and `mtime`.
    - If missing, or if size/`mtime` changed since apply, or if `from_path` is now occupied by a different file -> skip the entry and report the exact reason.
    - Otherwise move/rename it back to `from_path`.
  - For `create_directory`: remove the directory only if it is completely empty.
  - For `copy`: leave the copied file in place, mark `'skipped_copy'`, and report it in Activity (Undo never silently deletes files; users can remove unwanted copies via Trash).
  - For `poster_download`: leave the downloaded `poster.jpg` in place, mark `'skipped_download'`, and report it in Activity (Undo never silently deletes downloaded files; users can remove them via Trash if desired).
- Mark batch status (`undone`, `partially_undone`) and log outcomes in `activity_log`.

---

## 9. SQLite Schema & Complete DDL

All timestamps use ISO-8601 UTC strings (`TEXT`). File modification timestamps used for Undo/hash validation use integer nanoseconds (`mtime_ns INTEGER`) to avoid floating-point rounding.

```sql
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS settings (
    key         TEXT PRIMARY KEY,
    value       TEXT NOT NULL,
    updated_at  TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS library_roots (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    role            TEXT NOT NULL CHECK (role IN ('source', 'movies_destination', 'tv_destination')),
    display_name    TEXT NOT NULL,
    path            TEXT NOT NULL,
    bookmark_data   BLOB,
    bookmark_stale  INTEGER NOT NULL DEFAULT 0 CHECK (bookmark_stale IN (0, 1)),
    last_scanned_at TEXT,
    created_at      TEXT NOT NULL,
    updated_at      TEXT NOT NULL,
    UNIQUE (role, path)
);

CREATE INDEX IF NOT EXISTS idx_library_roots_role ON library_roots (role);

CREATE TABLE IF NOT EXISTS media_items (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    root_id             INTEGER NOT NULL REFERENCES library_roots(id) ON DELETE CASCADE,
    absolute_path       TEXT NOT NULL UNIQUE,
    relative_path       TEXT NOT NULL,
    filename            TEXT NOT NULL,
    extension           TEXT NOT NULL,
    category            TEXT NOT NULL CHECK (category IN ('video', 'packed', 'music', 'audiobook', 'photo')),
    classification      TEXT CHECK (classification IN ('movie', 'tv-episode', 'extra', 'sample', 'short-clip', 'unknown')),
    review_status       TEXT NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending', 'ready', 'needs_review', 'confirmed', 'flagged', 'ignored')),
    review_reason       TEXT,
    file_size           INTEGER NOT NULL CHECK (file_size >= 0),
    mtime_ns            INTEGER NOT NULL,
    volume_id           TEXT,
    file_identifier     TEXT,
    duration_seconds    REAL,
    width               INTEGER,
    height              INTEGER,
    resolution_tier     TEXT,
    video_codec         TEXT,
    audio_codec         TEXT,
    probe_error         TEXT,
    parsed_title        TEXT,
    parsed_year         INTEGER,
    parsed_season       INTEGER,
    parsed_episode_start INTEGER,
    parsed_episode_end  INTEGER,
    parsed_absolute_ep  INTEGER,
    parsed_air_date     TEXT,
    parsed_ep_title_hint TEXT,
    parsed_part_index   INTEGER,
    parsed_edition      TEXT,
    parsed_tmdb_id      INTEGER,
    parsed_extra_type   TEXT,
    parsed_extra_title  TEXT,
    parsed_resolution   TEXT,
    parsed_source       TEXT,
    parsed_video_codec  TEXT,
    parsed_audio_codec  TEXT,
    parsed_hdr          TEXT,
    parsed_release_group TEXT,
    parent_item_id      INTEGER REFERENCES media_items(id) ON DELETE SET NULL,
    proposed_path       TEXT,
    fast_hash_sha256    TEXT,
    full_hash_sha256    TEXT,
    hash_status         TEXT NOT NULL DEFAULT 'unhashed' CHECK (hash_status IN ('unhashed', 'fast_hashed', 'full_hashed', 'error')),
    hash_source_size    INTEGER,
    hash_source_mtime_ns INTEGER,
    is_present          INTEGER NOT NULL DEFAULT 1 CHECK (is_present IN (0, 1)),
    last_seen_at        TEXT NOT NULL,
    created_at          TEXT NOT NULL,
    updated_at          TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_media_items_root_id ON media_items (root_id);
CREATE INDEX IF NOT EXISTS idx_media_items_classification ON media_items (classification);
CREATE INDEX IF NOT EXISTS idx_media_items_review_status ON media_items (review_status);
CREATE INDEX IF NOT EXISTS idx_media_items_file_size ON media_items (file_size);
CREATE INDEX IF NOT EXISTS idx_media_items_fast_hash ON media_items (fast_hash_sha256);
CREATE INDEX IF NOT EXISTS idx_media_items_full_hash ON media_items (full_hash_sha256);

CREATE TABLE IF NOT EXISTS companion_files (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    root_id         INTEGER NOT NULL REFERENCES library_roots(id) ON DELETE CASCADE,
    media_item_id   INTEGER REFERENCES media_items(id) ON DELETE SET NULL,
    absolute_path   TEXT NOT NULL UNIQUE,
    filename        TEXT NOT NULL,
    extension       TEXT NOT NULL,
    kind            TEXT NOT NULL CHECK (kind IN ('subtitle', 'vobsub_sub', 'vobsub_idx', 'artwork', 'nfo')),
    language_code   TEXT,
    pair_key        TEXT,
    file_size       INTEGER NOT NULL CHECK (file_size >= 0),
    mtime_ns        INTEGER NOT NULL,
    proposed_path   TEXT,
    needs_review    INTEGER NOT NULL DEFAULT 0 CHECK (needs_review IN (0, 1)),
    is_present      INTEGER NOT NULL DEFAULT 1 CHECK (is_present IN (0, 1)),
    last_seen_at    TEXT NOT NULL,
    created_at      TEXT NOT NULL,
    updated_at      TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_companion_files_media_item_id ON companion_files (media_item_id);
CREATE INDEX IF NOT EXISTS idx_companion_files_kind ON companion_files (kind);

CREATE TABLE IF NOT EXISTS tmdb_cache (
    cache_key       TEXT PRIMARY KEY,
    endpoint        TEXT NOT NULL,
    status_code     INTEGER NOT NULL,
    response_body   BLOB NOT NULL,
    fetched_at      TEXT NOT NULL,
    expires_at      TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_tmdb_cache_expires_at ON tmdb_cache (expires_at);

CREATE TABLE IF NOT EXISTS pinned_matches (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    media_item_id   INTEGER NOT NULL UNIQUE REFERENCES media_items(id) ON DELETE CASCADE,
    tmdb_media_type TEXT NOT NULL CHECK (tmdb_media_type IN ('movie', 'tv')),
    tmdb_id         INTEGER NOT NULL,
    canonical_title TEXT NOT NULL,
    release_year    INTEGER,
    season_number   INTEGER,
    episode_number  INTEGER,
    episode_end     INTEGER,
    episode_title   TEXT,
    poster_path     TEXT,
    pinned_at       TEXT NOT NULL,
    updated_at      TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_pinned_matches_tmdb_id ON pinned_matches (tmdb_media_type, tmdb_id);

CREATE TABLE IF NOT EXISTS item_matches (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    media_item_id   INTEGER NOT NULL REFERENCES media_items(id) ON DELETE CASCADE,
    tmdb_media_type TEXT NOT NULL CHECK (tmdb_media_type IN ('movie', 'tv')),
    tmdb_id         INTEGER NOT NULL,
    canonical_title TEXT NOT NULL,
    release_year    INTEGER,
    overview        TEXT,
    poster_path     TEXT,
    season_number   INTEGER,
    episode_number  INTEGER,
    episode_end     INTEGER,
    episode_title   TEXT,
    match_status    TEXT NOT NULL CHECK (match_status IN ('auto_accepted', 'candidate', 'accepted', 'rejected', 'pinned')),
    confidence      REAL NOT NULL CHECK (confidence >= 0.0 AND confidence <= 1.0),
    rank_order      INTEGER NOT NULL DEFAULT 0,
    matched_at      TEXT NOT NULL,
    UNIQUE (media_item_id, tmdb_media_type, tmdb_id)
);

CREATE INDEX IF NOT EXISTS idx_item_matches_media_item_id ON item_matches (media_item_id, match_status);

CREATE TABLE IF NOT EXISTS plans (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    mode            TEXT NOT NULL CHECK (mode IN ('move', 'copy')),
    is_dry_run      INTEGER NOT NULL DEFAULT 1 CHECK (is_dry_run IN (0, 1)),
    status          TEXT NOT NULL CHECK (status IN ('draft', 'applied', 'partially_applied', 'superseded', 'cancelled')),
    operation_count INTEGER NOT NULL DEFAULT 0,
    collision_count INTEGER NOT NULL DEFAULT 0,
    created_at      TEXT NOT NULL,
    applied_at      TEXT
);

CREATE TABLE IF NOT EXISTS plan_operations (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    plan_id             INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
    sequence_no         INTEGER NOT NULL,
    op_kind             TEXT NOT NULL CHECK (op_kind IN ('create_directory', 'rename', 'move', 'copy')),
    media_item_id       INTEGER REFERENCES media_items(id) ON DELETE SET NULL,
    companion_file_id   INTEGER REFERENCES companion_files(id) ON DELETE SET NULL,
    destination_root_id INTEGER NOT NULL REFERENCES library_roots(id) ON DELETE RESTRICT,
    from_path           TEXT,
    to_path             TEXT NOT NULL,
    reason              TEXT NOT NULL,
    is_selected         INTEGER NOT NULL DEFAULT 1 CHECK (is_selected IN (0, 1)),
    collision_status    TEXT NOT NULL DEFAULT 'none' CHECK (collision_status IN ('none', 'collision', 'case_only_rename', 'outside_root', 'excluded')),
    collision_detail    TEXT,
    execution_status    TEXT NOT NULL DEFAULT 'pending' CHECK (execution_status IN ('pending', 'applied', 'skipped', 'failed')),
    error_message       TEXT,
    UNIQUE (plan_id, sequence_no)
);

CREATE INDEX IF NOT EXISTS idx_plan_operations_plan_id ON plan_operations (plan_id, sequence_no);

CREATE TABLE IF NOT EXISTS journal_batches (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    plan_id         INTEGER REFERENCES plans(id) ON DELETE SET NULL,
    mode            TEXT NOT NULL CHECK (mode IN ('move', 'copy', 'poster_download')),
    status          TEXT NOT NULL CHECK (status IN ('applied', 'partially_applied', 'undone', 'partially_undone')),
    entry_count     INTEGER NOT NULL DEFAULT 0,
    applied_at      TEXT NOT NULL,
    undone_at       TEXT
);

CREATE TABLE IF NOT EXISTS journal_entries (
    id                      INTEGER PRIMARY KEY AUTOINCREMENT,
    batch_id                INTEGER NOT NULL REFERENCES journal_batches(id) ON DELETE CASCADE,
    sequence_no             INTEGER NOT NULL,
    op_kind                 TEXT NOT NULL CHECK (op_kind IN ('create_directory', 'rename', 'move', 'copy', 'poster_download')),
    from_path               TEXT,
    to_path                 TEXT NOT NULL,
    was_cross_volume        INTEGER NOT NULL DEFAULT 0 CHECK (was_cross_volume IN (0, 1)),
    applied_dest_size       INTEGER,
    applied_dest_mtime_ns   INTEGER,
    undo_status             TEXT NOT NULL DEFAULT 'not_undone' CHECK (undo_status IN ('not_undone', 'undone', 'skipped_modified', 'skipped_occupied', 'skipped_missing', 'skipped_non_empty', 'skipped_copy', 'skipped_download', 'failed')),
    undo_detail             TEXT,
    created_at              TEXT NOT NULL,
    UNIQUE (batch_id, sequence_no)
);

CREATE INDEX IF NOT EXISTS idx_journal_entries_batch_id ON journal_entries (batch_id, sequence_no);

CREATE TABLE IF NOT EXISTS duplicate_groups (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    sha256          TEXT NOT NULL UNIQUE,
    file_size       INTEGER NOT NULL CHECK (file_size >= 0),
    member_count    INTEGER NOT NULL CHECK (member_count >= 2), -- Recomputed from active members post-trash; delete group when < 2 remain.
    detected_at     TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS duplicate_members (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    group_id        INTEGER NOT NULL REFERENCES duplicate_groups(id) ON DELETE CASCADE,
    media_item_id   INTEGER NOT NULL UNIQUE REFERENCES media_items(id) ON DELETE CASCADE,
    is_keeper       INTEGER NOT NULL DEFAULT 0 CHECK (is_keeper IN (0, 1)),
    keeper_reason   TEXT,
    member_status   TEXT NOT NULL DEFAULT 'active' CHECK (member_status IN ('active', 'trashed', 'missing')),
    trashed_at      TEXT
);

CREATE INDEX IF NOT EXISTS idx_duplicate_members_group_id ON duplicate_members (group_id);

CREATE TABLE IF NOT EXISTS activity_log (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    level       TEXT NOT NULL CHECK (level IN ('info', 'warning', 'error')),
    category    TEXT NOT NULL CHECK (category IN ('scan', 'probe', 'tmdb', 'plan', 'apply', 'undo', 'duplicate', 'trash', 'poster', 'system')),
    message     TEXT NOT NULL,
    detail      TEXT,
    created_at  TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_activity_log_created_at ON activity_log (created_at);
```

### Default Settings Seed
Insert on initial database creation with `INSERT OR IGNORE`:
- `('minimum_feature_size_bytes', '52428800', ...)` (`50 MiB`)
- `('write_tmdb_id', 'true', ...)`
- `('download_posters', 'false', ...)`
- `('default_apply_mode', 'move', ...)`

### Swift <-> SQL Enum & Naming Mappings
| Concept | Swift / UI Label | SQL Value |
|---|---|---|
| Review flag | `needs-review` (UI label) / `.needsReview` | `'needs_review'` |
| Library root role | `.tvShowsDestination` | `'tv_destination'` |
| Library root role | `.moviesDestination` | `'movies_destination'` |
| Plan / journal op | `.createDirectory` | `'create_directory'` |
| Journal op (Phase 5) | `.posterDownload` | `'poster_download'` |
| Undo skip (poster) | `.skippedDownload` | `'skipped_download'` |

---

## 10. macOS HIG Interface

### Structure & Visual Tone
- 3-column `NavigationSplitView`: **Sidebar | Sortable Table/List | Inspector**.
- System font, native Light and Dark mode, standard macOS Settings scene (`Cmd+,`).
- Design reference: closer to Finder and a careful file utility than a streaming app. No hero banners, no backdrops, no marketing copy.
- Copy is plain and short. Empty states state what is wrong and offer the single next action (for example: `"No folders configured."` + `Choose Folders`).

### First Launch
- No onboarding carousel.
- Present a single plain setup view asking for:
  1. Movies destination folder
  2. TV Shows destination folder
  3. One or more Source folders
  4. Optional TMDB API v3 key (shown from Phase 2 onward)
- Immediately run a read-only scan once folders are chosen.

### Sidebar (Phase-Gated)
Hide unfinished sections and actions completely — never render placeholder or disabled items for future phases:
- `Sources` (Phase 1+)
- `Movies` (Phase 1+)
- `TV Shows` (Phase 1+)
- `Needs review` (Phase 1+)
- `Plan` (Phase 3+)
- `Duplicates` (Phase 4+)
- `Activity` (Phase 1+)

### Primary Views
- **Main File List (`Table`):** Sortable columns for type/classification, parsed title, year, proposed path, and confidence/review status. Shows `"packed — not renamed"` badge for archives/disk images and a one-line `ffprobe` install hint when `ffprobe` is missing.
- **Inspector:** Shows current path, proposed path, TMDB match (Phase 2+), resolution, duration, file size, hash status (Phase 4+), and only those actions implemented in the current phase (e.g. Reveal in Finder; Pin TMDB ID in Phase 2+).
- **Needs Review:** Displays flagged items (`needs-review`), and from Phase 2+ shows TMDB candidate cards with `w185` poster thumbnail, title, year, overview, Accept, and manual search/pin.
- **Plan (Phase 3+):** Diff view listing `createDirectory`, `rename`, `move`, and `copy` rows with reasons and collisions. **Dry-run** is the default button state. Applying is explicit via `Apply Selected` / `Apply All`. Includes `Undo Last Apply`.
- **Activity:** Shows chronological `activity_log` entries (scan, probe, TMDB, plan, apply, undo, duplicate, trash, poster). From Phase 3+, also exposes `Undo Last Apply` for the most recent undoable batch.
- **Duplicates (Phase 4+):** Lists byte-identical groups with streaming SHA-256 progress and Cancel button, recommended keeper (user-adjustable), and `"Move others to Trash"`. Clicking it opens a confirmation sheet listing every path to trash and requiring typed confirmation of the exact integer count.
- **Settings (`Cmd+,`):** Configured folders (Movies destination, TV Shows destination, Sources), minimum feature size (default `50 MiB` = `52_428_800` bytes), default apply mode (`move` vs `copy`, Phase 3+), plus phase-gated TMDB API key + `writeTMDBID` toggle (Phase 2+) and `downloadPosters` toggle (Phase 5).

---

## 11. Acceptance Criteria / Definition of Done

- **Parser & classifier:** All 10 mandatory parser fixtures plus numeric titles, yearless movie, inline/subfolder extras, camera clip, ignore/pruning rules, packed archive status, non-video media detection, and missing/mocked `ffprobe` behaviour pass automated tests.
- **Path builder:** Component sanitisation (`:` -> `" - "` with orphan leading/trailing separator trimming, control chars and `/` dropped, case/spaces preserved), movie `{tmdb-id}` on folder and file, TV `{tmdb-id}` on show folder only, editions (single cut vs multi-cut), split parts, version disambiguation (movies and TV episodes), single-version inline extras vs multi-version subfolder extras, `Season NN` / `Season 00`, lowercase `s01e01` / `s02e18-e19`, daily shows, omitted unconfirmed episode titles, and subtitle language codes (preserving `forced`/`sdh`/`hi`/`cc`, `und` fallback) pass tests.
- **TMDB & network security:** Allowlist rejects every non-HTTPS URL, non-TMDB host, and disallowed redirect; Keychain-only key storage and `NSURLErrorFailingURLStringErrorKey` redaction verified; SQLite cache hits/TTL expiry, `429 Retry-After` throttling, auto-accept vs review queue, pinned match precedence, and missing-key degradation pass tests.
- **Organiser & Undo (temp directories only):** Dry-run writes zero bytes; same-volume move, simulated cross-volume copy + size verify (including failure leaving source intact), collision skip without overwrite, case-only same-inode rename, destination-root containment (`..` and symlink escape rejected), `source == destination` idempotency, Undo reverse replay removing empty dirs only, and Undo skipping modified/occupied files as well as leaving `copy` and `poster_download` files in place (`'skipped_copy'` / `'skipped_download'`) pass tests.
- **Duplicates & Trash (temp directories only):** 3-stage streaming SHA-256 funnel (including `<= 16 MiB` and `> 16 MiB` files differing only in the middle), cancellation, version exclusion (`1080p` vs `2160p`), keeper priority, typed-count confirmation, at-least-one-keeper invariant, and Trash-only deletion (`NSWorkspace.shared.recycle(_:completionHandler:)` / `FileManager.trashItem`, never `rm` or unverified `removeItem`) pass tests.
- **Posters (Phase 5):** Off by default, `image.tmdb.org` only, never overwrites existing `poster.jpg`, skips unconfirmed items, journals creation with `op_kind = 'poster_download'` (left in place on Undo as `'skipped_download'`).
- **Build & launch:** `swift test` passes with 0 failures across `ShelfCoreTests`; macOS app builds targeting macOS 14.0+ (App Sandbox disabled by default so `/opt/homebrew/bin/ffprobe` runs via `Process`) and launches cleanly with no placeholder buttons and persistent security-scoped bookmarks.
- **Documentation (`README.md`):** Documents how to build and run tests, where the TMDB API v3 key is stored (Settings -> macOS Keychain), the dry-run default guarantee, and that deletion happens only from the Duplicates view via macOS Trash.
