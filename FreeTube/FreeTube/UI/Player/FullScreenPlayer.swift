import SwiftUI
import SwiftData
import UIKit
import OSLog
import Kingfisher

/// Playback content in the expanded `LNPopupUI` popup, with transport controls and a
/// comments or queue panel in the standard layout.
@available(iOS 17.0, *)
struct FullScreenPlayer: View {
    @Environment(PlayerStateManager.self) private var player
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Binding var popupDidOpen: Bool
    /// Reactive list of all favorited videos so menu rendering doesn't have to fetch Core Data on
    /// every redraw (which was the bug DownloadsScreen had: per-row SQL on the main queue).
    @Query private var favorites: [FavoriteVideo]

    /// What's shown in the lower panel. Default is `.queue` so the user can see what's coming up
    /// without an extra tap; they can switch to `.comments` via the toggle on the right of the
    /// transport row.
    @State private var panel: Panel = .queue
    /// Async-loaded description / details for the currently-playing video. Fetched on demand when
    /// the user taps "More" under the channel row.
    @State private var details: VideoInfo?
    /// Are we currently fetching `details`? Drives the spinner in the description area.
    @State private var isLoadingDetails = false
    /// True when the user has expanded the description block — shows full text instead of a
    /// truncated preview, and tries to load extended details (tags etc.) if not yet loaded.
    @State private var isDetailsExpanded = false
    /// File URL the user wants to hand off to another app via the system "Open in…" share sheet.
    /// Non-nil → present the activity controller; tapped row sets this, sheet dismissal clears it.
    @State private var shareFileURL: URL?
    @State private var downloadError: ErrorState?
    @State private var seekPositionDraft: TimeInterval?
    @State private var showsLandscapeControls = false
    @State private var isEditingLandscapeSeek = false
    @State private var showsLandscapeMoreActions = false
    @State private var landscapeControlsActivityID = UUID()
    @State private var windowAnchor = UIView()
    @State private var showsStandardLayoutAfterCompletion = false
    @GestureState private var isHoldingVideo = false
    /// Currently-pushed channel (nil = panel mode). When non-nil, the lower section swaps the
    /// metadata + comments/queue panel for a NavigationStack rooted at `ChannelScreen`. Keeping
    /// the NavigationStack **conditionally mounted** is what makes the panel-mode background
    /// match the transport row: SwiftUI's NavigationStack container paints opaque under its
    /// content, so any thinMaterial inside it stacks on top of an opaque layer and reads darker
    /// than the rest of the popup. With the stack absent in panel mode, the outer VStack's
    /// thinMaterial paints through cleanly.
    @State private var pushedChannel: ChannelPresentation?
    /// Path for deeper pushes inside the channel flow (e.g. ChannelScreen → ChannelTabScreen).
    /// Only meaningful while `pushedChannel != nil`.
    @State private var channelPath = NavigationPath()
    /// Non-nil when the user picked "Add to playlist" — drives the `AddToPlaylistSheet`
    /// presentation. We capture the whole `Video` (not just the id) so the sheet can show its
    /// title at the top of the picker.
    @State private var addToPlaylistVideo: Video?
    @State private var addToMusicPlaylistTrack: MusicSearchTrack?

    /// Hashable wrapper so `.navigationDestination(for:)` can match the channel id and push
    /// `ChannelScreen` onto `channelPath`.
    struct ChannelPresentation: Identifiable, Hashable {
        let id: String
    }

    enum Panel { case comments, queue }

    private var showsNativeVideoSurface: Bool {
        // A downloaded recording of a live video can still be marked as live.
        player.isAirPlayMode || (player.currentVideo?.isLive == true
            && player.vlcPlayback == nil && player.stagedVLCPlayback == nil)
    }

