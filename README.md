# FreeTube

FreeTube is a native SwiftUI client for browsing and playing YouTube videos and YouTube Music on iPhone and iPad. It also saves compatible media for offline playback and can probe media links through an embedded yt-dlp runtime. This repository targets personal and educational use, including local installs and internal TestFlight distribution. Use it in accordance with applicable site terms and copyright law.

## Features

- **Implemented** — Browse the YouTube home feed, search across videos, playlists, and channels, and switch to YouTube Music for music search and discovery. Recent searches are stored locally.
- **Implemented** — Play local files or supported streams through a shared mini-player and expanded player. Playback supports queues, resume positions, and route-dependent controls. Music has its own queue, shuffle, repeat, local playlists, and offline audio.
- **Implemented** — For on-demand video, **Highest** can start a verified 2160p HLS stream as soon as it is available. When higher resolutions fail, the player tries available lower resolutions and retains the requested resume position while switching candidates.
- **Implemented** — If the screen rotates while a video is preparing, VLCKit waits for the player layout to settle before presenting the video.
- **Implemented** — After landscape full-screen playback ends, iPad returns to the standard player layout with playback controls and the selected panel. On iPhone, the expanded player stays open and asks iOS to return the window to portrait.
- **Implemented, optional sign-in** — Sign in from Library to access account history, playlists, liked videos, Watch Later, subscribed channels, and supported engagement actions. A Google Cloud API key is unnecessary.
- **Implemented, optional sign-in** — In **Watch later**, use a video's **•••** menu to move it up or down, remove it from the playlist, download it, or share its YouTube link. In **Watch history**, tap a video to resume. If YouTube's position is missing or at or beyond the end, FreeTube uses any valid position saved on the device. Use **••• → Remove from watch history** or swipe left to remove an entry from your YouTube history.
- **Implemented** — Save eligible YouTube videos and music tracks for offline use. The Link tab probes a pasted URL, presents detected formats, and can transfer or convert eligible audio and video.
- **Externally unverified** — Live provider responses, account actions, media availability, AirPlay, Picture in Picture, and background behavior depend on the service, content, and device. See the [technical documentation](TECHNICAL_DOCUMENTATION.md) for the status of inactive and unfinished paths.

![FreeTube search and recent queries](screenshots/01_search_recent_dark_gentleman.jpg) ![FreeTube saved downloads](screenshots/13_downloads_saved_videos.jpg)

These screenshots illustrate earlier app screens and may differ from the current build.

## Requirements

| Item | Repository requirement |
|---|---|
| App platform | iPhone and iPad. The FreeTube target sets iOS/iPadOS **27.0** in Debug and Release. The project also enables the Designed for iPhone/iPad option on compatible Macs. |
| Apple tooling | Xcode with the iOS 27 SDK and SwiftPM. The project records an Xcode 27.3 upgrade check and uses Swift 5 language mode. The vendored PythonKit manifest declares Swift tools 6.0. The repository does not pin an exact Xcode installation or build-host macOS version. |
| Host utilities | Bash, Python 3, curl, shasum, tar, and rsync for asset preparation. The build phase also uses Xcode-provided tooling. The host Python version is unspecified. |
| Embedded runtime | CPython **3.15.2** and the bundled yt-dlp **2026.12.12** archive, which includes EJS **0.9.0**. See the [yt-dlp version record](FreeTube/Vendor/yt-dlp.json). |
| Packages | Xcode SwiftPM resolves the [committed pins](FreeTube/FreeTube.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved). The project also references vendored PythonKit and FFmpeg packages. |
| Network and account | Initial setup needs access to upstream artifacts. Live features need provider access. Google sign-in is optional and applies to account features. |

## Setup and run

1. Clone this repository using its Git remote and open a shell at the checkout root.
2. Prepare the pinned Python and yt-dlp assets, then open the Xcode project.

   ```bash
   bash FreeTube/Scripts/prepare-python.sh
   open FreeTube/FreeTube.xcodeproj
   ```

   Preparation verifies SHA-256 and places the generated assets under `FreeTube/Vendor/`. Keep the committed SwiftPM lockfile and let Xcode resolve its pinned dependencies.

   If Xcode reports several `Missing package product` errors at once, check the latest **Resolve Packages** report for the underlying error. If a later report succeeds, retry the build.

