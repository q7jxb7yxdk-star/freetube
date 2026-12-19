# FreeTube Technical Documentation

## System overview

FreeTube is a SwiftUI iPhone and iPad client that talks directly to YouTube, YouTube Music, media hosts, and GitHub's yt-dlp release service. Files already saved on the device can be opened offline. The normal runtime has five tabs: Search, Library, Link, Downloads, and Settings. Signed-out users keep the tab shell, and Library presents sign-in when needed.

| Status | Meaning and evidence |
|---|---|
| **Implemented** | Source is present and connected to a normal runtime entry point. Examples include video streaming, saved media playback, and account thumbnail progress. |
| **Test-covered** | A corresponding automated test exists. The iOS app has no identified automated test target. The DEBUG JavaScriptCore smoke check and separate portal tests are described under [Testing](#testing). |
| **Externally unverified** | Live provider access, login, history writes, package and artifact availability, device playback, background behavior, signing, and distribution require external verification. |
| **Experimental / Inactive** | Source exists outside the normal usage path. Examples include `PlaybackResolver`, `StreamURLCache`, and the standalone `SubscriptionsScreen`. |
| **Planned / Not implemented** | A feature has only a proposed extension or stub. The standalone subscription video feed's fetch path is an example. |

## Architecture

[`FreeTubeApp`](FreeTube/FreeTube/FreeTubeApp.swift) is the composition root. It keeps an [`AppEnvironment`](FreeTube/FreeTube/App/AppEnvironment.swift) in scene state, injects its `PlayerStateManager` and the SwiftData container, and builds [`RootView`](FreeTube/FreeTube/App/RootView.swift). The environment configures the audio session and remote commands, restores the background transfer session, and starts a nonblocking yt-dlp freshness check. The UIKit app delegate forwards background URL session completion handling. Root bootstraps authentication and forwards scene activity to the player and account thumbnail progress cache.

Observable feature view models hold view-facing loading, result, continuation, and error state. They call service adapters that translate provider responses into app models. SwiftUI views render those models and share `PlayerStateManager` across the mini-player and expanded player. Core components also use explicit shared instances such as `SessionManager`, `DownloadManager`, and `MusicDownloadManager`. Some service constructors accept alternate clients, including an anonymous playback client. SwiftData access is split between the UI context and a history writer actor.

## Project structure

| Location | Responsibility |
|---|---|
| [App](FreeTube/FreeTube/App) | Scene composition support, tabs, popup and mini-player presentation, and keyboard commands. |
| [Core/Auth](FreeTube/FreeTube/Core/Auth) | Login coordination, cookie selection, Keychain persistence, session state, and local subscription reconciliation. |
| [Core/Networking](FreeTube/FreeTube/Core/Networking) | YouTubeKit services, raw provider adapters, parsing, watch reporting, and yt-dlp normalization. |
| [Core/Models](FreeTube/FreeTube/Core/Models) | App-facing video, channel, playlist, comment, media-format, preference, and error types. |
| [Core/Player](FreeTube/FreeTube/Core/Player) | Playback and queue state, VLCKit and AVFoundation adapters, HLS playlist loading, and system media controls. |
| [Core/Download](FreeTube/FreeTube/Core/Download) | Video, music, and Link transfer paths, progress, embedded extractor updates, and the background session delegate. |
| [Core/Persistence](FreeTube/FreeTube/Core/Persistence) | SwiftData schema and writer, media file discovery, file metadata, and download cache maintenance. |
| [Core/Python](FreeTube/FreeTube/Core/Python) and [Core/JavaScript](FreeTube/FreeTube/Core/JavaScript) | CPython initialization, PythonKit interop, JavaScriptCore bridge, and bundled extractor solver resources. |
| [Features](FreeTube/FreeTube/Features) and [UI](FreeTube/FreeTube/UI) | Feature screens and view models, player surfaces, cards, rows, and shared interaction controls. |
| [distribution-portal](distribution-portal/README.md) | Separate Cloudflare Pages project for device registration and Ad Hoc app distribution. |

## Data flow

### Catalog, search, and account

- **Home and search.** `HomeScreen` owns the Search tab. `HomeService` first requests the provider home feed and can run five category queries concurrently as a live fallback. `SearchViewModel` debounces YouTube autocomplete by 250 ms, handles separate result modes, and loads YouTube continuation pages. Recent queries are stored in SwiftData and de-duplicated by exact query. Restricted mode selects the restricted initial YouTube request and suppresses Music browse and search. Subsequent YouTube pages use the generic provider continuation.
- **Music.** `MusicSearchService` uses a guest YouTube Music request. `MusicHomeService` can first try the signed-in session and then use guest requests. Its parser maps supported shelves and collections into view models. Browse limits pagination and can try a supplemental Hong Kong locale. Results and supported collection types depend on the provider payload.
- **Channel and playlists.** `ChannelService` resolves Videos, Shorts, Live, and Playlists concurrently after the base channel request. A per-service actor retains provider continuation state. An empty Videos result can trigger `ChannelVideosFallbackService`, which decodes legacy video renderers and lockup view models from a separate browse request and tracks its own cursor. Playlist services map metadata, rows, continuation and editing responses. Channel or playlist image and progress fields remain optional when the provider omits them.
- **Watch Later.** `PlaylistScreen` adds row actions for the signed-in user's `WL` playlist. `PlaylistService` maps YouTube's playlist-entry IDs from the initial and continuation responses. `PlaylistViewModel` uses these IDs for adjacent moves and reloads the loaded range with fresh continuation tokens after a successful move or removal. Playback started from the list uses the order shown. Download and link sharing use the shared download action and system share sheet.
- **Login and account.** `LoginWebView` uses a nonpersistent WebKit store. `LoginCoordinator` captures the required cookie set after navigation back to YouTube. `CookieStore` prefers the YouTube-scoped copy of duplicate cookie names and serializes the set for Keychain and client injection. `SessionManager` restores and clears it on bootstrap and sign-out. Library loads account data and subscribed channels. Comments and supported video actions are reachable from player UI.
- **History.** The Library History screen displays account rows and has a signed-out prompt. Tapping a row passes its YouTube position to `PlayerStateManager`. For videos on demand, the player checks the position against the loaded media duration, using the listed duration when the media duration is unavailable. A missing or out-of-range position falls back to a valid position saved on the device, then to the beginning. The player logs the requested, selected, and actual positions. On iPad, build `20261217` resumed from a device position of 805.735 seconds when the account supplied 1,363 seconds for a 1,362.640-second stream. Playback from Home and Search can look through up to two account history pages with a three-second deadline. Thumbnail overlays use a valid supplied history position or a video’s account position, then fall back to cached account progress by video ID. `AccountThumbnailProgress` limits refresh to two pages, allows one request at a time, cools down for five minutes after success or one minute after failure, and resets on session changes. Eligible signed-in playback can report watch time if the Settings toggle is enabled.
- **History removal.** `HistoryService` maps YouTube's per-entry removal tokens for videos and Shorts on both initial and continuation pages. The row menu and swipe action share the same removal path. `HistoryViewModel` waits for YouTube to confirm the request before removing the entry and filters it out of stale pages. A missing token or rejected request keeps the entry visible and shows an error. Downloads and locally stored resume positions are independent of account history removal.

### Video and music playback

`PlayerStateManager` uses a supplied file or completed video download when available. Otherwise it resolves compatible streams from iOS and TVHTML5 YouTubeKit responses, YouTubeKit formats, and visionOS/default yt-dlp probes. The probe client names describe provider request profiles. The app's build target remains iOS/iPadOS. Normal video playback uses VLCKit, with native AVFoundation paths for AirPlay handoff and supported HLS preparation. Mini and expanded surfaces share player state and coordinate video surface ownership.

Video-on-demand and high-quality live playback compare concurrent lookups. For local on-demand playback at **Highest**, the player can preload and validate a master that offers 2160p. Once it can build a playable 2160p variant from that master, VLCKit can start preparing it while other lookups finish. If that attempt fails, the player uses the collected sources and retains the resume target. Other candidates are ranked by the selected cap and known or advertised resolution. Separate video and AAC audio can be paired for VLCKit, with retry slots reserved for available 1080p and 720p candidates. Before accepting a 360p fallback, **Highest** can retry the visionOS HLS lookup once per open with a four-second wait limit. Other live quality selections try HLS masters before capped fixed streams.

For the first 2160p HLS attempt on the restricted **Highest** path, the playback-track preparation limit is ten seconds instead of six. The seek and buffer checks use a separate four-second limit, or eight seconds for buffered recovery. Playback-state handoff has its own two-second limit. A failed start at a saved nonzero position can retry from the beginning. The player preserves position across supported route and quality changes, and its background/foreground recovery can stage and verify a replacement player.

`VLCKitSurface` requires the current viewport size to hold for at least 120 milliseconds before VLCKit starts or hands off video. The normal video handoff allows up to two seconds for this check after the expected play or pause state is reached. The drawable fits the VLC window to its current bounds when the window attaches and synchronizes its layout again before handoff. VLC continues to determine video placement and aspect ratio.

Music uses AVFoundation for saved audio first, then guest TVHTML5 AAC candidates and default/visionOS yt-dlp probes. The music queue owns track selection, shuffled order and repeat separately from the video queue. Video recommendations can populate Up Next after playback starts. Eligible video playback samples positions for local resume and optional watch reporting independently of stream resolution.

`PlayerStateManager` updates `playbackCompletionID` when VLCKit or AVPlayer reaches the end of the current item. `FullScreenPlayer` handles the event while the expanded player is open in an active landscape layout. On iPad, it shows the standard player layout if playback has stopped, and iPadOS continues to manage the window orientation. The player resumes its size-based layout when playback starts again or the player closes. On iPhone, the player requests portrait through UIKit when the hosting window scene is in landscape and logs any rejection. The player stays open, and queue advancement follows its existing rules. The standard layout transition was observed on iPad. The iPhone test log contained no rotation rejection, and the resulting window orientation was not recorded.

### Downloads and link extraction

- **YouTube video download.** `DownloadManager.ensureDownloaded` reuses a completed file or joins an in-flight task for the same video ID. It probes through `YtDlpInfoService`, selects eligible direct HTTPS tracks by preference, and transfers video and audio in separate stages. Range requests validate HTTP 206, `Content-Range`, and byte counts. Temporary ranges are appended in order before serialized FFmpeg muxing. The manager checks output size, publishes completion, attaches metadata, and requests a rescan and cache-budget enforcement.
- **YouTube Music download.** `MusicDownloadManager` de-duplicates jobs, can reuse a recently played HLS candidate, and tries eligible audio candidates. `MusicHLSDownload` handles supported playlists and ordered segment assembly. FFmpeg handles supported fallback transfers and remuxing. The manager checks the saved file's audio track and duration, commits through `MusicDownloadStore`, and can backfill artwork and duration.
- **Link.** `FetchViewModel` trims the input and adds HTTPS when an HTTP scheme is absent. `YtDlpInfoService` extracts metadata and maps usable formats to `RemoteMedia` and `RemoteFormat`. `URLDownloadManager` transfers selected progressive or separate tracks, or delegates supported manifest and conversion paths to FFmpeg. Recents track source URL and optional completed filename. The Downloads screen can open the resulting local media.
- **Runtime updater.** `YtDlpUpdater` checks when the last recorded refresh is at least seven days old or missing, and supports a manual check. `YtDlpModule` checks GitHub release metadata, validates the downloaded archive digest and layout, and stages accepted versions under Application Support. It can fall back to the bundled release after an updated module fails loading. This is separate from changing the build's bundled pin.

## Core components

| Component | Interface and ownership |
|---|---|
| `YouTubeKitClient` and service family | Wrap provider request models in domain-facing operations. `Mappers` converts response items into app models, including optional thumbnail progress. Some music, channel fallback, and watch-reporting requests use direct HTTP adapters. |
| `PlayerStateManager`, `QueueManager`, and `VLCKitPlayback` | Own current item, engine selection, timing, routes, and queue state. Audio session, lock-screen metadata, and remote commands bridge system playback controls. HLS loaders prepare selectable variants for the active engine. |
| `DownloadManager`, `MusicDownloadManager`, and `URLDownloadManager` | Accept app video, music track, or probed link formats. Own transfer lifecycles and report observable progress. Each path hands completed output to its corresponding storage layer. |
| `PythonRunner`, `EmbeddedPython`, and `YtDlpInfoService` | Queue high- and low-priority interpreter work, acquire CPython's GIL around synchronous operations, and convert extraction results into Swift values. |
| `PythonJSBridge`, `JSEvaluator`, and `EJSResources` | Supply an in-process JavaScriptCore runtime and verify the EJS solver shipped inside the active yt-dlp archive. |
| `FFmpegRunner` | Serializes in-process FFmpeg jobs from video, music, and Link workflows. Its task chain prevents overlapping native calls even while async callers await results. |
| `BackgroundDownloadCoordinator` | Creates a background session and handles app delegate callbacks. Startup restoration is wired. The primary video, Music, and Link transfer entry points use their own transfer mechanisms, so end-to-end background completion for those paths is unverified. |

## Data models and state

| Boundary | Storage and lifecycle |
|---|---|
| Catalog and media formats | `Video`, `Channel`, `Playlist`, and `Comment` are app-facing models. `VideoInfo` and `VideoFormat` represent video detail and provider playback candidates. `RemoteMedia` and `RemoteFormat` normalize extractor results and carry transient transfer inputs. |
| Playback and transfer state | Player state and queues are in memory. Download managers publish snapshots and progress. The active player retains candidate URLs and can check stream expiry during recovery. The standalone `StreamURLCache` actor has a 30-minute TTL and no observed runtime caller. |
| SwiftData | `WatchHistoryEntry`, `FavoriteVideo`, `FavoritePlaylist`, and `SearchHistoryEntry` share the local `ModelContainer`. `PersistenceWriter` serializes watch-history writes. Views and other callers also write through the main context. The repository declares no versioned migration plan. Container initialization failure is fatal. |
| Downloaded video and Link files | `DownloadsStore` scans media in Documents and reads extended attributes for metadata. It can fall back to file or media properties when metadata is absent. Legacy migration tries to move entries from `Documents/Downloads` into Documents and remove the legacy folder. Link recents keep the original source URL and a relative completed filename in preferences. |
| Music files and playlists | `MusicDownloadStore` keeps downloaded audio, JSON metadata, and optional artwork in Application Support. `MusicPlaylistStore` persists playlists as JSON with atomic writes and rejects changes after an unreadable existing file. Local playlists de-duplicate by track ID. |
| Preferences and sessions | UserDefaults stores preferences, search restrictions, link recents, updater timestamps, and the subscription registry. Quality values can fall back to legacy keys. Keychain holds the account cookie header with device-only accessibility. Session state and thumbnail progress remain in memory. No explicit cloud synchronization is configured. |

## Important logic

- **Playback ranking.** HLS masters can contribute advertised resolutions. Fixed streams with a known height must fit the selected cap. Candidate ranking considers reported dimensions and attempts a bounded subset. AirPlay uses its own native preparation, so an engine that plays a source locally does not establish external-route compatibility.
- **Parallel range transfer.** `DownloadManager` bounds parallel fragments to 1–16. Transient responses (429, 500, 502, 503, 504) and selected network failures allow up to three attempts per range with one- and two-second delays. A 401 or 403 triggers one fresh probe for that track and a matching format. When audio fails after video has completed, the existing video track in the attempt workspace survives the audio retry.
- **Storage and capacity.** The video cache budget uses byte thresholds and removes older files when over budget. Default is unlimited and Music has a separate store. Link recents are capped at 20. Media metadata depends on the file and its extended attributes. The Downloads list can reconstruct some metadata after an attribute is missing.
- **Thumbnail progress.** The account cache keeps the first valid entry for each video ID, uses the earlier page on duplicates, and ignores live items or missing or invalid timing. It divides the saved position by the duration and caps the result at 1.
- **Watch reporting.** A report sequence snapshots the signed-in session, waits for predecessor reporting where required, and discards sends after a session change. Tracking destinations must pass endpoint validation. Report acceptance is provider-dependent and local resume remains independently stored.
- **Native interoperability.** CPython calls run via a serial utility worker with GIL ownership for the operation. Python objects stay inside that boundary. FFmpeg runs in process rather than relying on a companion executable. The Swift code owns the mux and transcode steps.

## External dependencies

| Dependency | Version or pin | Role |
|---|---|---|
| YouTubeKit | `main` at `6532af39da4c1612b0a1af603792419d8fb0e67f` | Required build dependency for unofficial YouTube web and player interfaces. No Google YouTube Data API integration. |
| VLCKit | `56354b86dcb3a2d0900f9d70fb9a5f725211260d` | Required video playback engine. |
| Kingfisher | `8.17.1` | Required image fetching and caching. |
| LNPopupUI and SwimplyPlayIndicator | `4.0.6` and `1.2.0` | Required popup presentation and playing indicator. The lockfile also pins the LNPopupUI transitive packages. |
| PythonKit and CPython | Vendored PythonKit `v1.0` with local patches, CPython `3.15.2` iOS XCFramework | Required embedded extraction runtime. The preparation script validates the Python archive checksum. |
| yt-dlp and yt-dlp-ejs | Bundled yt-dlp `2026.12.12` with EJS `0.9.0` | Required extraction runtime and JavaScript solver resources from the same official archive. |
| FFmpeg-iOS-Lame and FFmpeg-iOS-Support | Local package based on `0.0.6-b20230730-000000` with binaries based on `v0.0.6-b20230416-184420`, support package `0.0.2` | Required native FFmpeg support. Local arm64 rebuild provenance and exported notices are documented with the package. |

See the [SwiftPM lockfile](FreeTube/FreeTube.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved), [PythonKit provenance](FreeTube/Vendor/PythonKit/UPSTREAM.md), and [FFmpeg provenance](FreeTube/Vendor/FFmpeg-iOS-Lame/UPSTREAM.md).

The bundled updater and in-app updater verify the release checksum, Python compatibility, and the bundled EJS version and solver hashes. The app also checks JavaScript syntax before staging and verifies both packages at activation. **Update now** stages the verified archive for the next app launch. A failed activation tries the previous cached pair, then the bundled pair when available. Updating the checkout changes the archive shipped by the next build. An EJS-only upstream release is picked up once an official yt-dlp archive includes it.

Apple frameworks include SwiftUI, SwiftData, UIKit, AVFoundation, AVKit, MediaPlayer, WebKit, Security, JavaScriptCore, Network, and OSLog. YouTube catalog, Music, playback, and account integrations use provider-facing web interfaces. GitHub release metadata and Python distribution downloads are upstream artifact channels. Compatibility with those services is externally unverified.

## Configuration

- The [Xcode project](FreeTube/FreeTube.xcodeproj/project.pbxproj) defines Debug and Release, the `FreeTube` app target, and the macOS host aggregate target `Update Built-in yt-dlp`. The updater has a committed shared scheme. Xcode derives the app scheme from the app target. Target settings override the project-level iOS 17.0 value with 27.0. The target uses Swift 5 language mode and main-actor default isolation. The arm64 device and arm64/x86_64 simulator Python slices are selected by the build script.
- The app uses automatic development signing with a checked-in team selection. Contributors use their own team and provisioning for device installs. The [Info.plist](FreeTube/FreeTube/Info.plist) declares background audio and fetch modes plus file sharing. The build settings contribute a camera usage string. A usage string or background mode alone gives no evidence of an active feature. No custom entitlement file or `BGTaskSchedulerPermittedIdentifiers` declaration was found.
- User-facing options include Wi-Fi and cellular stream quality, download quality, the cellular download gate, autoplay, download cache budget, parallel fragments, restricted search, watch-history sync, and optional file logging. The app scene forces dark appearance. The stored appearance preference has no active scene-level effect.
- No app environment file, backend configuration, or developer API key is required. The embed phase uses Xcode-provided variables to choose the platform slice and bundle destination, construct native extension frameworks, and sign them when build signing is enabled. See [embed-python.sh](FreeTube/Scripts/embed-python.sh) and [PythonModules.xcfilelist](FreeTube/Scripts/PythonModules.xcfilelist).

## Error handling and logging

`YouTubeServiceError`, transfer-specific errors, and `ErrorState` represent catalog, auth, and transfer failures. Feature screens use empty/error states and error toasts, and the player exposes an explicit failed state. Some video-info failures are classified by provider text, which can invalidate a session even when the provider gives little detail. Signing in again restores a valid cookie path when the provider accepts the login.

The player cancels superseded work and uses item/engine identity checks before applying async results. Transfers use task cancellation and attempt-scoped staging. Video download cleans its workspace after the attempt, keeps completed tracks during an eligible track-level retry, and publishes a terminal result only after mux and output checks. Music uses attempt identifiers when publishing progress and verifies audio before saving. Python work already running synchronously may delay cancellation until the interpreter returns.

OSLog categories capture service and playback diagnostics. Optional file logging is off by default. `LogFileWriter` polls unified logs every five seconds, writes to `Documents/Logs`, and supports export and deletion. Some diagnostics mark search queries, file paths, or HLS request URLs public. Review exported logs as potentially sensitive.

For 4K HLS with Diagnostics enabled, `masterRequest` links the master HTTP timing to the VLC attempt ID. That attempt identifies opening milestones, categorized VLC events, seek timing, and state handoff. Logs can show when data arrives, tracks appear, buffers fill, and decoding or frame output begins. A slow or failed preparation without a specific VLC network error can trigger bounded independent requests for identifiable child playlists and initial media. These run after stream selection and record their own HTTP status and timing. The 4K diagnostic fields omit signed media URLs and credentials.

With Diagnostics enabled, `VLCKit video viewport` records the container, drawable, and available render output sizes at startup and handoff. It records a separate entry if the handoff times out waiting for a stable viewport.

## Ad Hoc distribution portal

Administrators can set, edit, clear, and search an optional user name on a device record. The public device status response exposes the device name and registration status while the user name appears in the admin API. The portal's D1 schema requires [migration 0003](distribution-portal/migrations/0003_device_user_name.sql) for the new field. See the [portal deployment guide](distribution-portal/docs/deployment.md) for the migration workflow.

## Security and privacy

- Login runs in an ephemeral WebKit store. Only the required account cookie set is used to start the session, and Keychain storage uses `AfterFirstUnlockThisDeviceOnly`. If writing Keychain fails, the in-memory sign-in can still work for the current process. Device-local SwiftData, settings, and downloads use platform storage. No additional app-level database encryption policy is declared.
- Watch reporting uses an ephemeral URL session with validated HTTPS tracking endpoints and redirects disabled. Direct video downloads enforce HTTPS redirects. Music HLS validates allowed hosts and HTTPS for segments and redirects. The Link path also accepts explicitly entered HTTP sources. No app-wide certificate pinning or guarantee about third-party endpoints follows from those checks.
- Signed media candidates should stay in memory. Link recents persist the user-submitted source URL and associated metadata, which can itself contain sensitive query parameters. The app enables document file sharing. File logging and log export can expose diagnostics listed above.
- The repository does not establish CloudKit sync, App Attest, APNs, or a telemetry SDK. Keychain behavior, provider cookie acceptance, device permissions, and privacy behavior of dependencies were not exercised in this task.

## Testing

The iOS app has no identified XCTest or Swift Testing target. In a Debug build, `AppEnvironment.runJavaScriptCoreSmokeTest()` runs four startup cases covering arithmetic, an IIFE, array and bitwise operations, and exception capture. It reports outcomes through OSLog and requires running the app. The separate portal has local unit and integration tests. See the [portal development guide](distribution-portal/README.md#本機開發).

**Development commands.** From the checkout root:

```bash
bash -n FreeTube/Scripts/prepare-python.sh
bash -n FreeTube/Scripts/embed-python.sh
python3 FreeTube/Scripts/update-dependencies.py --check
```

The dependency check requires network access and can report GitHub rate-limit guidance. The separate `--apply` mode can write pins, invoke Xcode package resolution, and refresh the bundled yt-dlp release. `--vlckit-sha <full-commit-sha>` requests a specific VLCKit revision with `--apply`. The `--update-pythonkit` mode handles the reviewed v0.5.1-to-v1.0 upgrade, and this checkout already records v1.0. `translate_catalog.py` is a catalog writer. The catalog includes English, Spanish, Russian, French, German, and some Traditional Chinese translations. Translation coverage and shipping locales were not runtime-verified.

Signed-in changes to Watch Later and History require manual verification against YouTube. Check Watch Later order after reopening the playlist and exercise both History removal entry points with videos and Shorts.

For 4K startup verification, open the same video at the same saved position on iPhone and iPad with **Highest** selected. Compare tap-to-play time, the actual resolution and resume position, and whether a failed 4K attempt preserves the target while trying lower resolutions. Device logs confirmed 2160p playback after the longer preparation limit. The additional opening diagnostics and early 4K selection still need on-device timing measurements.

To verify startup layout on iPad and iPhone, rotate repeatedly between portrait and landscape while **Preparing…** is visible. Check that the first visible frame fits the final viewport and that the mini-player and expanded player still exchange the video surface when opened or collapsed. The rotation change still needs device verification.

## Known limitations and technical debt

- `PlaybackResolver`, `StreamURLCache`, the standalone `ContentView`, `AccountScreen`, `VideoDetailScreen`, and standalone subscription video feed have no observed normal runtime call site. Related active functions such as comments and subscribed-channel browsing live elsewhere.
- Provider parsing is sensitive to renderer changes and partial responses. Proof-of-Origin requirements, signature changes, region restrictions, service rate limits, expired signed URLs, and account expiry can prevent playback or downloads. A successful probe does not guarantee media transfer or decode.
- The legacy Downloads migration discards individual move errors before attempting to remove the old folder. A destination collision can therefore discard the legacy copy. No automated migration test was found.
- Apple-platform runtime behavior remains externally unverified, including AirPlay, PiP, background audio, app relaunch during transfers, and Designed for iPad on Mac. The repo contains no separate macOS target, CarPlay implementation, or Google Cast integration.
- `CLAUDE.md` and [INTEGRATION.md](FreeTube/FreeTube/INTEGRATION.md) contain historical implementation and scaffold references that predate the current target, runtime, and wiring. Use the project file, lockfile, and source call sites to check implementation claims.

## Design decisions

- Treat playback and offline retention as separate paths. Reusing local media lowers repeat network use. Streaming remains available without creating an offline file, while the downloader can enforce its own quality and validation rules.
- Keep the user-facing model independent of YouTubeKit renderer types and yt-dlp Python objects. Providers can return partial results and change response shapes, so mapping and continuation logic live at adapter boundaries.
- Use a serial interpreter queue and serialize native FFmpeg calls to protect shared runtime state. This bounds concurrency at the cost of queueing delay when probes and transfers compete.
- Reject inconsistent byte ranges and unsupported watch-report destinations before continuing. Keep account cookie state in Keychain and use session identity checks before sending watch reports.

## Future development

These are recommended extension points and are **not implemented** as part of this documentation task.

- Add parser fixtures and offline tests for provider decoding, player candidate ranking, range validation, and storage migration. Keep fixture inputs free of account data and use service boundaries to inject them.
- Complete or retire the standalone subscription-feed pathway.
- If persistent transfer recovery is added, define a durable job model and reattach it through `BackgroundDownloadCoordinator`. Keep media validation, staged output, and UI state transitions in their current ownership boundaries.