    var body: some View {
        GeometryReader { proxy in
            let isWide = !MacIntegration.isRunningOnMac && proxy.size.width > proxy.size.height
            let isLandscape = isWide && !showsStandardLayoutAfterCompletion
            let standardVideoHeight = proxy.size.width * 9 / 16
            let maxVideoHeight = isWide ? min(standardVideoHeight, proxy.size.height / 2) : standardVideoHeight
            VStack(spacing: 0) {
                GeometryReader { videoProxy in
                    playerViewport(size: videoProxy.size, isLandscape: isLandscape)
                }
                .frame(minHeight: 0, maxHeight: isLandscape ? .infinity : maxVideoHeight)
                .layoutPriority(1)

                if !isLandscape {
                    playbackControls(showsPanel: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(2)
                }

                if let channel = pushedChannel, player.currentVideo != nil, !player.isMusicPlayback {
                    // Keep the stack mounted and laid out while landscape playback hides it.
                    // Its view-based navigation links hold the active channel subpage.
                    channelStack(channel)
                        .frame(minHeight: 44)
                        .frame(height: isLandscape ? proxy.size.height : nil)
                        .frame(height: isLandscape ? 0 : nil)
                        .opacity(isLandscape ? 0 : 1)
                        .allowsHitTesting(!isLandscape)
                        .accessibilityHidden(isLandscape)
                } else if !isLandscape, let video = player.currentVideo {
                    panel(video)
                        .frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .safeAreaInset(edge: .bottom, spacing: isLandscape ? 0 : nil) {
                if !isLandscape {
                    closeFullScreenButton
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 8)
                }
            }
            .background {
                if isLandscape {
                    Color.black.ignoresSafeArea()
                } else {
                    Rectangle().fill(.thinMaterial).ignoresSafeArea()
                }
            }
            .statusBarHidden(isLandscape)
            .onChange(of: isLandscape) { showsLandscapeControls = false }
            .onChange(of: isWide) {
                if !isWide { showsStandardLayoutAfterCompletion = false }
            }
            .onChange(of: player.playbackCompletionID) {
                guard isLandscape, player.fullScreenPresented, popupDidOpen, scenePhase == .active else { return }
                if UIDevice.current.userInterfaceIdiom == .pad {
                    showsStandardLayoutAfterCompletion = !player.isPlaying
                } else {
                    requestPortraitOrientation()
                }
            }
        }
        .background {
            PlayerWindowAnchor(view: windowAnchor)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .preferredColorScheme(.dark)
        .onChange(of: player.fullScreenPresented) {
            if !player.fullScreenPresented {
                showsStandardLayoutAfterCompletion = false
                showsLandscapeControls = false
                player.endPlaybackBoost()
            }
        }
        .onChange(of: popupDidOpen) {
            if !popupDidOpen {
                showsStandardLayoutAfterCompletion = false
                player.endPlaybackBoost()
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase != .active { player.endPlaybackBoost() }
        }
        .onDisappear {
            showsStandardLayoutAfterCompletion = false
            player.endPlaybackBoost()
        }
        .onChange(of: player.isPlaying) {
            if player.isPlaying { showsStandardLayoutAfterCompletion = false }
        }
        .onChange(of: player.isMusicPlayback ? nil : player.currentVideo?.id, initial: true) {
            details = nil
            isDetailsExpanded = false
            pushedChannel = nil
            channelPath = NavigationPath()
            if !player.isMusicPlayback, let video = player.currentVideo { prefetchDescriptionIfAvailable(for: video) }
        }
        .task(id: player.fullScreenPresented && player.canLoadYouTubeSubtitles ? player.currentVideo?.id : nil) {
            player.preloadYouTubeSubtitles()
        }
        // Presents UIActivityViewController for the "Open in…" menu action. Wrapping shareFileURL
        // in a `Binding<Bool>` that flips when the URL is set/cleared so the sheet lifecycle
        // matches the user's intent.
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { shareFileURL = nil } }
        )) {
            if let url = shareFileURL {
                ActivityShareSheet(activityItems: [url])
            }
        }
        // "Add to playlist" sheet, presented when the menu sets `addToPlaylistVideo`. The sheet
        // owns its own playlist fetch + "Create new playlist" form — we just hand it the video.
        .sheet(item: $addToPlaylistVideo) { video in
            AddToPlaylistSheet(videoID: video.id, videoTitle: video.title)
        }
        .sheet(item: $addToMusicPlaylistTrack) { track in
            MusicPlaylistPicker(track: track)
        }
        .alert("Download", isPresented: Binding(
            get: { downloadError != nil },
            set: { if !$0 { downloadError = nil } }
        ), presenting: downloadError) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(error.message)
        }
        .alert("Couldn't change resolution", isPresented: Binding(
            get: { player.resolutionChangeFailed },
            set: { player.resolutionChangeFailed = $0 }
        )) {
            Button("OK", role: .cancel) {}
        }
        .alert("Couldn't switch playback for AirPlay", isPresented: Binding(
            get: { player.airPlayHandoffFailed },
            set: { player.airPlayHandoffFailed = $0 }
        )) {
            Button("OK", role: .cancel) {}
        }
        .alert("Couldn't load YouTube subtitles", isPresented: Binding(
            get: { player.youtubeSubtitleLoadFailed },
            set: { player.youtubeSubtitleLoadFailed = $0 }
        )) {
            Button("OK", role: .cancel) {}
        }
    }