3. Select the **FreeTube** app scheme and use **Product → Run** on an iOS 27 or later simulator or supported device. Choose your own signing team in **Signing & Capabilities** for device builds. A compatible Mac can run the iPad app if Xcode offers that destination. The checkout contains one app target and no separate native macOS target.
4. Open **Search** for live browsing. Use **Library** to sign in if you need account features. **Downloads** and the local music library can open previously saved files offline. A fresh installation requires a connection to fetch content. The app has no bundled demo catalog or backend to start.

The source declares no app environment file or developer-supplied provider API key. Account credentials are entered in the Google sign-in web view. Device signing uses Xcode and your provisioning setup.

To compile for the simulator from the checkout root after preparing the assets, use the app scheme below. Use Xcode's **Product → Run** to launch the app on a specific destination.

```bash
xcodebuild -project FreeTube/FreeTube.xcodeproj -scheme FreeTube -configuration Debug -destination 'generic/platform=iOS Simulator' -onlyUsePackageVersionsFromResolvedFile build
```

## Project structure

| Path | Role |
|---|---|
| [FreeTube/FreeTube.xcodeproj](FreeTube/FreeTube.xcodeproj) | App and maintenance targets, package references, and the committed updater scheme. |
| [FreeTube/FreeTube](FreeTube/FreeTube) | SwiftUI entry point, feature screens, shared UI, core services, and resources. |
| [FreeTube/Scripts](FreeTube/Scripts) | Prepare and embed the Python runtime, check dependency versions, and update bundled yt-dlp. |
| [FreeTube/Vendor](FreeTube/Vendor) | Local packages, artifact provenance, and the yt-dlp pin. |
| [distribution-portal](distribution-portal/README.md) | Separate portal for device registration and Ad Hoc app distribution. |

## Development

Run commands from the checkout root. The first command resolves the app's committed package versions. The dependency check queries upstream and reports candidates.

```bash
xcodebuild -resolvePackageDependencies -project FreeTube/FreeTube.xcodeproj -scheme FreeTube -onlyUsePackageVersionsFromResolvedFile
python3 FreeTube/Scripts/update-dependencies.py --check
```

To update the bundled yt-dlp archive, use `python3 FreeTube/Scripts/update-dependencies.py --apply` or the **Update Built-in yt-dlp** scheme in Xcode. The archive is verified with its included EJS solver before it replaces the bundled pair. Install a build with the updated archive to ship that pair to a device.

An installed build with paired updates can use **Settings → yt-dlp → Update now** to download and verify an updated pair. After a successful update, fully close and reopen FreeTube to activate it. See [maintenance commands and validation](TECHNICAL_DOCUMENTATION.md#testing).

The iOS app has a DEBUG JavaScriptCore smoke check. Xcode Build/Test and signed-in runtime checks are manual. The separate distribution portal documents its own local checks and tests.

## Known limitations

- YouTube and YouTube Music depend on unofficial provider interfaces. Response shapes, media formats, region rules, rate limits, and session expiry can affect browsing and playback.
- Link support varies by extractor and format. An available format in the picker can still fail during transfer, conversion, or playback.
- Watch Later reordering and Watch history removal depend on metadata supplied by YouTube. Missing metadata can disable reordering or prevent removal for a specific history entry.
- The standalone subscription video feed is inactive. The Library's subscribed-channel list is available.
- Sign-in can expire and require a fresh WebView login. Device signing, Mac compatibility, and route-specific playback need verification on the intended hardware.

## License

Project source is licensed under the [MIT License](LICENSE). Vendored [PythonKit](FreeTube/Vendor/PythonKit/LICENSE.txt) and [FFmpeg](FreeTube/Vendor/FFmpeg-iOS-Lame/COPYING.LGPLv2.1) have their own license notices. Other dependencies retain their respective licenses.