    private func requestPortraitOrientation() {
        guard let windowScene = windowAnchor.window?.windowScene,
              windowScene.effectiveGeometry.interfaceOrientation.isLandscape else { return }
        let log = AppLog(subsystem: "com.leshko.freetube", category: "FullScreenPlayer")
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
            let error = error as NSError
            log.notice("Portrait request failed (\(error.domain, privacy: .public), code \(error.code))")
        }
    }

    private func playerViewport(size: CGSize, isLandscape: Bool) -> some View {
        let width = min(size.width, size.height * 16 / 9)
        let videoSize = isLandscape ? size : CGSize(width: width, height: width * 9 / 16)
        // Keep one renderer mounted and let it fit the source to the full viewport in landscape.
        return videoSurface(size: videoSize)
            .overlay(alignment: .bottom) {
                if !isLandscape { youtubeSubtitle }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .simultaneousGesture(
                videoTapGesture(viewportSize: size, videoSize: videoSize, isLandscape: isLandscape),
                including: showsNativeVideoSurface ? .subviews : .all
            )
            .simultaneousGesture(
                TapGesture().onEnded { showsLandscapeControls.toggle() },
                including: isLandscape && showsNativeVideoSurface ? .all : .subviews
            )
            .accessibilityActions {
                if isLandscape {
                    Button("Show or hide playback controls") { showsLandscapeControls.toggle() }
                }
            }
            .overlay(alignment: .bottom) {
                if isLandscape {
                    VStack(spacing: 0) {
                        youtubeSubtitle
                        if showsLandscapeControls && !showsNativeVideoSurface {
                            let autoHideID = isEditingLandscapeSeek || showsLandscapeMoreActions
                                ? nil : landscapeControlsActivityID
                            playbackControls(showsPanel: false)
                                .background(.black.opacity(0.8))
                                .contentShape(Rectangle())
                                .simultaneousGesture(TapGesture().onEnded {
                                    landscapeControlsActivityID = UUID()
                                })
                                .task(id: autoHideID) {
                                    guard let autoHideID else { return }
                                    try? await Task.sleep(for: .seconds(5))
                                    guard !Task.isCancelled, !isEditingLandscapeSeek, !showsLandscapeMoreActions,
                                          landscapeControlsActivityID == autoHideID else { return }
                                    showsLandscapeControls = false
                                }
                                .onDisappear { showsLandscapeMoreActions = false }
                        }
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if isLandscape && showsLandscapeControls {
                    closeFullScreenButton
                        .padding(8)
                }
            }
    }

    private func videoTapGesture(viewportSize: CGSize, videoSize: CGSize, isLandscape: Bool) -> some Gesture {
        let videoFrame = CGRect(
            x: (viewportSize.width - videoSize.width) / 2,
            y: (viewportSize.height - videoSize.height) / 2,
            width: videoSize.width,
            height: videoSize.height
        )

        return SpatialTapGesture(count: 2)
            .onEnded { tap in
                guard popupDidOpen, player.loadState == .readyToPlay,
                      player.duration.isFinite, player.duration > 0,
                      videoFrame.contains(tap.location) else { return }
                player.seekRelative(by: tap.location.x < videoFrame.midX ? -10 : 10)
                if isLandscape && showsLandscapeControls {
                    landscapeControlsActivityID = UUID()
                }
            }
            .exclusively(before: TapGesture().onEnded {
                if isLandscape { showsLandscapeControls.toggle() }
            })
    }

    private func videoSurface(size: CGSize) -> some View {
        ZStack {
            Color.black
            if player.isMusicPlayback {
                if let artwork = player.currentArtwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size.width, height: size.height)
                } else {
                    Image(systemName: "music.note").font(.largeTitle)
                }
            }
            if popupDidOpen, player.vlcPlayback != nil || player.stagedVLCPlayback != nil {
                VLCKitSurface(
                    activeDrawable: player.vlcPlayback?.drawable,
                    stagedDrawable: player.stagedVLCPlayback?.drawable,
                    isCurrentHost: { popupDidOpen },
                    canStartPlayback: { [weak player] in player?.fullScreenPresented == true }
                )
                .allowsHitTesting(false)
                // Cover the staging renderer until it becomes the active surface.
                .overlay {
                    if player.vlcPlayback == nil { Color.black.allowsHitTesting(false) }
                }
            }
            if showsNativeVideoSurface {
                PlayerSurface(player: player.player)
            }
            PlaybackStatusOverlay(state: player.loadState)
        }
        .frame(width: size.width, height: size.height)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5)
                .sequenced(before: DragGesture(minimumDistance: 0))
                .updating($isHoldingVideo) { value, isHolding, _ in
                    if case .second(true, _) = value { isHolding = true }
                },
            including: showsNativeVideoSurface ? .none : .all
        )
        .onChange(of: isHoldingVideo) { _, isHolding in
            if isHolding, popupDidOpen, scenePhase == .active {
                player.beginPlaybackBoost()
            } else {
                player.endPlaybackBoost()
            }
        }
        .overlay(alignment: .top) {
            if player.isHoldingPlaybackBoost {
                Text(verbatim: "2×")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.75), in: Capsule())
                    .padding(.top, 12)
                    .allowsHitTesting(false)
            }
        }
        // Pull-down-to-dismiss starting from the video surface.
        //
        // `AVPlayerViewController`'s internal `UIPanGestureRecognizer`s (scrubber, system
        // controls) consume touches before they can reach LNPopupUI's outer pan, so the
        // library's `.popupInteractionStyle(.drag)` only works when the gesture starts on
        // SwiftUI views below the video (comments / queue). `.simultaneousGesture` is the
        // escape hatch: SwiftUI composes this `DragGesture` with the UIKit recognizers
        // underneath instead of arbitrating between them, so AVPlayerViewController's
        // controls keep working AND we can detect a downward pull and dismiss the popup
        // imperatively. LNPopupUI animates the collapse — we just flip the binding.
        .simultaneousGesture(
            DragGesture(minimumDistance: 30, coordinateSpace: .global)
                .onEnded { value in
                    let mostlyDown = value.translation.height > 90
                        && abs(value.translation.width) < value.translation.height
                    let fastFlick = value.predictedEndTranslation.height > 180
                    if mostlyDown || fastFlick {
                        @Bindable var p = player
                        p.fullScreenPresented = false
                    }
                }
        )
    }

    @ViewBuilder
    private var youtubeSubtitle: some View {
        if let subtitle = player.youtubeSubtitleText {
            Text(verbatim: subtitle)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black, radius: 2, x: 0, y: 1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .allowsHitTesting(false)
        }
    }

    private func playbackControls(showsPanel: Bool) -> some View {
        VStack(spacing: 0) {
            let duration = player.duration
            if player.vlcPlayback != nil || player.isMusicPlayback,
               player.loadState == .readyToPlay, duration.isFinite, duration > 0 {
                let seekPosition = Binding(
                    get: { min(duration, max(0, seekPositionDraft ?? player.elapsed)) },
                    set: { seekPositionDraft = $0 }
                )
                let positionText = playbackTimeString(seekPosition.wrappedValue)
                let durationText = playbackTimeString(duration)

                VStack(spacing: 2) {
                    Slider(value: seekPosition, in: 0...duration) { editing in
                        if !showsPanel {
                            isEditingLandscapeSeek = editing
                            if !editing { landscapeControlsActivityID = UUID() }
                        }
                        if !editing, let position = seekPositionDraft {
                            seekPositionDraft = nil
                            player.seek(to: position)
                        }
                    }
                    .accessibilityLabel(Text("Playback"))
                    .accessibilityValue(Text("\(positionText) of \(durationText)"))

                    HStack {
                        Text(verbatim: positionText)
                        Spacer()
                        Text(verbatim: durationText)
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .onDisappear {
                    seekPositionDraft = nil
                    if !showsPanel { isEditingLandscapeSeek = false }
                }
            }

            if player.isAirPlayMode {
                airPlayControls
            }

            transportRow(showsPanelToggle: showsPanel)
                .padding(.vertical, 10)

            if player.isMusicPlayback {
                musicPlaybackControls(isLandscape: !showsPanel)
                    .padding(.bottom, 4)
            }

            if showsPanel { Divider() }
        }
    }

    private func playbackTimeString(_ time: TimeInterval) -> String {
        let total = Int(time)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    // MARK: - Close button

    /// Bottom-bar Close pill. iOS 26 ships `.buttonStyle(.glass)` which renders a real
    /// glass-material capsule — that's what gives it the visual weight that matches the
    /// `prominentClearGlass` close button LNPopupUI shows in the popup chrome. Pre-iOS-26
    /// fallback uses `.bordered` with `.regularMaterial` Capsule background — visually
    /// close but not the same liquid-glass effect.
    @ViewBuilder
    private var closeFullScreenButton: some View {
        let label = Label("Close", systemImage: "chevron.down")
            .labelStyle(.titleAndIcon)
            .font(.body.weight(.semibold))
            .padding(.horizontal, 24)
            .padding(.vertical, 10)

        if #available(iOS 26.0, *) {
            Button {
                @Bindable var p = player
                p.fullScreenPresented = false
            } label: {
                label
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .tint(.primary)
            .accessibilityLabel("Close full screen player")
        } else {
            Button {
                @Bindable var p = player
                p.fullScreenPresented = false
            } label: {
                label
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close full screen player")
        }
    }

    // MARK: - Lower section: panel vs channel-push

    /// Default panel mode. No NavigationStack wrapping — the outer popup's `.thinMaterial`
    /// shows through directly, giving the same backdrop as the transport row above.
    @ViewBuilder
    private func panel(_ video: Video) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                metadata(video)
                if !player.isMusicPlayback {
                    detailsSection(video: video)
                    switch self.panel {
                    case .comments:
                        CommentsSection(videoID: video.id)
                    case .queue:
                        queuePanel
                    }
                }
            }
            .padding(.vertical)
        }
        .scrollContentBackground(.hidden)
    }

    /// NavigationStack rooted at `ChannelScreen`. Mounted only when `pushedChannel != nil`.
    /// Internal `NavigationLink`s inside `ChannelScreen` push onto `channelPath`; popping the
    /// last item via our back button returns to panel mode.
    @ViewBuilder
    private func channelStack(_ root: ChannelPresentation) -> some View {
        NavigationStack(path: $channelPath) {
            channelDestination(root, isRoot: true)
                .navigationDestination(for: ChannelPresentation.self) { channel in
                    channelDestination(channel, isRoot: false)
                }
        }
    }

    /// Single channel destination — used for both the root channel (pushed from the player) and
    /// any further pushes via NavigationLink. The back button pops `channelPath` when there's
    /// something on it, otherwise clears `pushedChannel` to return to panel mode.
    @ViewBuilder
    private func channelDestination(_ channel: ChannelPresentation, isRoot: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            ChannelScreen(channelID: channel.id)
                .toolbar(.hidden, for: .navigationBar)
                // Solid black, matching the playlist push inside this same NavigationStack.
                // We deliberately don't use `.thinMaterial` here — pushed destinations inside
                // the popup body use opaque black for visual consistency with PlaylistScreen,
                // while the panel-mode comments/queue area keeps the popup's outer thinMaterial.
                .background {
                    Color.black.ignoresSafeArea()
                }

            Button {
                if !channelPath.isEmpty {
                    channelPath.removeLast()
                } else {
                    pushedChannel = nil
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .padding(.leading, 12)
            .padding(.top, 8)
        }
    }

    // MARK: - Metadata

    @ViewBuilder
    private func metadata(_ video: Video) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(video.title)
                .font(.title3.weight(.semibold))
            // Tapping anywhere on the channel row pushes the channel detail screen onto the
            // popup's internal NavigationStack — banner, subscribe button, latest videos,
            // shorts, playlists. Pushing (rather than presenting) keeps the video surface and
            // transport controls visible at the top; only the panel area below is replaced.
            if !video.channelID.isEmpty {
                Button {
                    pushedChannel = ChannelPresentation(id: video.channelID)
                } label: {
                    channelRow(video)
                }
                .buttonStyle(.plain)
            } else {
                channelRow(video)
            }
            if player.isMusicPlayback, player.loadState == .readyToPlay {
                VStack(alignment: .leading, spacing: 4) {
                    if player.isPlayingDownloadedMusic {
                        Label("Offline", systemImage: "arrow.down.circle.fill")
                    }
                    if let bitrate = player.musicBitrate {
                        if bitrate.isEstimated {
                            Text("Bitrate · ≈\(bitrate.kilobitsPerSecond) kbps")
                        } else {
                            Text("Bitrate · \(bitrate.kilobitsPerSecond) kbps")
                        }
                    } else {
                        Text("Bitrate unavailable")
                    }
                }
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private func channelRow(_ video: Video) -> some View {
        let avatarURL = player.isMusicPlayback ? player.musicArtistThumbnailURL : video.channelThumbnailURL
        HStack(spacing: 12) {
            KFImage(avatarURL)
                .thumbnail(size: CGSize(width: 32, height: 32)) {
                    Circle().fill(.gray.opacity(0.2))
                        .overlay {
                            if player.isMusicPlayback {
                                Image(systemName: "person.fill")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                }
                .resizable()
                .scaledToFill()
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .id(avatarURL)
                .accessibilityHidden(true)

            Text(video.channelName).font(.subheadline)
            Spacer()
        }
    }

    // MARK: - Description / details (between channel row and comments)

    /// Shows the video description in a YouTube-like collapsed-by-default block. Snippet first
    /// (if the model has one), with a "More" button under the channel row that expands the block
    /// and fetches the full details payload (description text + view count + tags etc.).
    @ViewBuilder
    private func detailsSection(video: Video) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if isDetailsExpanded {
                expandedDetailsBody(video: video)
            } else {
                collapsedDetailsBody(video: video)
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private func collapsedDetailsBody(video: Video) -> some View {
        if let snippet = inlineDescriptionSnippet(video: video) {
            Text(snippet)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        Button {
            isDetailsExpanded = true
            loadDetailsIfNeeded(for: video)
        } label: {
            HStack(spacing: 6) {
                Text("More")
                Image(systemName: "chevron.down")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func expandedDetailsBody(video: Video) -> some View {
        // Full description text (from the loaded details, falling back to the search-result snippet).
        if let text = details?.descriptionText ?? video.descriptionSnippet, !text.isEmpty {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        } else if isLoadingDetails {
            HStack {
                ProgressView().controlSize(.small)
                Text("Loading details…").font(.caption).foregroundStyle(.secondary)
            }
        }

        // Quick stats line: views • published date • duration.
        let statsRow = detailsStatsRow(video: video)
        if !statsRow.isEmpty {
            Text(statsRow)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        // Like count if we got it from the details payload.
        if let likes = details?.likeCount, likes > 0 {
            Text("\(formatCount(likes)) likes")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Button {
            isDetailsExpanded = false
        } label: {
            HStack(spacing: 6) {
                Text("Show less")
                Image(systemName: "chevron.up")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Picks the description text to render in the 2-line collapsed preview. Prefer the loaded
    /// details (more complete), fall back to the search-result snippet.
    private func inlineDescriptionSnippet(video: Video) -> String? {
        let raw = details?.descriptionText ?? video.descriptionSnippet
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    /// `42K views • 3 days ago • 4:32`, omitting any pieces we don't have.
    private func detailsStatsRow(video: Video) -> String {
        var parts: [String] = []
        if let views = video.viewCount, views > 0 {
            parts.append("\(formatCount(views)) views")
        }
        if let published = video.publishedAt {
            let relative = RelativeDateTimeFormatter()
            relative.unitsStyle = .short
            parts.append(relative.localizedString(for: published, relativeTo: .now))
        }
        if !video.durationString.isEmpty {
            parts.append(video.durationString)
        }
        return parts.joined(separator: " • ")
    }

    private func formatCount(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.1fB", Double(n) / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    /// Best-effort: if `descriptionSnippet` is already on the `Video` (from search/home), we have
    /// something to show without hitting the network. Don't preemptively fetch the full details —
    /// the user might never tap "More".
    private func prefetchDescriptionIfAvailable(for video: Video) {
        // Intentional no-op. The fetch happens on the user's first "More" tap.
        _ = video
    }

    /// Lazy fetch invoked when the user expands the description. One `VideoService.fetchInfo`
    /// call per video; subsequent expansions reuse the cached result in `details`.
    private func loadDetailsIfNeeded(for video: Video) {
        guard details == nil, !isLoadingDetails else { return }
        isLoadingDetails = true
        Task { [videoID = video.id] in
            defer { Task { @MainActor in isLoadingDetails = false } }
            do {
                let info = try await VideoService().fetchInfo(id: videoID)
                await MainActor.run {
                    // Drop the result if the user switched videos before this returned.
                    guard player.currentVideo?.id == videoID else { return }
                    details = info
                }
            } catch {
                // Network failure is non-fatal — collapsed view still shows the snippet if any.
            }
        }
    }

    // MARK: - Transport

    private var airPlayControls: some View {
        HStack {
            AirPlayRoutePicker()
                .frame(width: 44, height: 44)
            if player.isExternalPlaybackActive {
                Text("AirPlay connected")
            } else {
                Text("Choose an AirPlay device")
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
    }

    private func transportRow(showsPanelToggle: Bool) -> some View {
        func performAction(_ action: () -> Void) {
            if !showsPanelToggle { landscapeControlsActivityID = UUID() }
            action()
        }

        // Flexible `Spacer()`s on both outer ends AND between every adjacent pair so every gap
        // — edge-to-button and button-to-button — sizes itself to the same width. Keeps the
        // optical rhythm even across device widths instead of the previous mixed model (fixed
        // 24pt between the 5 center buttons + flexible to the side buttons).
        return HStack(spacing: 0) {
            Spacer(minLength: 0)

            moreActionsButton(isLandscape: !showsPanelToggle)

            Spacer(minLength: 0)

            Button { performAction { player.playPrevious() } } label: {
                Image(systemName: "backward.fill").font(.title3)
            }
            .disabled(!hasPrevious)

            Spacer(minLength: 0)

            Button { performAction { player.seekRelative(by: -15) } } label: {
                Image(systemName: "gobackward.15").font(.title3)
            }

            Spacer(minLength: 0)

            Button { performAction { player.togglePlayPause() } } label: {
                if player.isWaitingForVideoResume {
                    ProgressView()
                        .frame(width: 48, height: 48)
                } else {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 48))
                }
            }
            .accessibilityLabel(player.isPlaying || player.isWaitingForVideoResume ? Text("Pause") : Text("Play"))

            Spacer(minLength: 0)

            Button { performAction { player.seekRelative(by: 15) } } label: {
                Image(systemName: "goforward.15").font(.title3)
            }

            Spacer(minLength: 0)

            Button { performAction { player.playNext() } } label: {
                Image(systemName: "forward.fill").font(.title3)
            }
            .disabled(!hasNext)

            Spacer(minLength: 0)

            if showsPanelToggle && !player.isMusicPlayback {
                queueToggleButton
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
    }

    private var hasPrevious: Bool {
        if player.isMusicPlayback { return player.hasPreviousMusicTrack }
        guard let current = player.queue.current else { return false }
        return player.queue.items.firstIndex(of: current).map { $0 > 0 } ?? false
    }

    private var hasNext: Bool {
        if player.isMusicPlayback { return player.hasNextMusicTrack }
        guard let current = player.queue.current else { return false }
        return player.queue.items.firstIndex(of: current).map { $0 + 1 < player.queue.items.count } ?? false
    }

    // MARK: - More-actions menu (three dots)

    private func moreActionsButton(isLandscape: Bool) -> some View {
        Image(systemName: "ellipsis.circle")
            .font(.title2)
            .accessibilityHidden(true)
            .overlay {
                PlayerMoreActionsButton(makeItems: makeMoreActions) { isPresented in
                    if isLandscape {
                        landscapeControlsActivityID = UUID()
                        showsLandscapeMoreActions = isPresented
                    }
                }
            }
    }

    private func makeMoreActions() -> [UIMenuElement] {
        if player.isMusicPlayback {
            guard let track = player.currentMusicTrack else { return [playbackSpeedMenu] }
            let downloads = MusicDownloadManager.shared
            let isDownloaded = downloads.isDownloaded(track.id)
            let isDownloading = downloads.isDownloading(track.id)
            let downloadTitle: LocalizedStringResource
            if isDownloaded { downloadTitle = "Downloaded" }
            else if isDownloading { downloadTitle = "Downloading Song…" }
            else { downloadTitle = "Download Song" }
            return [
                playbackSpeedMenu,
                menuAction("Add to Playlist", image: "text.badge.plus") { addToMusicPlaylistTrack = track },
                menuAction(downloadTitle, image: isDownloaded ? "checkmark.circle" : "arrow.down.circle",
                           attributes: isDownloaded || isDownloading ? .disabled : []) {
                    Task {
                        do { try await downloads.download(track) }
                        catch is CancellationError { }
                        catch { downloadError = ErrorState(from: error) }
                    }
                }
            ]
        }
        guard let video = player.currentVideo else { return [] }

        var playback: [UIMenuElement] = [
            resolutionMenu,
            playbackTrackMenu(.audio, title: "Audio track", systemImage: "speaker.wave.2"),
            subtitleMenu,
            playbackSpeedMenu
        ]
        if player.isAirPlayMode {
            playback.append(menuAction("Play on This Device", image: "play.rectangle") { player.stopAirPlay() })
        } else if player.canUseAirPlay {
            playback.append(menuAction("AirPlay", image: "airplayvideo") { player.startAirPlay() })
        }

        var videoActions: [UIMenuElement] = [
            menuAction("Open in browser", image: "safari") {
                if let url = watchURL(video) { UIApplication.shared.open(url) }
            }
        ]
        let localFile = DownloadManager.shared.localFile(for: video.id)
        if let localFile {
            videoActions.append(menuAction("Open in…", image: "square.and.arrow.up") { shareFileURL = localFile })
        } else if !player.isFromURLFile {
            let isDownloading = DownloadManager.shared.isDownloading(videoID: video.id)
            videoActions.append(menuAction(
                isDownloading ? "Downloading · see Downloads tab" : "Download",
                image: "arrow.down.circle",
                attributes: isDownloading ? .disabled : []
            ) {
                VideoDownloadMenuButton.startDownload(video: video) { downloadError = $0 }
            })
        }
        videoActions.append(menuAction("Copy URL", image: "link") {
            if let url = watchURL(video) { UIPasteboard.general.string = url.absoluteString }
        })
        videoActions.append(menuAction("Copy URL at current time", image: "clock") {
            UIPasteboard.general.string = watchURLAtCurrentTime(video).absoluteString
        })

        var groups: [UIMenuElement] = [
            UIMenu(options: .displayInline, children: playback),
            UIMenu(options: .displayInline, children: videoActions)
        ]
        if isSignedIn {
            let favorite = isFavorite(video)
            groups.append(UIMenu(options: .displayInline, children: [
                menuAction(
                    favorite ? "Remove from favorites" : "Add to favorites",
                    image: favorite ? "hand.thumbsup.fill" : "hand.thumbsup"
                ) { toggleFavorite(video) },
                menuAction("Add to playlist", image: "text.badge.plus") { addToPlaylistVideo = video }
            ]))
        }
        if localFile != nil {
            groups.append(UIMenu(options: .displayInline, children: [
                menuAction("Remove downloaded file", image: "trash", attributes: .destructive) {
                    DownloadManager.shared.deleteDownloaded(videoID: video.id, context: modelContext)
                }
            ]))
        }
        return groups
    }

    private var subtitleMenu: UIMenuElement {
        guard player.canLoadYouTubeSubtitles else {
            return playbackTrackMenu(.subtitle, title: "Subtitles", systemImage: "captions.bubble")
        }

        let streamTracks = player.trackMenu(for: .subtitle)
        let isOff = player.selectedYouTubeSubtitleID == nil && streamTracks?.tracks.contains(where: \.isSelected) != true
        var actions = [menuAction("Off", selected: isOff) { player.turnOffSubtitles() }]

        if player.isLoadingYouTubeSubtitleTrack || player.youtubeSubtitleListState == .idle
            || player.youtubeSubtitleListState == .loading {
            actions.append(menuAction("Loading YouTube subtitles…", attributes: .disabled))
        } else if player.youtubeSubtitleListState == .failed {
            actions.append(menuAction("Retry loading YouTube subtitles") { player.findYouTubeSubtitles() })
        } else if player.youtubeSubtitleListState == .unavailable {
            actions.append(menuAction("No YouTube subtitles available", attributes: .disabled))
        } else {
            actions += player.youtubeSubtitleTracks.map { track in
                let name = track.langName ?? track.id
                let title = track.isAutoGenerated ? String(localized: "\(name) (auto-generated)") : name
                return UIAction(title: title, state: player.selectedYouTubeSubtitleID == track.id ? .on : .off) { _ in
                    player.selectYouTubeSubtitle(track.id)
                }
            }
        }

        return UIMenu(title: String(localized: "Subtitles"), image: UIImage(systemName: "captions.bubble"), children: actions)
    }

    private func playbackTrackMenu(
        _ kind: PlaybackTrackKind,
        title: LocalizedStringResource,
        systemImage: String
    ) -> UIMenuElement {
        guard let options = player.trackMenu(for: kind) else {
            return menuAction(title, image: systemImage, attributes: .disabled)
        }

        var actions = options.tracks.map { track in
            UIAction(title: track.title, state: track.isSelected ? .on : .off) { _ in options.select(track.id) }
        }
        if options.allowsOff {
            actions.insert(menuAction("Off", selected: !options.tracks.contains(where: \.isSelected)) {
                options.select(nil)
            }, at: 0)
        }
        return UIMenu(title: String(localized: title), image: UIImage(systemName: systemImage), children: actions)
    }

    private var playbackSpeedMenu: UIMenuElement {
        let presets: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
        let current = player.playbackSpeed
        let speeds = presets.contains(current) ? presets : (presets + [current]).sorted()
        guard player.canChangePlaybackOptions else {
            return menuAction("Playback speed", image: "speedometer", attributes: .disabled)
        }

        let actions = speeds.map { speed in
            UIAction(title: "\(speed.formatted(.number.precision(.fractionLength(0...2))))×",
                     state: speed == current ? .on : .off) { _ in
                player.changePlaybackSpeed(to: speed)
            }
        }
        return UIMenu(title: String(localized: "Playback speed"), image: UIImage(systemName: "speedometer"), children: actions)
    }

    private var resolutionMenu: UIMenuElement {
        let options = player.streamResolutionOptions
        let title: LocalizedStringResource
        if let resolution = player.playbackResolution {
            title = "Resolution · \(resolution)p"
        } else {
            title = options.isEmpty ? "Resolution unavailable" : "Resolution"
        }
        guard !options.isEmpty else { return menuAction(title, attributes: .disabled) }

        let selection = player.selectedStreamResolution
        var actions = [menuAction("Follow settings", selected: selection == nil) { player.changeStreamResolution(to: nil) }]
        actions += options.map { resolution in
            UIAction(title: "\(resolution)p", state: selection == resolution ? .on : .off) { _ in
                player.changeStreamResolution(to: resolution)
            }
        }
        return UIMenu(title: String(localized: title), image: UIImage(systemName: "tv"), children: actions)
    }

    private func menuAction(
        _ title: LocalizedStringResource,
        image: String? = nil,
        attributes: UIMenuElement.Attributes = [],
        selected: Bool = false,
        action: @escaping () -> Void = {}
    ) -> UIAction {
        UIAction(
            title: String(localized: title),
            image: image.flatMap { UIImage(systemName: $0) },
            attributes: attributes,
            state: selected ? .on : .off
        ) { _ in action() }
    }

    /// True when `AuthState` reports a logged-in session. Drives auth-gated visibility of the
    /// "Add to favorites" and "Add to playlist" menu items.
    private var isSignedIn: Bool {
        if case .loggedIn = AuthState.shared.status { return true }
        return false
    }

    private func watchURL(_ video: Video) -> URL? {
        URL(string: "https://www.youtube.com/watch?v=\(video.id)")
    }

    /// `youtu.be/<id>?t=<seconds>` is the canonical share-with-timestamp URL YouTube understands.
    private func watchURLAtCurrentTime(_ video: Video) -> URL {
        let seconds = Int(player.elapsed)
        return URL(string: "https://youtu.be/\(video.id)?t=\(seconds)")
            ?? URL(string: "https://youtu.be/\(video.id)")!
    }

    /// O(N) check against the already-loaded `favorites` array — no Core Data per call. With
    /// reasonable favorite counts this is effectively free, and avoids the per-menu-render SQL hit
    /// that was lagging the UI elsewhere.
    private func isFavorite(_ video: Video) -> Bool {
        favorites.contains(where: { $0.videoID == video.id })
    }

    /// Toggles the video in the local SwiftData favorites table AND, when signed in, syncs the
    /// change to YouTube via `LikeVideoResponse` / `RemoveLikeFromVideoResponse`. The local
    /// store doubles as the "Liked Videos" cache for offline browsing — even after sign-out the
    /// user can still see what they liked while signed in.
    private func toggleFavorite(_ video: Video) {
        let wasFavorite = favorites.contains(where: { $0.videoID == video.id })
        if wasFavorite {
            for existing in favorites where existing.videoID == video.id {
                modelContext.delete(existing)
            }
        } else {
            modelContext.insert(FavoriteVideo(
                videoID: video.id,
                title: video.title,
                channelName: video.channelName,
                thumbnailURL: video.thumbnailURL
            ))
        }
        try? modelContext.save()

        // Mirror to YouTube when signed in. Fire-and-forget — the local store is the source of
        // truth for UI state, and a network failure on the YouTube side shouldn't undo the
        // user's intent. We do log the failure for diagnostics.
        if isSignedIn {
            let log = AppLog(subsystem: "com.leshko.freetube", category: "FullScreenPlayer")
            Task {
                do {
                    let actions: any VideoActionsServicing = VideoActionsService()
                    if wasFavorite {
                        try await actions.removeRating(videoID: video.id)
                    } else {
                        try await actions.like(videoID: video.id)
                    }
                } catch {
                    log.error("[favorites] YouTube sync failed for \(video.id, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    // MARK: - Queue toggle (right of transport)

    @ViewBuilder
    private var queueToggleButton: some View {
        // Apple Music style: when active, draw a soft capsule highlight behind the icon. We
        // intentionally do NOT recolor the glyph itself — the user's eye is drawn by the
        // capsule shape, the icon stays the same color so it doesn't look like a different button.
        Button {
            withAnimation(.snappy) {
                panel = (panel == .queue) ? .comments : .queue
            }
        } label: {
            Image(systemName: "list.bullet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 44, height: 28)
                .background {
                    if panel == .queue {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Queue controls (shuffle + repeat)

    private func musicPlaybackControls(isLandscape: Bool) -> some View {
        HStack(spacing: 16) {
            musicPlaybackButton("Shuffle", symbol: "shuffle", isActive: player.isMusicShuffleOn) {
                player.toggleMusicShuffle()
                if isLandscape { landscapeControlsActivityID = UUID() }
            }
            .disabled(!player.canShuffleMusic)

            musicPlaybackButton("Repeat", symbol: "repeat", isActive: player.isMusicRepeatOn) {
                player.toggleMusicRepeat()
                if isLandscape { landscapeControlsActivityID = UUID() }
            }
        }
    }

    private func musicPlaybackButton(
        _ title: LocalizedStringKey, symbol: String, isActive: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isActive ? Color.white : Color.gray)
                .frame(width: 40, height: 28)
                .background {
                    if isActive { Capsule().fill(.ultraThinMaterial) }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityValue(isActive ? Text("On") : Text("Off"))
    }

    /// Shuffle pill — active = capsule highlight behind the glyph, same icon color. Tap toggles
    /// `QueueManager.isShuffleOn` which rebuilds the play order on the queue manager itself.
    @ViewBuilder
    private var shuffleButton: some View {
        Button {
            player.queue.isShuffleOn.toggle()
        } label: {
            Image(systemName: "shuffle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 36, height: 28)
                .background {
                    if player.queue.isShuffleOn {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    /// Repeat pill — cycles through .off → .all → .one → .off. Active states (.all and .one) get
    /// the capsule highlight; `.one` swaps to the `repeat.1` SF Symbol so the user can see the
    /// single-track variant at a glance.
    @ViewBuilder
    private var repeatButton: some View {
        Button {
            switch player.queue.repeatMode {
            case .off: player.queue.repeatMode = .all
            case .all: player.queue.repeatMode = .one
            case .one: player.queue.repeatMode = .off
            }
        } label: {
            Image(systemName: player.queue.repeatMode == .one ? "repeat.1" : "repeat")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 36, height: 28)
                .background {
                    if player.queue.repeatMode != .off {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Queue panel sizing

    /// Fixed height of one queue row's content area. 56pt accommodates the 80×45 thumbnail with
    /// a hair of breathing room. Combined with our `.listRowInsets(top: 4, bottom: 4)` each row
    /// occupies 64pt of vertical space in the List.
    private static let queueRowHeight: CGFloat = 56

    /// Per-row footprint including insets, used by `queueListHeight` below.
    private static let queueRowFootprint: CGFloat = queueRowHeight + 8 // 4pt top + 4pt bottom insets

    /// Total height we hand to the queue `List`. Sized for the actual number of items + a 32pt
    /// bottom margin so the last row's edit-handle / swipe affordance isn't truncated.
    private var queueListHeight: CGFloat {
        let count = max(1, player.queue.items.count)
        return CGFloat(count) * Self.queueRowFootprint + 32
    }

    // MARK: - Queue panel

    @ViewBuilder
    private var queuePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(title: "Up next")
                Spacer()
                shuffleButton
                repeatButton
            }
            .padding(.horizontal)
            // `List` is the cleanest source of drag-to-reorder + swipe-to-delete in SwiftUI. We're
            // already inside a ScrollView, so we cap the list with a generous fixed height so it
            // doesn't try to consume the outer scroll's gesture space.
            List {
                ForEach(player.queue.items) { video in
                    queueRow(video)
                        .listRowBackground(Color.clear)
                        // Pin a deterministic row height so the outer `.frame(height:)` below can
                        // calculate the exact List size — otherwise iOS's auto-sized rows end up
                        // slightly taller than our estimate and the last row gets clipped.
                        .frame(height: Self.queueRowHeight)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                }
                .onMove { source, destination in
                    let from = source.first ?? 0
                    player.queue.move(from: from, to: destination)
                }
                .onDelete { offsets in
                    for index in offsets.sorted(by: >) {
                        player.queue.remove(at: index)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.editMode, .constant(.active))
            .scrollDisabled(true)
            // Row height (`queueRowHeight`) + insets (`4+4`) + a tail margin so the last row's
            // bottom edge isn't flush with the next sibling view in the outer scroll.
            .frame(height: queueListHeight)
        }
    }

    @ViewBuilder
    private func queueRow(_ video: Video) -> some View {
        HStack(spacing: 0) {
            Button {
                player.load(video)
            } label: {
                HStack(spacing: 12) {
                    // Thumbnail with duration badge in the bottom-right corner — same affordance
                    // YouTube uses on its own video tiles. Costs no extra row height.
                    ZStack(alignment: .bottomTrailing) {
                        queueThumbnail(for: video)

                        if !video.durationString.isEmpty {
                            Text(video.durationString)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 3))
                                .padding(3)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(video.title)
                            .font(.subheadline)
                            .lineLimit(2)
                        // Channel name + playback count joined by a middle dot. Either piece can be
                        // empty (older listings sometimes omit view count), filter before joining so
                        // there are no stray separators.
                        Text(queueRowMetadata(for: video))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if video.id == player.currentVideo?.id {
                        // Animated audio bars instead of the static speaker glyph. Animates only
                        // for the matched row; other rows render nothing because the parent `if`
                        // gates mounting.
                        NowPlayingIndicator(videoID: video.id)
                    }
                }
            }
            .buttonStyle(.plain)

            // Sibling of the load-button so taps land in the Menu instead of the row's
            // play handler. Same actions as the row would get in search/history/library.
            VideoMoreActionsMenu(video: video)
        }
    }

    private func queueThumbnail(for video: Video) -> some View {
        Group {
            if video.thumbnailURL == nil, let image = savedQueueArtwork(for: video.id) {
                Image(uiImage: image)
                    .resizable()
            } else {
                let url = video.thumbnailURL ?? (
                    video.id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil
                        ? Mappers.canonicalThumbnailURL(for: video.id) : nil
                )
                KFImage(url)
                    .thumbnail(size: CGSize(width: 80, height: 45)) {
                        Color.gray.opacity(0.2)
                    }
                    .resizable()
            }
        }
        .scaledToFill()
        .frame(width: 80, height: 45)
        .clipped()
        .overlay(alignment: .bottom) { ThumbnailWatchProgress(video: video) }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func savedQueueArtwork(for videoID: String) -> UIImage? {
        if player.currentVideo?.id == videoID, let artwork = player.currentArtwork {
            return artwork
        }
        return DownloadsStore.shared.thumbnail(forVideoID: videoID).flatMap { UIImage(data: $0) }
    }

    /// "Channel • 1.2M views" for the queue row's second line. Drops the dot if either side is
    /// missing so we never render a dangling separator.
    private func queueRowMetadata(for video: Video) -> String {
        [video.channelName, video.viewCountString]
            .filter { !$0.isEmpty }
            .joined(separator: " • ")
    }
}

private struct PlayerWindowAnchor: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

private struct PlayerMoreActionsButton: UIViewRepresentable {
    let makeItems: () -> [UIMenuElement]
    let onPresentationChange: (Bool) -> Void

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .system)
        button.isAccessibilityElement = true
        button.accessibilityLabel = String(localized: "More actions")
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak button] completion in
            completion(button?.makeItems() ?? [])
        }])
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.makeItems = makeItems
        button.onPresentationChange = onPresentationChange
    }

    static func dismantleUIView(_ button: MenuButton, coordinator: ()) {
        button.onPresentationChange = { _ in }
    }

    final class MenuButton: UIButton {
        var makeItems: () -> [UIMenuElement] = { [] }
        var onPresentationChange: (Bool) -> Void = { _ in }

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willDisplayMenuFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            onPresentationChange(true)
        }

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willEndFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            if let animator {
                animator.addCompletion { [weak self] in self?.onPresentationChange(false) }
            } else {
                onPresentationChange(false)
            }
        }
    }
}
