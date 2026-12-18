import Foundation
import AVFoundation
import Combine
import Kingfisher
import Network
import OSLog
import SwiftData
import UIKit

enum PlaybackTrackKind {
    case audio
    case subtitle
}

struct PlaybackTrack: Identifiable {
    let id: String
    let title: String
    let isSelected: Bool
}

/// CLAUDE.md §8: single source of truth for playback. Injected via SwiftUI environment.
/// Mini player and full-screen player both observe this object — neither owns its own `AVPlayer`.
///
/// Combine is used **only** here for `AVPlayer` time-observer bridging, per CLAUDE.md §2.9.
@available(iOS 17.0, *)
@MainActor
@Observable
final class PlayerStateManager {
    enum LoadState: Equatable {
        case idle
        case resolving
        case readyToPlay
        case failed(String)
    }

    enum YouTubeSubtitleListState {
        case idle
        case loading
        case ready
        case unavailable
        case failed
    }

    struct TrackMenu {
        let tracks: [PlaybackTrack]
        let allowsOff: Bool
        let select: (String?) -> Void
    }

    private enum StreamSource: String, CaseIterable, Sendable {
        case ios = "IOS"
        case tv = "TVHTML5"
        case formats = "YouTubeKit formats"
        case ytDlpVisionOS = "yt-dlp visionos"
        case ytDlp = "yt-dlp"
    }

    private nonisolated struct StreamURLs: Hashable, Sendable {
        let video: URL
        let audio: URL?
    }

    private nonisolated struct StreamAudio: Sendable {
        let url: URL
        let formatID: String
        let codec: String?
    }

    private final class StreamStartup {
        var didRetryVisionOS = false
        var usedExtended4KPreparation = false
        var hlsProbe: (manifest: HLSResolutionPlaylist.VLCManifest, attemptID: String)?
    }

    private struct StreamAttempts {
        var urls: Set<StreamURLs> = []
        var restrictedHLS: Set<StreamURLs> = []
        var early4KHLSURL: URL?
        var separateResolutions: Set<Int> = []
        var comparedAudio = false
        var usedReservedSD = false

        var combinedCount: Int { urls.count + restrictedHLS.count }

        mutating func beginSeparateResolution(_ resolution: Int) -> Bool {
            // Reserve 1080p and 720p even when other resolutions use up their allowance.
            let optionalCount = separateResolutions.count(where: { $0 != 1080 && $0 != 720 })
            guard resolution == 1080 || resolution == 720 || optionalCount < 3 else { return false }
            return separateResolutions.insert(resolution).inserted
        }
    }

    private nonisolated struct StreamCandidate: Sendable {
        enum Kind: String, Sendable {
            case hlsMaster = "HLS master"
            case hls = "HLS"
            case mp4 = "MP4"
            case separateTracks = "Separate tracks"
        }

        let url: URL
        let source: StreamSource
        let formatID: String
        let kind: Kind
        let height: Int?
        let width: Int?
        var manifestResolutions: [Int] = []
        var playlist: HLSResolutionPlaylist? = nil
        var masterRequestID: String? = nil
        var audio: StreamAudio? = nil
        var alternateAudio: StreamAudio? = nil
        var videoCodec: String? = nil

        var audioURL: URL? { audio?.url }
        var resolution: Int? { height.map { min(width ?? $0, $0) } }
        var urls: StreamURLs { StreamURLs(video: url, audio: audioURL) }

        func offeredResolution(maxHeight: Int?) -> Int {
            manifestResolutions.last(where: { $0 <= (maxHeight ?? Int.max) }) ?? resolution ?? 0
        }
    }

    private struct HLSPlayback {
        let candidate: StreamCandidate
        var playlist: HLSResolutionPlaylist?
        let loader: HLSResolutionResourceLoader?
        let resolution: Int?

        var resolutions: [Int] { playlist?.resolutions ?? Array(candidate.manifestResolutions.reversed()) }
    }

    private struct VLCSource {
        let url: URL
        var manifest: HLSResolutionPlaylist.VLCManifest? = nil
        var resolution: Int? = nil
        var maximumResolution: Int? = nil
        var audioURL: URL? = nil

        var urls: StreamURLs { StreamURLs(video: url, audio: audioURL) }
    }

    private nonisolated struct StartPosition {
        var seconds: TimeInterval = 0
        var deviceFallback: TimeInterval?

        func historyTarget(duration: TimeInterval, listedDuration: TimeInterval?) -> TimeInterval? {
            guard let deviceFallback else { return nil }
            let length = duration.isFinite && duration > 0 ? duration : (listedDuration ?? 0)
            return [seconds, deviceFallback].first { position in
                position.isFinite && position > 0 && (!length.isFinite || length <= 0 || position < length)
            } ?? 0
        }
    }

    private struct ForegroundVideoResume {
        let playback: VLCKitPlayback
        let position: TimeInterval
        var automaticallyResumes = false
        var needsManualRetry = false
        var replacement: VLCKitPlayback?
        var isReady = false
    }

    // MARK: - Published state

    private(set) var currentVideo: Video?
    private(set) var isFromURLFile = false
    private(set) var isMusicPlayback = false
    private(set) var isPlayingDownloadedMusic = false
    private(set) var musicBitrate: MusicAudioBitrate?
    private(set) var musicArtistThumbnailURL: URL?
    private var musicQueue = MusicQueue()
    var currentMusicTrack: MusicSearchTrack? {
        isMusicPlayback ? musicQueue.current : nil
    }
    var hasPreviousMusicTrack: Bool { isMusicPlayback && musicQueue.previousIndex != nil }
    var hasNextMusicTrack: Bool { isMusicPlayback && musicQueue.nextIndex != nil }
    var canShuffleMusic: Bool { isMusicPlayback && musicQueue.count > 1 }
    var isMusicShuffleOn: Bool { musicQueue.isShuffled }
    var isMusicRepeatOn: Bool { musicQueue.repeats }
    /// Cached artwork for the current video. Used both to populate `MPNowPlayingInfoCenter`
    /// (lock-screen + Control Center) and (in the future) any in-app UI that wants a UIImage rather
    /// than the SwiftUI `Image`. Refreshed when the current video changes.
    private(set) var currentArtwork: UIImage?
    private(set) var loadState: LoadState = .idle
    private(set) var isPlaying: Bool = false
    private(set) var playbackCompletionID = UUID()
    private(set) var elapsed: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var playbackSpeed: Float
    private(set) var isHoldingPlaybackBoost = false
    private(set) var playbackResolution: Int?
    private(set) var selectedStreamResolution: Int?
    private(set) var vlcPlayback: VLCKitPlayback?
    private(set) var stagedVLCPlayback: VLCKitPlayback?
    private(set) var isAirPlayMode = false
    private(set) var isExternalPlaybackActive = false
    private(set) var youtubeSubtitleTracks: [RemoteSubtitle] = []
    private(set) var youtubeSubtitleListState: YouTubeSubtitleListState = .idle
    private(set) var selectedYouTubeSubtitleID: String?
    private(set) var isLoadingYouTubeSubtitleTrack = false
    var youtubeSubtitleLoadFailed = false
    var canLoadYouTubeSubtitles: Bool {
        canChangePlaybackOptions && !isFromURLFile && !isMusicPlayback && !isAirPlayMode && currentVideo?.isLive == false
    }
    var youtubeSubtitleText: String? {
        guard canLoadYouTubeSubtitles, selectedYouTubeSubtitleID != nil else { return nil }
        return youtubeSubtitleCues.last { $0.start <= elapsed && elapsed < $0.end }?.text
    }
    var airPlayHandoffFailed = false
    var canUseAirPlay: Bool {
        loadState == .readyToPlay && !isChangingResolution && (isAirPlayMode || (vlcPlayback != nil && currentVLCSource != nil))
    }
    var resolutionChangeFailed = false
    var streamResolutionOptions: [Int] {
        guard loadState == .readyToPlay, activeStreamKind != nil, !isChangingResolution, !isAirPlayMode else { return [] }
        if let activeHLSPlayback { return activeHLSPlayback.resolutions }
        let resolutions = Set(fixedStreamCandidates.compactMap(\.resolution).filter { $0 > 0 })
        return resolutions.count > 1 ? resolutions.sorted(by: >) : []
    }
    var miniPlayerVisible: Bool = false
    var fullScreenPresented: Bool = false
    var canChangePlaybackOptions: Bool {
        loadState == .readyToPlay && !isChangingResolution && (vlcPlayback != nil || player.currentItem != nil)
    }

    // MARK: - AVPlayer

    /// `AVQueuePlayer` to unlock `advanceToNextItem()` and queue introspection for future preload.
    /// IMPORTANT: don't use `replaceCurrentItem(with:)` to load tracks — it's a no-op on
    /// `AVQueuePlayer` when the internal queue is empty (which is our usual state). Use the
    /// `removeAllItems()` + `insert(_:after:)` pattern via `swap(to:)` below.
    let player = AVQueuePlayer()

    // MARK: - Collaborators

    let queue: QueueManager
    private let preferences: UserPreferences
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "PlayerStateManager")

    /// Sticky "this queue is endless" intent. Set to `true` whenever the user loads a video
    /// without explicitly skipping recommendations (Home / Search / Mini-player / row taps),
    /// and `false` for curated batch actions like playlist's Play all / Shuffle all. Drives:
    ///   1. The per-load `fillQueueWithRecommendations` call in `resolveAndPlay`.
    ///   2. The auto-advance dead-end recovery in `playNext()` — when the queue runs out and
    ///      repeat is off, we fire a fresh recs fetch using the queue's last item as a seed,
    ///      then advance once new items land. That gives the requested "endless queue" feel:
    ///      whenever you reach the latest item, recommendations refill behind it.
    private var queueAcceptsRecommendations = true

    private var playbackResolutionTask: Task<Void, Never>?
    private var resolutionChangeTask: Task<Void, Never>?
    private var hlsPlaylistTask: Task<Void, Never>?
    private var isChangingResolution = false
    private var isFinishingHandoff = false
    private var currentVLCSource: VLCSource?
    private var activeStreamKind: StreamCandidate.Kind?
    private var activeHLSPlayback: HLSPlayback?
    private var fixedStreamCandidates: [StreamCandidate] = []
    private var streamWasPaused = false
    private var streamResumeCheck: Task<Void, Never>?
    @ObservationIgnored private var isInBackground = false
    @ObservationIgnored private weak var backgroundVideoPlayback: VLCKitPlayback?
    @ObservationIgnored private var foregroundVideoCheck: Task<Void, Never>?
    @ObservationIgnored private var foregroundVideoResume: ForegroundVideoResume?
    @ObservationIgnored private var videoResumePreparation: Task<Void, Never>?
    private(set) var isWaitingForVideoResume = false
    private var streamRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var requiresBufferedStreamRecovery = false
    private var resumeAfterStreamRecovery = false
    private var streamRecoveryPosition: TimeInterval?
    private var shouldRecordWatchHistory = false
    private var thumbnailProgressByID: [String: Double] = [:]
    private var linkProgressID: String?
    @ObservationIgnored private var watchHistoryWrite: Task<Void, Never>?
    @ObservationIgnored private var lastThumbnailSampleTime: TimeInterval?
    @ObservationIgnored private weak var nativeProgressItem: AVPlayerItem?
    @ObservationIgnored private var nativePlaybackDiagnosticTask: Task<Void, Never>?
    @ObservationIgnored private var nextPlaybackDiagnosticSample = ContinuousClock.now
    @ObservationIgnored private var lastPlaybackDiagnostic: (file: URL, message: String)?
    @ObservationIgnored private lazy var playbackPathMonitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "FreeTube.playbackDiagnostics"))
        return monitor
    }()
    private struct WatchHistoryPlayback {
        let videoID: String
        var report: WatchHistorySyncService.WatchTimeReporter?
        var lastSample: TimeInterval?
        var unreportedStart: TimeInterval?
        var seekPosition: TimeInterval?
        var lastReport: (position: TimeInterval, state: WatchHistorySyncService.PlaybackState)?
    }
    private var watchHistoryPlayback: WatchHistoryPlayback?
    private var seekTask: Task<Void, Never>?
    private var finishWatchHistoryAfterSeek = false
    private var watchHistoryTimeJumpObserver: NSObjectProtocol?
    private var vlcTracks: [PlaybackTrackKind: [PlaybackTrack]] = [:]
    private var nativeTrackGroups: [PlaybackTrackKind: AVMediaSelectionGroup] = [:]
    private var nativeMediaSelection: AVMediaSelection?
    private var nativeMediaSelectionObserver: NSObjectProtocol?
    private var nativeTrackLoadTask: Task<Void, Never>?
    private var youtubeSubtitleListTask: Task<Void, Never>?
    private var youtubeSubtitleCueTask: Task<Void, Never>?
    private var youtubeSubtitleCues: [PlaybackSubtitleCue] = []
    private var timeObserver: Any?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var statusCancellable: AnyCancellable?
    private var endObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var presentationSizeObservation: NSKeyValueObservation?
    private var itemErrorLogObservation: NSObjectProtocol?
    private var musicAccessLogObservation: NSObjectProtocol?
    private var musicBitrateTask: Task<Void, Never>?
    private var musicArtistThumbnailTask: Task<Void, Never>?
    private var musicHLSFormatEstimate: MusicAudioBitrate?
    private var pendingMusicDownloadSource: MusicAudioCandidate?
    private var nextMusicBitrateSampleTime: ContinuousClock.Instant = .now
    private var playerErrorObservation: NSKeyValueObservation?
    private var defaultRateObservation: NSKeyValueObservation?
    private var externalPlaybackObservation: NSKeyValueObservation?
    init(
        queue: QueueManager? = nil,
        preferences: UserPreferences? = nil
    ) {
        self.queue = queue ?? QueueManager()
        self.preferences = preferences ?? UserPreferences()
        let savedSpeed = Float(self.preferences.playbackRate)
        playbackSpeed = savedSpeed.isFinite && savedSpeed > 0 ? savedSpeed : 1
        // Keep the audio track running when the player view goes off-screen (popup minimize, app
        // backgrounded). Without this, AVPlayer pauses video tracks as soon as their pixel buffer
        // pipeline is no longer visible, which manifests as "audio cuts out the moment you collapse
        // the mini-player." Pairs with the `.playback` AVAudioSession configured at launch.
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.allowsExternalPlayback = false
        // Restore the last-used playback speed. `defaultRate` is what `AVPlayerViewController`'s
        // speed menu writes, and `AVPlayer.play()` resumes at this rate (not the transient `rate`).
        // Setting it *before* installObservers keeps the KVO from firing back and re-saving the
        // same value during launch.
        player.defaultRate = playbackSpeed
        installObservers()
        Task { [weak self] in
            do {
                let saved = try await PersistenceWriter.shared.loadWatchProgress()
                self?.thumbnailProgressByID.merge(saved) { current, _ in current }
            } catch {
                self?.log.error("Could not load thumbnail progress: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Tear-down hook for tests / app lifecycle. Call before releasing the manager. We avoid `deinit`
    /// here so we don't have to reach into main-actor-isolated state from a nonisolated context.
    func tearDownObservers() {
        resetStreamResolution()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let watchHistoryTimeJumpObserver { NotificationCenter.default.removeObserver(watchHistoryTimeJumpObserver) }
        if let nativeMediaSelectionObserver { NotificationCenter.default.removeObserver(nativeMediaSelectionObserver) }
        timeObserver = nil
        endObserver = nil
        watchHistoryTimeJumpObserver = nil
        nativeMediaSelectionObserver = nil
        presentationSizeObservation?.invalidate()
        externalPlaybackObservation?.invalidate()
    }

    // MARK: - Public commands

    func trackMenu(for kind: PlaybackTrackKind) -> TrackMenu? {
        guard canChangePlaybackOptions else { return nil }
        if let playback = vlcPlayback {
            guard let tracks = vlcTracks[kind], !tracks.isEmpty else { return nil }
            return TrackMenu(tracks: tracks, allowsOff: kind == .subtitle) { [weak self, weak playback] id in
                guard let self, let playback, self.vlcPlayback === playback, canChangePlaybackOptions else { return }
                if kind == .subtitle { clearYouTubeSubtitleSelection() }
                playback.selectTrack(id, for: kind)
            }
        }

        guard let item = player.currentItem, let group = nativeTrackGroups[kind] else { return nil }
        let options = group.options.filter(\.isPlayable)
        guard !options.isEmpty else { return nil }
        let selected = nativeMediaSelection?.selectedMediaOption(in: group)
        let tracks = options.enumerated().map { index, option in
            PlaybackTrack(id: String(index), title: option.displayName, isSelected: option == selected)
        }
        return TrackMenu(tracks: tracks, allowsOff: kind == .subtitle && group.allowsEmptySelection) { [weak self, weak item] id in
            guard let self, let item, player.currentItem === item, vlcPlayback == nil, canChangePlaybackOptions else { return }
            if let id {
                guard let index = Int(id), options.indices.contains(index) else { return }
                if kind == .subtitle { clearYouTubeSubtitleSelection() }
                item.select(options[index], in: group)
            } else if kind == .subtitle && group.allowsEmptySelection {
                clearYouTubeSubtitleSelection()
                item.select(nil, in: group)
            }
            nativeMediaSelection = item.currentMediaSelection
        }
    }

    func preloadYouTubeSubtitles() {
        guard fullScreenPresented, youtubeSubtitleListState == .idle else { return }
        findYouTubeSubtitles()
    }

    func findYouTubeSubtitles() {
        guard canLoadYouTubeSubtitles, let videoID = currentVideo?.id,
              youtubeSubtitleListState == .idle || youtubeSubtitleListState == .failed else { return }
        youtubeSubtitleListState = .loading
        youtubeSubtitleListTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let tracks = try? await YtDlpInfoService().youtubeSubtitles(videoID: videoID)
            guard !Task.isCancelled, let self else { return }
            youtubeSubtitleListTask = nil
            if let tracks {
                youtubeSubtitleTracks = tracks
                youtubeSubtitleListState = tracks.isEmpty ? .unavailable : .ready
            } else {
                youtubeSubtitleListState = .failed
            }
        }
    }

    func selectYouTubeSubtitle(_ id: String) {
        guard canLoadYouTubeSubtitles, !isLoadingYouTubeSubtitleTrack, selectedYouTubeSubtitleID != id,
              let track = youtubeSubtitleTracks.first(where: { $0.id == id }) else { return }
        isLoadingYouTubeSubtitleTrack = true
        youtubeSubtitleCueTask = Task { [weak self] in
            let cues = try? await YtDlpInfoService().loadSubtitleCues(for: track)
            guard !Task.isCancelled, let self else { return }
            isLoadingYouTubeSubtitleTrack = false
            youtubeSubtitleCueTask = nil
            if let cues {
                selectedYouTubeSubtitleID = track.id
                youtubeSubtitleCues = cues
                if !isAirPlayMode { disableStreamSubtitles() }
            } else {
                // The timed-text URL is temporary. Let the next attempt fetch fresh URLs.
                youtubeSubtitleTracks = []
                youtubeSubtitleListState = .failed
                youtubeSubtitleLoadFailed = true
            }
        }
    }

    func turnOffSubtitles() {
        guard canLoadYouTubeSubtitles else { return }
        clearYouTubeSubtitleSelection()
        disableStreamSubtitles()
    }

    private func clearYouTubeSubtitleSelection() {
        youtubeSubtitleCueTask?.cancel()
        youtubeSubtitleCueTask = nil
        isLoadingYouTubeSubtitleTrack = false
        selectedYouTubeSubtitleID = nil
        youtubeSubtitleCues = []
    }

    private func disableStreamSubtitles() {
        if let vlcPlayback, vlcTracks[.subtitle]?.contains(where: \.isSelected) == true {
            vlcPlayback.selectTrack(nil, for: .subtitle)
        } else if vlcPlayback == nil, let item = player.currentItem,
                  let group = nativeTrackGroups[.subtitle], group.allowsEmptySelection {
            item.select(nil, in: group)
            nativeMediaSelection = item.currentMediaSelection
        }
    }

    func changePlaybackSpeed(to speed: Float) {
        guard canChangePlaybackOptions, speed.isFinite, speed > 0 else { return }
        endPlaybackBoost()
        player.defaultRate = speed
        storePlaybackSpeed(speed)
        if vlcPlayback == nil, player.timeControlStatus != .paused {
            player.rate = speed
        }
    }

    func beginPlaybackBoost() {
        guard !isHoldingPlaybackBoost, fullScreenPresented, canChangePlaybackOptions,
              !isAirPlayMode, currentVideo?.isLive == false,
              vlcPlayback?.isPlaying ?? (player.timeControlStatus == .playing) else { return }

        isHoldingPlaybackBoost = true
        if let vlcPlayback {
            vlcPlayback.setPlaybackSpeed(2)
        } else {
            player.rate = 2
        }
    }

    func endPlaybackBoost() {
        guard isHoldingPlaybackBoost else { return }
        isHoldingPlaybackBoost = false
        if let vlcPlayback {
            vlcPlayback.setPlaybackSpeed(playbackSpeed)
        } else if player.currentItem != nil, player.timeControlStatus != .paused {
            player.rate = player.defaultRate
        }
    }

    private func storePlaybackSpeed(_ speed: Float) {
        guard speed != playbackSpeed else { return }
        playbackSpeed = speed
        preferences.playbackRate = Double(speed)
        vlcPlayback?.setPlaybackSpeed(speed)
    }

    /// Play an already downloaded From URL file using its explicit path.
    /// Synthetic video metadata still drives the player and Now Playing controls.
    func loadLocalFile(
        at fileURL: URL, originalURL: String, title: String, source: String?, thumbnailURL: URL?,
        resumeFromDeviceHistory: Bool = false
    ) {
        log.info("loadLocalFile path=\(fileURL.path, privacy: .public) title=\"\(title, privacy: .public)\"")
        playbackResolutionTask?.cancel()
        playbackResolutionTask = nil
        resetStreamResolution(keepingAirPlay: isAirPlayMode)
        if isPlaying { pause() }
        if !player.items().isEmpty { player.removeAllItems() }

        // Synthetic Video so the existing mini-player + FullScreenPlayer chrome (which read
        // `currentVideo` everywhere) work without conditional branches. Channel name reuses
        // the extractor ("YouTube", "Vimeo", …) — closest analogue for arbitrary URLs.
        let synthetic = Video(
            id: "fetch-" + UUID().uuidString,
            title: title,
            channelID: "",
            channelName: source ?? "Link",
            channelThumbnailURL: nil,
            thumbnailURL: thumbnailURL,
            duration: nil,
            viewCount: nil,
            publishedAt: nil,
            descriptionSnippet: nil,
            isLive: false,
            isShort: false
        )
        currentVideo = synthetic
        isFromURLFile = true
        isMusicPlayback = false
        musicQueue.removeAll()
        let progressID = Self.thumbnailProgressID(forLink: originalURL)
        linkProgressID = progressID
        // Bypass the queue's YouTube-related tracking — URL files don't participate in the
        // recommendation chain. setCurrent appends to the queue dataset for upcoming-up UI;
        // we just zero it for arbitrary files.
        queueAcceptsRecommendations = false
        miniPlayerVisible = true
        elapsed = 0
        duration = 0
        refreshArtwork(for: synthetic)

        loadState = .resolving
        fullScreenPresented = true
        playbackResolutionTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let startAt = resumeFromDeviceHistory ? await self.deviceResumePosition(for: progressID) : 0
            await self.resolveAndPlay(
                video: synthetic, fileURL: fileURL, autoplay: true, skipRecommendations: true,
                startAt: StartPosition(seconds: startAt)
            )
        }
    }

    /// Plays one Music result, preferring its saved audio file when available.
    func loadMusic(_ track: MusicSearchTrack) {
        playMusicPlaylist([track])
    }

    /// Takes a snapshot so editing a saved playlist cannot change the active playback order.
    func playMusicPlaylist(_ tracks: [MusicSearchTrack], startingAt index: Int = 0) {
        guard tracks.indices.contains(index) else { return }
        musicQueue.replace(with: tracks, startingAt: index)
        playMusicQueueTrack(at: index, expandPlayer: true)
    }

    func toggleMusicShuffle() {
        guard canShuffleMusic else { return }
        musicQueue.toggleShuffle()
    }

    func toggleMusicRepeat() {
        guard isMusicPlayback else { return }
        musicQueue.repeats.toggle()
    }

    private func playMusicQueueTrack(at index: Int, expandPlayer: Bool) {
        guard let track = musicQueue.select(at: index) else { return }
        let video = Video(
            id: track.id, title: track.title, channelID: "", channelName: track.artist,
            channelThumbnailURL: nil, thumbnailURL: track.thumbnailURL, duration: track.duration,
            viewCount: nil, publishedAt: nil, descriptionSnippet: nil, isLive: false, isShort: false
        )
        load(video, skipRecommendations: true, expandPlayer: expandPlayer, musicPlayback: true)
        guard let channelID = track.artistChannelID else { return }
        let videoID = track.id
        musicArtistThumbnailTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let service = ChannelService(client: .anonymousPlayback)
            let thumbnailURL = try? await service.fetchChannelThumbnail(id: channelID)
            guard !Task.isCancelled, let self, self.isMusicPlayback, self.currentVideo?.id == videoID else { return }
            self.musicArtistThumbnailURL = thumbnailURL
            self.musicArtistThumbnailTask = nil
        }
    }

    /// Loads a YouTube video and opens the player. When history resume is enabled, the YouTube
    /// account position takes priority over the local fallback. Explicit positions still work.
    func load(
        _ video: Video,
        autoplay: Bool = true,
        skipRecommendations: Bool = false,
        startAt: TimeInterval = 0,
        historyPosition: TimeInterval? = nil,
        resumeFromLocalHistory: Bool = false,
        resumeFromDeviceHistory: Bool = false,
        expandPlayer: Bool = true,
        musicPlayback: Bool = false
    ) {
        let requestedStart = startAt == 0 ? (historyPosition ?? 0) : startAt
        log.info("load(\(video.id, privacy: .public)) autoplay=\(autoplay, privacy: .public) skipRecs=\(skipRecommendations, privacy: .public) startAt=\(requestedStart, privacy: .public)s")
        queueAcceptsRecommendations = !skipRecommendations
        playbackResolutionTask?.cancel()
        if historyPosition != nil { saveCurrentThumbnailProgress() }
        resetStreamResolution(keepingAirPlay: isAirPlayMode && !musicPlayback)
        // Stop the previous video while the selected video's playback URL resolves.
        if isPlaying {
            log.info("load: pausing current playback before resolving new video")
            pause()
        }
        if !player.items().isEmpty {
            log.debug("load: clearing AVQueuePlayer items (\(self.player.items().count, privacy: .public) entries)")
            player.removeAllItems()
        }
        currentVideo = video
        isFromURLFile = false
        isMusicPlayback = musicPlayback
        if !musicPlayback { musicQueue.removeAll() }
        shouldRecordWatchHistory = !musicPlayback
        // Keep the queue coherent. Fresh taps from search/home append the video; subsequent calls
        // from `playNext()` / `playPrevious()` find it already there and just update `currentIndex`.
        if !musicPlayback { queue.setCurrent(video) }
        miniPlayerVisible = true
        loadState = .resolving
        if expandPlayer { fullScreenPresented = true }
        // Wipe transport state from the previous video so a stray time-observer tick during the
        // transition (the periodic callback can fire AFTER currentVideo flips but BEFORE the new
        // AVPlayerItem is installed) doesn't carry the old item's elapsed/duration into a save —
        // that's what showed phantom progress bars on cells the user never played.
        elapsed = 0
        duration = 0
        refreshArtwork(for: video)
        playbackResolutionTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if musicPlayback {
                await self.startMusicPlayback(videoID: video.id)
                return
            }
            if let historyPosition, !video.isLive, startAt == 0 {
                let devicePosition = await self.deviceResumePosition(for: video.id)
                await self.resolveAndPlay(
                    video: video, autoplay: autoplay, skipRecommendations: skipRecommendations,
                    startAt: StartPosition(seconds: historyPosition, deviceFallback: devicePosition)
                )
                return
            }
            var requestedPosition = startAt
            if resumeFromLocalHistory || resumeFromDeviceHistory, startAt == 0, !video.isLive {
                if !resumeFromDeviceHistory, let accountPosition = await HistoryService().resumePosition(for: video) {
                    requestedPosition = accountPosition
                } else {
                    requestedPosition = await self.deviceResumePosition(for: video.id)
                }
            }
            let position = !video.isLive && requestedPosition.isFinite && requestedPosition > 0
                && (video.duration.map { $0 <= 0 || requestedPosition < $0 } ?? true) ? requestedPosition : 0
            await self.resolveAndPlay(
                video: video, autoplay: autoplay, skipRecommendations: skipRecommendations,
                startAt: StartPosition(seconds: position)
            )
        }
    }

    private func recordWatchHistoryIfNeeded(at time: TimeInterval) {
        guard shouldRecordWatchHistory, let video = currentVideo else { return }
        shouldRecordWatchHistory = false
        enqueueWatchHistoryWrite(for: video, id: video.id)
        startWatchHistorySync(videoID: video.id, at: time)
    }

    // MARK: - Thumbnail progress

    private func deviceResumePosition(for progressID: String) async -> TimeInterval {
        guard !Task.isCancelled else { return 0 }
        // A video switch can enqueue a final progress save before this lookup.
        await watchHistoryWrite?.value
        guard !Task.isCancelled else { return 0 }
        do {
            return try await PersistenceWriter.shared.watchResumePosition(for: progressID) ?? 0
        } catch {
            log.error("Could not read watch progress: \(String(describing: error), privacy: .public)")
            return 0
        }
    }

    static func thumbnailProgressID(forLink url: String) -> String { "link:\(url)" }

    var currentThumbnailProgressID: String? {
        guard !isMusicPlayback, let video = currentVideo, !video.isLive else { return nil }
        return linkProgressID ?? video.id
    }

    func thumbnailProgress(for id: String) -> Double? { thumbnailProgressByID[id] }

    func saveCurrentThumbnailProgress() {
        guard let position = currentWatchHistoryTime else { return }
        saveThumbnailProgress(at: position, force: true)
    }

    private func saveThumbnailProgress(
        at position: TimeInterval, mediaDuration: TimeInterval? = nil, force: Bool = false, completed: Bool = false
    ) {
        guard loadState == .readyToPlay, !isChangingResolution, !isFinishingHandoff,
              completed || seekTask == nil, let video = currentVideo, let id = currentThumbnailProgressID,
              position.isFinite, position >= 0 else { return }
        let measuredDuration = mediaDuration ?? vlcPlayback?.duration ?? player.currentItem?.duration.seconds
        guard let total = [measuredDuration, duration, video.duration].compactMap({ $0 })
            .first(where: { $0.isFinite && $0 > 0 }) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if !completed {
            // A new load can report zero before decoding. Keep the old progress until playback starts.
            if force {
                guard lastThumbnailSampleTime != nil else { return }
            } else {
                guard position > 0, lastThumbnailSampleTime.map({ now - $0 >= 5 }) ?? true else { return }
            }
        }
        lastThumbnailSampleTime = completed ? nil : now
        let savedPosition = completed ? total : min(position, total)
        let fraction = savedPosition / total
        guard thumbnailProgressByID[id] != fraction else { return }
        thumbnailProgressByID[id] = fraction
        enqueueWatchHistoryWrite(for: video, id: id, progress: (savedPosition, total))
    }

    private func enqueueWatchHistoryWrite(
        for video: Video, id: String, progress: (position: TimeInterval, duration: TimeInterval)? = nil
    ) {
        // Keep pause/seek/switch writes in playback order even while the persistence actor starts up.
        let previous = watchHistoryWrite
        watchHistoryWrite = Task { [log] in
            await previous?.value
            do {
                try await PersistenceWriter.shared.upsertWatchHistory(
                    videoID: id, title: video.title, channelName: video.channelName,
                    thumbnailURL: video.thumbnailURL, progress: progress
                )
            } catch {
                log.error("Could not save watch history: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func startWatchHistorySync(videoID: String, at time: TimeInterval? = nil) {
        guard let report = WatchHistorySyncService.shared.beginPlayback(videoID: videoID) else {
            watchHistoryPlayback = nil
            return
        }
        watchHistoryPlayback = WatchHistoryPlayback(videoID: videoID, report: report)
        if let time { collectWatchHistorySample(at: time) }
    }

    private func resumeWatchHistorySyncIfNeeded(at time: TimeInterval) {
        guard let playback = watchHistoryPlayback, playback.videoID == currentVideo?.id,
              playback.report == nil else { return }
        startWatchHistorySync(videoID: playback.videoID, at: time)
    }

    private func sampleWatchHistory(at time: TimeInterval) {
        guard vlcPlayback?.isPlaying ?? (player.timeControlStatus == .playing) else { return }
        collectWatchHistorySample(at: time)
        guard let playback = watchHistoryPlayback, let start = playback.unreportedStart,
              let end = playback.lastSample else { return }
        // Send the first measured segment promptly, then batch up to 30 media seconds.
        if playback.lastReport == nil || end - start >= 30 {
            reportWatchHistory(.playing)
        }
    }

    private func collectWatchHistorySample(at time: TimeInterval) {
        guard seekTask == nil, let playback = watchHistoryPlayback, playback.report != nil,
              playback.videoID == currentVideo?.id,
              time.isFinite, time >= 0 else { return }
        if let previous = playback.lastSample {
            let delta = time - previous
            if delta < 0 || delta > 1.25 {
                // Close the existing segment before starting again across a clock jump.
                reportWatchHistory(.playing)
            } else if delta > 0, playback.unreportedStart == nil {
                watchHistoryPlayback?.unreportedStart = previous
            }
        }
        watchHistoryPlayback?.lastSample = time
    }

    private func reportWatchHistory(_ state: WatchHistorySyncService.PlaybackState) {
        guard let playback = watchHistoryPlayback, let report = playback.report else { return }
        let segment: ClosedRange<TimeInterval>
        if let start = playback.unreportedStart, let end = playback.lastSample, end > start {
            segment = start...end
        } else if state != .playing, let position = playback.seekPosition,
                  playback.lastReport?.position != position || playback.lastReport?.state != state {
            // A confirmed seek changes the resume position without adding watched time.
            segment = position...position
        } else if let lastReport = playback.lastReport, state != .playing, state != lastReport.state {
            // Send a pause or end at the same position if the watched segment was already sent.
            segment = lastReport.position...lastReport.position
        } else if state == .finished, let position = playback.lastSample {
            segment = position...position
        } else {
            return
        }
        watchHistoryPlayback?.unreportedStart = nil
        watchHistoryPlayback?.seekPosition = nil
        watchHistoryPlayback?.lastReport = (segment.upperBound, state)
        report(segment, state)
    }

    private var currentWatchHistoryTime: TimeInterval? {
        if let resume = foregroundVideoResume, vlcPlayback === resume.playback { return resume.position }
        return vlcPlayback?.elapsed ?? player.currentItem?.currentTime().seconds
    }

    private func flushWatchHistory(
        at time: TimeInterval? = nil, state: WatchHistorySyncService.PlaybackState
    ) {
        guard seekTask == nil else { return }
        if let time, watchHistoryPlayback?.lastSample != nil {
            collectWatchHistorySample(at: time)
        }
        reportWatchHistory(state)
        watchHistoryPlayback?.lastSample = nil
        if state == .finished { watchHistoryPlayback?.report = nil }
    }

    private func finishPausedWatchHistory(at time: TimeInterval? = nil) {
        guard watchHistoryPlayback?.report != nil else { return }
        if let seekTask {
            finishWatchHistoryAfterSeek = true
            WatchHistorySyncService.shared.prepareHistoryRefresh(after: seekTask)
        } else {
            flushWatchHistory(at: time, state: .finished)
        }
    }

    private func endWatchHistory(at time: TimeInterval? = nil) {
        cancelPendingSeek()
        flushWatchHistory(at: time, state: .finished)
        watchHistoryPlayback = nil
    }

    private func recordWatchHistorySeek(at position: TimeInterval) {
        guard loadState == .readyToPlay, !isChangingResolution, !isFinishingHandoff,
              let video = currentVideo, !video.isLive,
              let history = watchHistoryPlayback, history.videoID == video.id,
              position.isFinite, position >= 0 else { return }
        let isPaused = finishWatchHistoryAfterSeek
            || (vlcPlayback.map { !$0.isPlaying } ?? (player.timeControlStatus == .paused))
        if isPaused, history.report == nil {
            // A seek while already paused needs its own final report if the position changed.
            if let previousPosition = history.lastReport?.position, abs(previousPosition - position) <= 0.001 {
                return
            }
            startWatchHistorySync(videoID: video.id)
        }
        watchHistoryPlayback?.seekPosition = position
        if isPaused { finishPausedWatchHistory() }
    }

    private func cancelPendingSeek() {
        seekTask?.cancel()
        seekTask = nil
        finishWatchHistoryAfterSeek = false
    }

    func didEnterBackground() {
        isInBackground = true
        let previousResume = foregroundVideoResume
        cancelVideoResumePreparation()
        foregroundVideoCheck?.cancel()
        foregroundVideoCheck = nil
        if canRecoverForegroundVideo, let playback = vlcPlayback, playback.displayedVideoFrames > 0,
           isPlaying || backgroundVideoPlayback === playback
               || (previousResume?.playback === playback && previousResume?.automaticallyResumes == true) {
            backgroundVideoPlayback = playback
        } else {
            backgroundVideoPlayback = nil
            if !isPlaying, let playback = vlcPlayback, playback.displayedVideoFrames > 0 {
                let savedResume = previousResume.flatMap { $0.playback === playback ? $0 : nil }
                foregroundVideoResume = ForegroundVideoResume(
                    playback: playback, position: savedResume?.position ?? playback.elapsed,
                    needsManualRetry: savedResume?.needsManualRetry == true
                )
                playback.holdPausedForForegroundResume()
            }
        }
        saveCurrentThumbnailProgress()
    }

    func didBecomeActive() {
        isInBackground = false
        resumeVLCVideoAfterBackground()
    }

    private func resumeVLCVideoAfterBackground() {
        guard !isInBackground, let playback = vlcPlayback, !playback.isPictureInPictureActive else { return }
        if backgroundVideoPlayback === playback {
            checkForegroundVideo(playback)
            return
        }
        if foregroundVideoResume?.playback === playback {
            playback.holdPausedForForegroundResume()
            if isWaitingForVideoResume { play() }
            else if !isPlaying { _ = prepareVideoAfterBackground() }
        }
    }

    func play() {
        log.info("play()")
        guard !isFinishingHandoff else { return }
        if streamRecoveryTask != nil {
            resumeAfterStreamRecovery = true
            isPlaying = true
            return
        }
        if canRecoverStream, case .failed = loadState {
            recoverPlayback(reason: "previous playback failed", requireBufferedVideo: requiresBufferedStreamRecovery)
            return
        }
        if case .failed = loadState, !isInBackground, canRecoverLocalVideo,
           let source = currentVLCSource, let position = streamRecoveryPosition {
            recoverPlayback(reason: "retrying downloaded video", from: position, requireBufferedVideo: true, localSource: source)
            return
        }
        guard loadState == .readyToPlay else { return }
        if let resume = foregroundVideoResume, vlcPlayback === resume.playback {
            if !isInBackground, resume.playback.isPictureInPictureActive {
                isWaitingForVideoResume = true
                return
            }
            if resume.needsManualRetry {
                guard !isInBackground else { return }
                if canRecoverStream {
                    recoverPlayback(reason: "retrying foreground playback", from: resume.position, requireBufferedVideo: true)
                    return
                }
                guard canRecoverLocalVideo else { return }
                foregroundVideoResume?.needsManualRetry = false
            }
            if resume.automaticallyResumes, let source = currentVLCSource, Self.streamHasExpired(source.urls) {
                discardForegroundVideoReplacement()
                retainForegroundPositionForRetry()
                return
            }
        }
        if prepareVideoAfterBackground() {
            isWaitingForVideoResume = true
            return
        }
        if prepareStreamResume() { return }
        if let resume = foregroundVideoResume, let replacement = resume.replacement,
           resume.isReady, stagedVLCPlayback === replacement, let source = currentVLCSource {
            beginVerifiedForegroundPlayback(resume, replacement: replacement, source: source)
            return
        }
        foregroundVideoResume = nil
        startCurrentPlayback()
    }

    private func startCurrentPlayback() {
        finishWatchHistoryAfterSeek = false
        if let vlcPlayback {
            resumeWatchHistorySyncIfNeeded(at: vlcPlayback.elapsed)
            vlcPlayback.play()
            if isInBackground, canRecoverForegroundVideo, vlcPlayback.displayedVideoFrames > 0 {
                backgroundVideoPlayback = vlcPlayback
            }
        } else if !isAirPlayMode, let source = currentVLCSource, currentVideo?.isLive == false {
            guard !isChangingResolution else { return }
            beginResolutionChange { [weak self] in
                guard let self else { return }
                if await self.startVLC(source, selection: self.selectedStreamResolution) { self.play() }
                else if !Task.isCancelled { self.showPlaybackFailure() }
            }
            return
        } else {
            player.play()
        }
        isPlaying = true
    }

    func pause(finalizingWatchHistory: Bool = true) {
        log.info("pause()")
        guard !isFinishingHandoff else { return }
        cancelForegroundVideoCheck()
        cancelStreamResumeCheck()
        foregroundVideoResume?.automaticallyResumes = false
        if videoResumePreparation != nil { cancelVideoResumePreparation(keepingPosition: true) }
        isWaitingForVideoResume = false
        if streamRecoveryTask != nil {
            resumeAfterStreamRecovery = false
            isPlaying = false
            return
        }
        if canRecoverStream, loadState == .readyToPlay { streamWasPaused = true }
        saveCurrentThumbnailProgress()
        if finalizingWatchHistory {
            finishPausedWatchHistory(at: currentWatchHistoryTime)
        } else {
            flushWatchHistory(at: currentWatchHistoryTime, state: .paused)
        }
        if let vlcPlayback { vlcPlayback.pause() } else { player.pause() }
        endPlaybackBoost()
        isPlaying = false
    }

    func togglePlayPause() {
        log.info("togglePlayPause() (isPlaying=\(self.isPlaying, privacy: .public))")
        (isPlaying || isWaitingForVideoResume) ? pause() : play()
    }

    func seek(to seconds: TimeInterval, completion: (() -> Void)? = nil) {
        guard seconds.isFinite, !isFinishingHandoff, streamRecoveryTask == nil else {
            completion?()
            return
        }
        let playback = vlcPlayback
        let item = player.currentItem
        guard playback == nil ? item != nil : loadState == .readyToPlay else {
            completion?()
            return
        }
        cancelVideoResumePreparation()
        let finishAfterSeek = finishWatchHistoryAfterSeek || !isPlaying
            || !(playback?.isPlaying ?? (player.timeControlStatus != .paused))
        cancelPendingSeek()
        saveCurrentThumbnailProgress()
        finishWatchHistoryAfterSeek = finishAfterSeek
        flushWatchHistory(at: currentWatchHistoryTime, state: isPlaying ? .playing : .paused)
        log.info("seek(to: \(seconds, privacy: .public)s)")
        seekTask = Task { [weak self] in
            defer { completion?() }
            guard let self, !Task.isCancelled else { return }
            let position: TimeInterval?
            if let playback, vlcPlayback === playback {
                position = await playback.seek(to: seconds)
            } else if playback == nil, let item, player.currentItem === item {
                let time = CMTime(seconds: seconds, preferredTimescale: 600)
                let didSeek = await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                position = didSeek ? item.currentTime().seconds : nil
            } else {
                position = nil
            }
            guard !Task.isCancelled else { return }
            seekTask = nil
            defer { finishWatchHistoryAfterSeek = false }
            guard vlcPlayback === playback, playback != nil || player.currentItem === item else { return }
            if let position {
                saveThumbnailProgress(at: position, force: true)
                recordWatchHistorySeek(at: position)
            } else if finishWatchHistoryAfterSeek {
                finishPausedWatchHistory(at: currentWatchHistoryTime)
            }
        }
        if finishAfterSeek, watchHistoryPlayback != nil, let seekTask {
            WatchHistorySyncService.shared.prepareHistoryRefresh(after: seekTask)
        }
    }

    func seekRelative(by delta: TimeInterval) {
        log.info("seekRelative(by: \(delta, privacy: .public)s)")
        seek(to: max(0, min(elapsed + delta, duration)))
    }

    func changeStreamResolution(to resolution: Int?) {
        let options = streamResolutionOptions
        guard !options.isEmpty, resolution != selectedStreamResolution,
              resolution.map(options.contains) ?? true else { return }

        let quality = DownloadManager.shared.currentStreamingQuality
        let candidates = fixedStreamCandidates.filter { candidate in
            if let resolution { return candidate.resolution == resolution }
            return quality.heightCap.map { (candidate.resolution ?? Int.max) <= $0 } ?? true
        }
        beginResolutionChange { [weak self] in
            guard let self else { return }
            if self.vlcPlayback != nil {
                if let hls = self.activeHLSPlayback {
                    let switched = await self.tryVLCHLS(
                        hls.candidate, maxHeight: quality.heightCap, selection: resolution,
                        cachedPlaylist: hls.playlist, continuing: true
                    )
                    if !switched, !Task.isCancelled { self.resolutionChangeFailed = true }
                } else {
                    for candidate in candidates {
                        guard !Task.isCancelled else { return }
                        if await self.tryVLCCandidate(candidate, maxHeight: quality.heightCap, selection: resolution, continuing: true) {
                            return
                        }
                    }
                    if !Task.isCancelled { self.resolutionChangeFailed = true }
                }
            } else if let item = self.player.currentItem {
                await self.switchNativeStream(candidates, quality: quality, resolution: resolution, from: item)
            }
        }
    }

    func startAirPlay() {
        guard canUseAirPlay, !isAirPlayMode, let source = currentVLCSource, let playback = vlcPlayback else { return }
        beginResolutionChange { [weak self, weak playback] in
            guard let self, let playback else { return }
            await self.handoffToAirPlay(source, from: playback)
        }
    }

    func stopAirPlay() {
        guard isAirPlayMode, !isChangingResolution else { return }
        guard let source = currentVLCSource else {
            isAirPlayMode = false
            player.allowsExternalPlayback = false
            isExternalPlaybackActive = false
            return
        }

        beginResolutionChange { [weak self] in
            guard let self else { return }
            let selection = self.selectedStreamResolution
            let started: Bool
            if source.manifest == nil, let hls = self.activeHLSPlayback {
                started = await self.tryVLCHLS(
                    hls.candidate, maxHeight: source.maximumResolution, selection: selection,
                    cachedPlaylist: hls.playlist, continuing: true
                )
            } else {
                started = await self.startVLC(source, selection: selection, continuing: true)
                if started, source.audioURL != nil { self.activateStream(.separateTracks) }
            }
            if !Task.isCancelled, !started { self.airPlayHandoffFailed = true }
        }
    }

    func playNext() {
        if isMusicPlayback {
            if let index = musicQueue.nextIndex { playMusicQueueTrack(at: index, expandPlayer: false) }
            return
        }
        log.info("playNext() — queue size=\(self.queue.items.count, privacy: .public) currentIndex=\(self.queue.currentIndex, privacy: .public)")
        if let next = queue.advance() {
            load(next, expandPlayer: false)
            return
        }
        // Queue at end. If this queue accepts recommendations and the user hasn't asked for
        // repeat-all/repeat-one, refill from the last item's recommendations and try advancing
        // again — that's the "endless queue" behavior: every time we hit the bottom, more recs
        // refill behind us.
        guard queueAcceptsRecommendations,
              queue.repeatMode == .off,
              let seed = queue.items.last else {
            log.notice("playNext: queue at end, no recs refill (acceptsRecs=\(self.queueAcceptsRecommendations, privacy: .public), repeat=\(String(describing: self.queue.repeatMode), privacy: .public))")
            return
        }
        log.info("playNext: queue at end, refilling recs from seed=\(seed.id, privacy: .public)")
        let currentVideoID = currentVideo?.id
        Task { [weak self] in
            guard let self, !self.isMusicPlayback, self.currentVideo?.id == currentVideoID else { return }
            let countBefore = self.queue.items.count
            await self.fillQueueWithRecommendations(for: seed)
            guard !self.isMusicPlayback, self.currentVideo?.id == currentVideoID else { return }
            guard self.queue.items.count > countBefore else {
                self.log.notice("playNext: refill produced no new items, giving up")
                return
            }
            if let next = self.queue.advance() {
                self.load(next, expandPlayer: false)
            }
        }
    }

    func playPrevious() {
        if isMusicPlayback {
            if let index = musicQueue.previousIndex { playMusicQueueTrack(at: index, expandPlayer: false) }
            return
        }
        log.info("playPrevious() — queue size=\(self.queue.items.count, privacy: .public) currentIndex=\(self.queue.currentIndex, privacy: .public)")
        guard let previous = queue.previous() else {
            log.notice("playPrevious: at start of queue, nothing to go back to")
            return
        }
        load(previous, expandPlayer: false)
    }

    func dismiss() {
        log.info("dismiss()")
        playbackResolutionTask?.cancel()
        playbackResolutionTask = nil
        resetStreamResolution()
        pause()
        miniPlayerVisible = false
        fullScreenPresented = false
        currentVideo = nil
        isMusicPlayback = false
        musicQueue.removeAll()
        loadState = .idle
        player.removeAllItems()
        NowPlayingCenter.clear()
    }

    // MARK: - Internals

    private func beginResolutionChange(_ operation: @escaping @MainActor () async -> Void) {
        cancelForegroundVideoCheck()
        cancelStreamResumeCheck()
        cancelVideoResumePreparation()
        endPlaybackBoost()
        isChangingResolution = true
        resolutionChangeTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await operation()
            guard !Task.isCancelled, let self else { return }
            self.isChangingResolution = false
            self.isFinishingHandoff = false
            self.resolutionChangeTask = nil
        }
    }

    private func resetStreamResolution(keepingAirPlay: Bool = false) {
        cancelStreamResumeCheck()
        musicArtistThumbnailTask?.cancel()
        musicArtistThumbnailTask = nil
        musicArtistThumbnailURL = nil
        if let token = musicAccessLogObservation { NotificationCenter.default.removeObserver(token) }
        musicAccessLogObservation = nil
        musicBitrateTask?.cancel()
        musicBitrateTask = nil
        musicBitrate = nil
        musicHLSFormatEstimate = nil
        pendingMusicDownloadSource = nil
        isPlayingDownloadedMusic = false
        streamRecoveryTask?.cancel()
        streamRecoveryTask = nil
        requiresBufferedStreamRecovery = false
        streamRecoveryPosition = nil
        streamWasPaused = false
        resetPlaybackDiagnostics()
        saveCurrentThumbnailProgress()
        lastThumbnailSampleTime = nil
        nativeProgressItem = nil
        linkProgressID = nil
        endPlaybackBoost()
        endWatchHistory(at: currentWatchHistoryTime)
        clearYouTubeSubtitleSelection()
        youtubeSubtitleListTask?.cancel()
        youtubeSubtitleListTask = nil
        youtubeSubtitleTracks = []
        youtubeSubtitleListState = .idle
        youtubeSubtitleLoadFailed = false
        resolutionChangeTask?.cancel()
        resolutionChangeTask = nil
        stagedVLCPlayback?.stop()
        stagedVLCPlayback = nil
        stopVLCPlayback()
        clearNativeTracks()
        hlsPlaylistTask?.cancel()
        hlsPlaylistTask = nil
        isChangingResolution = false
        isFinishingHandoff = false
        isAirPlayMode = keepingAirPlay
        if !keepingAirPlay {
            player.allowsExternalPlayback = false
            isExternalPlaybackActive = false
        }
        currentVLCSource = nil
        activeStreamKind = nil
        activeHLSPlayback = nil
        fixedStreamCandidates = []
        playbackResolution = nil
        selectedStreamResolution = nil
        resolutionChangeFailed = false
        airPlayHandoffFailed = false
        shouldRecordWatchHistory = false
    }

    private var canRecoverStream: Bool {
        activeStreamKind != nil && !isFromURLFile && currentVideo?.isLive == false
            && !isChangingResolution && !isFinishingHandoff
    }

    private var canRecoverLocalVideo: Bool {
        currentVLCSource?.url.isFileURL == true && !isMusicPlayback && !isAirPlayMode
            && !isChangingResolution && !isFinishingHandoff
    }

    private var canRecoverForegroundVideo: Bool { canRecoverStream || canRecoverLocalVideo }

    private var streamPosition: TimeInterval {
        if let time = currentWatchHistoryTime, time.isFinite, time >= 0 { return time }
        return elapsed
    }

    private func cancelForegroundVideoCheck() {
        foregroundVideoCheck?.cancel()
        foregroundVideoCheck = nil
        backgroundVideoPlayback = nil
    }

    private func checkForegroundVideo(_ playback: VLCKitPlayback) {
        guard foregroundVideoCheck == nil else { return }
        foregroundVideoCheck = Task { [weak self, weak playback] in
            guard let playback else { return }
            let initialFrames = playback.displayedVideoFrames
            let initialPosition = playback.playbackPosition
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                guard !self.isInBackground, self.vlcPlayback === playback, self.canRecoverForegroundVideo,
                      self.loadState == .readyToPlay, self.streamRecoveryTask == nil else {
                    self.cancelForegroundVideoCheck()
                    return
                }
                if playback.isPictureInPictureActive {
                    self.foregroundVideoCheck = nil
                    return
                }
                if self.seekTask == nil, playback.displayedVideoFrames > initialFrames,
                   abs(playback.playbackPosition - initialPosition) >= 0.05 {
                    self.cancelForegroundVideoCheck()
                    playback.publishUpdate()
                    return
                }
            } while ContinuousClock.now < deadline

            guard let self, !Task.isCancelled else { return }
            self.cancelForegroundVideoCheck()
            guard self.seekTask == nil else { return }
            let position = playback.playbackPosition
            self.log.notice("VLCKit foreground video stalled at \(position, privacy: .public)s")
            self.cancelStreamResumeCheck()
            playback.holdPausedForForegroundResume()
            self.isPlaying = false
            self.foregroundVideoResume = ForegroundVideoResume(
                playback: playback, position: position, automaticallyResumes: true
            )
            if self.prepareVideoAfterBackground() {
                self.isWaitingForVideoResume = true
            } else {
                self.retainForegroundPositionForRetry()
            }
        }
    }

    private func cancelStreamResumeCheck() {
        streamResumeCheck?.cancel()
        streamResumeCheck = nil
    }

    private func cancelVideoResumePreparation(keepingPosition: Bool = false) {
        videoResumePreparation?.cancel()
        videoResumePreparation = nil
        discardForegroundVideoReplacement()
        if !keepingPosition { foregroundVideoResume = nil }
        isWaitingForVideoResume = false
    }

    private func discardForegroundVideoReplacement() {
        if let replacement = foregroundVideoResume?.replacement, stagedVLCPlayback === replacement {
            stagedVLCPlayback = nil
            replacement.stop()
        }
        foregroundVideoResume?.replacement = nil
        foregroundVideoResume?.isReady = false
    }

    private func retainForegroundPositionForRetry() {
        guard let position = foregroundVideoResume?.position else { return }
        foregroundVideoResume?.automaticallyResumes = false
        foregroundVideoResume?.needsManualRetry = true
        isWaitingForVideoResume = false
        log.notice("VLCKit foreground playback paused at \(position, privacy: .public)s; waiting for Play to retry")
    }

    /// Returns true when Play must wait for the replacement to be ready at the paused position.
    private func prepareVideoAfterBackground() -> Bool {
        if videoResumePreparation != nil { return true }
        guard !isInBackground, !isPlaying, !isChangingResolution, streamRecoveryTask == nil, seekTask == nil,
              loadState == .readyToPlay, let resume = foregroundVideoResume, vlcPlayback === resume.playback,
              !resume.playback.isPictureInPictureActive, !resume.needsManualRetry,
              let source = currentVLCSource else { return false }
        let position = resume.position
        if resume.isReady, let replacement = resume.replacement,
           stagedVLCPlayback === replacement, replacement.isPaused(at: position) { return false }
        // The regular stream recovery will resolve an expired URL when the user presses Play.
        if canRecoverStream, Self.streamHasExpired(source.urls) { return false }

        discardForegroundVideoReplacement()
        videoResumePreparation = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            let ready = await self.startVLC(
                source, selection: self.selectedStreamResolution, startAt: StartPosition(seconds: position),
                foregroundPreparation: .videoOnly
            )
            guard !Task.isCancelled else { return }
            let shouldPlay = self.isWaitingForVideoResume
            self.videoResumePreparation = nil
            self.isWaitingForVideoResume = false
            if ready, let prepared = self.foregroundVideoResume?.replacement {
                self.foregroundVideoResume?.isReady = true
                self.log.info("VLCKit foreground video ready with audio disabled: expected position \(position, privacy: .public)s, verified position \(prepared.elapsed, privacy: .public)s")
                if shouldPlay { self.play() }
            } else if shouldPlay, resume.automaticallyResumes || source.url.isFileURL {
                self.retainForegroundPositionForRetry()
            } else if shouldPlay, self.canRecoverStream {
                self.recoverPlayback(reason: "could not buffer foreground video", from: position, requireBufferedVideo: true)
            } else {
                self.log.notice("VLCKit could not prepare a foreground video frame; keeping playback paused")
            }
        }
        return true
    }

    private func beginVerifiedForegroundPlayback(
        _ resume: ForegroundVideoResume, replacement: VLCKitPlayback, source: VLCSource
    ) {
        cancelStreamResumeCheck()
        isWaitingForVideoResume = true
        videoResumePreparation = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if await self.verifyAndPromoteForegroundVideo(replacement, resume: resume, source: source) { return }
            guard !Task.isCancelled else { return }

            self.log.notice("VLCKit did not verify video after enabling audio; rebuilding with audio selected from startup")
            self.discardForegroundVideoReplacement()
            if await self.startVLC(
                source, selection: self.selectedStreamResolution, startAt: StartPosition(seconds: resume.position),
                foregroundPreparation: .withAudio
            ),
               let retry = self.stagedVLCPlayback,
               await self.verifyAndPromoteForegroundVideo(retry, resume: resume, source: source) { return }
            guard !Task.isCancelled else { return }

            self.discardForegroundVideoReplacement()
            self.videoResumePreparation = nil
            self.isWaitingForVideoResume = false
            if resume.automaticallyResumes || source.url.isFileURL {
                self.retainForegroundPositionForRetry()
            } else {
                self.log.notice("VLCKit could not verify moving video; keeping playback paused at \(resume.position, privacy: .public)s")
            }
        }
    }

    private func verifyAndPromoteForegroundVideo(
        _ replacement: VLCKitPlayback, resume: ForegroundVideoResume, source: VLCSource
    ) async -> Bool {
        let audio = resume.playback.tracks(for: .audio).first(where: \.isSelected)?.id
        let subtitle = resume.playback.tracks(for: .subtitle).first(where: \.isSelected)?.id
        replacement.selectTrack(subtitle, for: .subtitle)
        replacement.setPlaybackSpeed(player.defaultRate)
        guard await replacement.verifyForegroundPlayback(at: resume.position, preferredAudioTrackID: audio),
              !Task.isCancelled, stagedVLCPlayback === replacement, isWaitingForVideoResume,
              let container = replacement.drawable.superview as? VLCKitSurface.Container,
              container.isReadyForPlayback(replacement.drawable) else { return false }

        videoResumePreparation = nil
        isWaitingForVideoResume = false
        container.promote(replacement.drawable)
        activateVLC(replacement, source: source, selection: selectedStreamResolution)
        log.info("VLCKit confirmed new foreground frames with audio selected at \(replacement.elapsed, privacy: .public)s (paused at \(resume.position, privacy: .public)s)")
        streamWasPaused = canRecoverStream
        if !prepareStreamResume() {
            replacement.releaseForegroundAudio()
            startCurrentPlayback()
        }
        return true
    }

    /// Returns true when playback must wait for a fresh stream.
    private func prepareStreamResume() -> Bool {
        guard streamWasPaused || foregroundVideoResume != nil, loadState == .readyToPlay,
              canRecoverStream, streamRecoveryTask == nil else { return false }
        streamWasPaused = false
        if let source = currentVLCSource, Self.streamHasExpired(source.urls) {
            recoverPlayback(
                reason: "stream URL expired", from: foregroundVideoResume?.position,
                requireBufferedVideo: (vlcPlayback?.displayedVideoFrames ?? 0) > 0
            )
            return true
        }

        let position = streamPosition
        streamResumeCheck = Task { [weak self] in
            var lastPosition = position
            var lastProgress = ContinuousClock.now
            var advancingSamples = 0
            // Allow for some buffered playback before an expired stream runs out of data.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                let position = self.streamPosition
                if self.seekTask != nil || abs(position - lastPosition) >= 0.05 {
                    if self.seekTask == nil { advancingSamples += 1 }
                    lastPosition = position
                    lastProgress = .now
                }
                if advancingSamples >= 10 {
                    self.streamResumeCheck = nil
                    return
                }
                if ContinuousClock.now - lastProgress >= .seconds(15) {
                    self.streamResumeCheck = nil
                    self.recoverPlayback(reason: "playback did not advance after resuming")
                    return
                }
            }
        }
        return false
    }

    private static func streamURLHasExpired(_ url: URL) -> Bool {
        guard let expiry = streamURLExpiration(url) else { return false }
        return expiry <= .now
    }

    private static func streamHasExpired(_ urls: StreamURLs) -> Bool {
        streamURLHasExpired(urls.video) || urls.audio.map(streamURLHasExpired) == true
    }

    private static func streamURLExpiration(_ url: URL) -> Date? {
        // YouTube uses an expire query parameter for direct media and a path component for HLS.
        let queryExpiry = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "expire" })?.value
        let path = url.pathComponents
        let pathExpiry = path.firstIndex(of: "expire").flatMap { path.dropFirst($0 + 1).first }
        guard let expiry = (queryExpiry ?? pathExpiry).flatMap(TimeInterval.init), expiry.isFinite, expiry > 0 else { return nil }
        return Date(timeIntervalSince1970: expiry)
    }

    private func recoverPlayback(
        reason: String, from position: TimeInterval? = nil, requireBufferedVideo: Bool = false,
        localSource: VLCSource? = nil
    ) {
        guard localSource == nil ? canRecoverStream : canRecoverLocalVideo,
              streamRecoveryTask == nil, let videoID = currentVideo?.id else { return }
        let time = position ?? streamRecoveryPosition ?? streamPosition
        let startAt = time.isFinite ? max(0, time) : 0
        if localSource == nil {
            log.notice("Refreshing stream after resume: \(reason, privacy: .public)")
        } else {
            log.notice("Reopening local video at \(startAt, privacy: .public)s: \(reason, privacy: .public)")
        }
        cancelStreamResumeCheck()
        streamWasPaused = false
        cancelPendingSeek()
        saveCurrentThumbnailProgress()
        finishPausedWatchHistory(at: startAt)
        endPlaybackBoost()
        hlsPlaylistTask?.cancel()
        hlsPlaylistTask = nil
        loadState = .resolving
        stopVLCPlayback()
        player.pause()
        player.removeAllItems()
        nativeProgressItem = nil
        streamRecoveryPosition = startAt
        requiresBufferedStreamRecovery = requireBufferedVideo
        resumeAfterStreamRecovery = true
        isPlaying = true
        updateNowPlaying()

        streamRecoveryTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let started: Bool
            if let localSource {
                started = await self.startVLC(
                    localSource, selection: self.selectedStreamResolution, startAt: StartPosition(seconds: startAt)
                )
            } else {
                started = await self.startStreaming(
                    videoID: videoID, startAt: StartPosition(seconds: startAt), startup: StreamStartup()
                )
            }
            guard !Task.isCancelled else { return }
            self.streamRecoveryTask = nil
            guard started else {
                self.showPlaybackFailure()
                return
            }
            self.requiresBufferedStreamRecovery = false
            self.streamRecoveryPosition = nil
            self.streamWasPaused = localSource == nil && !self.resumeAfterStreamRecovery
            if self.resumeAfterStreamRecovery { self.startCurrentPlayback() }
        }
    }

    private func startVLC(
        _ source: VLCSource, selection: Int? = nil, continuing: Bool = false, startAt: StartPosition = .init(),
        foregroundPreparation: VLCKitPlayback.ForegroundPreparation? = nil, startupDiagnosticLabel: String? = nil,
        preparationTimeout: Duration? = nil, highestStartup: StreamStartup? = nil
    ) async -> Bool {
        guard !Task.isCancelled, stagedVLCPlayback == nil else { return false }
        let preparingForegroundResume = foregroundPreparation != nil
        let requireBufferedVideo = preparingForegroundResume || requiresBufferedStreamRecovery
        let allowsPictureInPicture = !isMusicPlayback
            && (source.url.isFileURL || (!isFromURLFile && currentVideo?.isLive == false))
        let playback: VLCKitPlayback
        do {
            if let playlist = source.manifest {
                playback = try VLCKitPlayback(
                    playlistData: playlist.data, bufferedResume: requireBufferedVideo,
                    foregroundPreparation: foregroundPreparation, allowsPictureInPicture: allowsPictureInPicture,
                    startupDiagnosticLabel: startupDiagnosticLabel
                )
            } else {
                playback = try VLCKitPlayback(
                    url: source.url, audioURL: source.audioURL,
                    bufferedResume: requireBufferedVideo, foregroundPreparation: foregroundPreparation,
                    allowsPictureInPicture: allowsPictureInPicture, startupDiagnosticLabel: startupDiagnosticLabel
                )
            }
        } catch {
            log.notice("Could not open source in VLCKit")
            return false
        }

        stagedVLCPlayback = playback
        if preparingForegroundResume { foregroundVideoResume?.replacement = playback }
        var keepStaged = false
        defer {
            if !keepStaged, stagedVLCPlayback === playback {
                stagedVLCPlayback = nil
                if preparingForegroundResume { foregroundVideoResume?.replacement = nil }
                playback.stop()
            }
        }
        let timeout = preparationTimeout ?? (source.audioURL != nil && !requireBufferedVideo ? .seconds(6) : .seconds(12))
        let prepareStartedAt = ContinuousClock.now
        let prepared = await playback.prepare(timeout: timeout)
        if !Task.isCancelled, stagedVLCPlayback === playback,
           let highestStartup, highestStartup.hlsProbe == nil, let manifest = source.manifest,
           let startupDiagnosticLabel, LogFileWriter.shared.isEnabled, !playback.startupHasSpecificNetworkFailure,
           !prepared || prepareStartedAt.duration(to: .now) >= .seconds(4) {
            highestStartup.hlsProbe = (manifest, startupDiagnosticLabel)
        }
        guard prepared, !Task.isCancelled, stagedVLCPlayback === playback else {
            logVLCFailure(playback)
            return false
        }

        let previousVLC = vlcPlayback
        let previousAV = player.currentItem
        let resume = continuing && (previousVLC?.isPlaying ?? (player.timeControlStatus != .paused))
        let position = continuing ? (previousVLC?.elapsed ?? previousAV?.currentTime().seconds ?? elapsed) : startAt.seconds
        // Initial playback may fall back to the beginning. Recovery must keep the saved position.
        if streamRecoveryTask != nil || preparingForegroundResume, playback.duration > 0, position >= playback.duration {
            return false
        }
        if continuing {
            pause(finalizingWatchHistory: false)
            isFinishingHandoff = true
        }
        let historyTarget = resolveHistoryTarget(startAt, duration: playback.currentDuration)
        let target = historyTarget ?? (continuing || playback.duration <= 0 || position < playback.duration ? position : 0)
        let started = await playback.finish(
            at: target.isFinite ? max(0, target) : 0, autoplay: resume, rate: player.defaultRate,
            requireBufferedVideo: requireBufferedVideo
        )
        guard !Task.isCancelled, stagedVLCPlayback === playback else { return false }
        isFinishingHandoff = false

        let resolution = Self.resolution(of: playback.videoSize)
        let matchesSelection = source.resolution.map { expected in
            resolution.map { abs($0 - expected) <= 16 } ?? false
        } ?? true
        let respectsLimit = source.maximumResolution.map { limit in
            resolution.map { $0 <= limit + 16 } ?? true
        } ?? true
        guard started, matchesSelection, source.resolution != nil || respectsLimit else {
            playback.stop()
            if resume { play() }
            logVLCFailure(playback)
            return false
        }
        if let historyTarget, !verifyHistoryStart(historyTarget, actual: playback.playbackPosition, engine: "VLCKit") {
            return false
        }

        if preparingForegroundResume {
            keepStaged = true
            return true
        }
        activateVLC(playback, source: source, selection: selection)
        return true
    }

    private func activateVLC(_ playback: VLCKitPlayback, source: VLCSource, selection: Int?) {
        stagedVLCPlayback = nil
        stopVLCPlayback()
        player.allowsExternalPlayback = false
        player.removeAllItems()
        isAirPlayMode = false
        isExternalPlaybackActive = false
        currentVLCSource = source
        vlcPlayback = playback
        resetPlaybackDiagnostics()
        syncVLCTracks(playback)
        clearNativeTracks()
        playback.onEvent = { [weak self, weak playback] event in
            guard let self, let playback else { return }
            self.handleVLCEvent(event, playback: playback)
        }
        playback.onPictureInPicturePlay = { [weak self, weak playback] in
            guard let self, let playback, self.vlcPlayback === playback else { return }
            self.play()
        }
        playback.onPictureInPicturePause = { [weak self, weak playback] in
            guard let self, let playback, self.vlcPlayback === playback else { return }
            self.pause()
        }
        playback.onPictureInPictureSeek = { [weak self, weak playback] position, completion in
            guard let self, let playback, self.vlcPlayback === playback else {
                completion()
                return
            }
            self.seek(to: position, completion: completion)
        }
        playback.onPictureInPictureEnded = { [weak self, weak playback] in
            // Let AVKit finish its delegate callback before checking the old output.
            Task { @MainActor in
                guard let self, let playback, self.vlcPlayback === playback else { return }
                self.resumeVLCVideoAfterBackground()
            }
        }
        playback.refreshPictureInPictureState()
        selectedStreamResolution = selection
        playbackResolution = Self.resolution(of: playback.videoSize)
        loadState = .readyToPlay
        syncVLCPlaybackState(playback)
        let size = playback.videoSize
        log.info("VLCKit stream ready: size=\(size.width, privacy: .public)x\(size.height, privacy: .public)")
    }

    private func logVLCFailure(_ playback: VLCKitPlayback) {
        guard !Task.isCancelled else { return }
        let reason = playback.startupFailureReason ?? "unexpected presentation size"
        log.notice("VLCKit failed to prepare playback (\(reason, privacy: .public))")
    }

    private func stopVLCPlayback() {
        cancelForegroundVideoCheck()
        cancelVideoResumePreparation()
        guard let playback = vlcPlayback else { return }
        cancelPendingSeek()
        isHoldingPlaybackBoost = false
        vlcPlayback = nil
        vlcTracks = [:]
        playback.onEvent = nil
        playback.stop()
    }

    private func handleVLCEvent(_ event: VLCKitPlayback.Event, playback: VLCKitPlayback) {
        guard vlcPlayback === playback else { return }
        switch event {
        case .update:
            if playback.isPlaying, foregroundVideoResume?.playback === playback {
                playback.holdPausedForForegroundResume()
                return
            }
            syncVLCPlaybackState(playback)
            if playback.isPlaying, let file = playbackDiagnosticSampleFile(), let kind = activeStreamKind {
                let codecs = playback.selectedCodecs
                let itag = kind == .hlsMaster ? nil : YouTubeMediaDiagnostics.itag(in: currentVLCSource?.url)
                logPlaybackDiagnostic(file: file, engine: "VLCKit", kind: kind, codecs: codecs,
                                      size: playback.videoSize, itag: itag, accessItag: nil,
                                      manifest: currentVLCSource?.manifest, audioURL: currentVLCSource?.audioURL)
            }
        case .tracksChanged:
            syncVLCTracks(playback)
        case .ended:
            cancelStreamResumeCheck()
            streamWasPaused = false
            saveThumbnailProgress(at: 0, mediaDuration: playback.duration, completed: true)
            endWatchHistory(at: playback.elapsed)
            stopVLCPlayback()
            shouldRecordWatchHistory = !isFromURLFile
            isPlaying = false
            elapsed = playback.duration
            playbackCompletionID = UUID()
            updateNowPlaying()
            if preferences.autoplayNext, !isFromURLFile, !isChangingResolution { playNext() }
        case .failed:
            let wasReturningFromBackground = foregroundVideoCheck != nil || backgroundVideoPlayback === playback
            if let resume = foregroundVideoResume, resume.playback === playback, canRecoverForegroundVideo {
                if canRecoverStream, isWaitingForVideoResume, !resume.automaticallyResumes, !wasReturningFromBackground {
                    recoverPlayback(reason: "VLCKit failed while preparing foreground resume", from: resume.position, requireBufferedVideo: true)
                    return
                }
                streamRecoveryPosition = resume.position
                requiresBufferedStreamRecovery = true
            } else if wasReturningFromBackground, canRecoverForegroundVideo {
                streamRecoveryPosition = canRecoverLocalVideo ? playback.elapsed : playback.playbackPosition
                requiresBufferedStreamRecovery = true
            } else if streamResumeCheck != nil, canRecoverStream {
                recoverPlayback(reason: "VLCKit failed after resuming", from: playback.playbackPosition)
                return
            }
            saveCurrentThumbnailProgress()
            endWatchHistory()
            stopVLCPlayback()
            if !isChangingResolution { showPlaybackFailure() }
        }
    }

    private func syncVLCTracks(_ playback: VLCKitPlayback) {
        vlcTracks = [
            .audio: playback.tracks(for: .audio),
            .subtitle: playback.tracks(for: .subtitle)
        ]
        if selectedYouTubeSubtitleID != nil { disableStreamSubtitles() }
    }

    private func handoffToAirPlay(_ source: VLCSource, from playback: VLCKitPlayback) async {
        guard !Task.isCancelled, vlcPlayback === playback else { return }
        let fallback: StreamCandidate?
        if source.audioURL != nil {
            // AVPlayer needs a self-contained source for external playback.
            fallback = fixedStreamCandidates.first { candidate in
                candidate.audioURL == nil && !Self.streamHasExpired(candidate.urls)
                    && (source.maximumResolution.map { (candidate.resolution ?? Int.max) <= $0 } ?? true)
            }
            guard fallback != nil else {
                airPlayHandoffFailed = true
                return
            }
        } else {
            fallback = nil
        }
        let item = AVPlayerItem(url: fallback?.url ?? source.url)
        if activeStreamKind == .hlsMaster {
            applyStreamLimit(selectedStreamResolution ?? source.maximumResolution, to: item)
        }
        player.allowsExternalPlayback = true
        guard await prepareStream(item, label: "AirPlay source"), !Task.isCancelled, vlcPlayback === playback else {
            if !Task.isCancelled {
                if player.currentItem === item { player.removeAllItems() }
                player.allowsExternalPlayback = false
                airPlayHandoffFailed = true
            }
            return
        }

        let position = playback.elapsed
        let resume = playback.isPlaying
        pause(finalizingWatchHistory: false)
        isFinishingHandoff = true
        var didSeek = true
        if position.isFinite, position > 0 {
            let target = CMTime(seconds: position, preferredTimescale: 600)
            let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
            didSeek = await player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
        }
        guard !Task.isCancelled, vlcPlayback === playback else { return }
        isFinishingHandoff = false
        guard player.currentItem === item, didSeek, item.status == .readyToPlay else {
            player.removeAllItems()
            player.allowsExternalPlayback = false
            if resume { play() }
            airPlayHandoffFailed = true
            return
        }

        stopVLCPlayback()
        isAirPlayMode = true
        if let fallback { activateStream(fallback.kind) }
        isExternalPlaybackActive = player.isExternalPlaybackActive
        syncNativePlaybackState()
        if resume { play() }
        log.info("AirPlay source ready in AVPlayer")
    }

    private func showPlaybackFailure() {
        isPlaying = false
        loadState = .failed(ErrorState(from: YouTubeServiceError.streamExtractionFailed).message)
        updateNowPlaying()
    }

    private func syncVLCPlaybackState(_ playback: VLCKitPlayback) {
        let wasPlaying = isPlaying
        if let position = currentWatchHistoryTime, position.isFinite, position >= 0 { elapsed = position }
        if playback.duration.isFinite, playback.duration > 0 { duration = playback.duration }
        if let resolution = Self.resolution(of: playback.videoSize) { playbackResolution = resolution }
        isPlaying = playback.isPlaying
        if isPlaying {
            saveThumbnailProgress(at: playback.elapsed, mediaDuration: playback.duration)
            recordWatchHistoryIfNeeded(at: elapsed)
            sampleWatchHistory(at: elapsed)
        } else {
            if wasPlaying { saveThumbnailProgress(at: playback.elapsed, mediaDuration: playback.duration, force: true) }
            if !isChangingResolution { finishPausedWatchHistory(at: elapsed) }
        }
        updateNowPlaying()
    }

    private func syncNativePlaybackState() {
        guard let item = player.currentItem else { return }
        let position = item.currentTime().seconds
        if position.isFinite { elapsed = position }
        let total = item.duration.seconds
        if total.isFinite { duration = total }
        playbackResolution = Self.resolution(of: item.presentationSize)
        updateNowPlaying()
    }

    private static func resolution(of size: CGSize) -> Int? {
        let dimension = min(size.width, size.height)
        return dimension > 0 ? Int(exactly: dimension.rounded()) : nil
    }

    private func resetPlaybackDiagnostics() {
        nativePlaybackDiagnosticTask?.cancel()
        nativePlaybackDiagnosticTask = nil
        nextPlaybackDiagnosticSample = .now
        lastPlaybackDiagnostic = nil
    }

    private func playbackDiagnosticSampleFile() -> URL? {
        guard activeStreamKind != nil, let file = LogFileWriter.shared.currentLogFileURL else { return nil }
        let now = ContinuousClock.now
        guard now >= nextPlaybackDiagnosticSample else { return nil }
        nextPlaybackDiagnosticSample = now.advanced(by: .seconds(2))
        return file
    }

    private func sampleNativePlaybackDiagnostics(_ item: AVPlayerItem) {
        guard nativePlaybackDiagnosticTask == nil, let file = playbackDiagnosticSampleFile(),
              let kind = activeStreamKind else { return }
        nativePlaybackDiagnosticTask = Task { [weak self, weak item] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.nativePlaybackDiagnosticTask = nil } }
            guard !Task.isCancelled, let item, self.player.currentItem === item else { return }
            // Enabled item tracks describe playback. The HLS master can advertise many other tracks.
            let tracks = item.tracks.filter(\.isEnabled).compactMap(\.assetTrack)
            let video = await Self.nativeCodec(in: tracks, mediaType: .video)
            let audio = await Self.nativeCodec(in: tracks, mediaType: .audio)
            let itag = kind == .hlsMaster ? nil : YouTubeMediaDiagnostics.itag(in: (item.asset as? AVURLAsset)?.url)
            let accessLog = await Self.accessLog(for: item)
            let accessItag = YouTubeMediaDiagnostics.itag(in: accessLog?.events.last?.uri.flatMap { URL(string: $0) })
            guard !Task.isCancelled, self.vlcPlayback == nil, self.player.currentItem === item,
                  self.player.timeControlStatus == .playing, self.activeStreamKind == kind else { return }
            self.logPlaybackDiagnostic(file: file, engine: "AVPlayer", kind: kind, codecs: (video, audio),
                                       size: item.presentationSize, itag: itag, accessItag: accessItag)
        }
    }

    private static func accessLog(for item: AVPlayerItem) async -> AVPlayerItemAccessLog? {
        if #available(iOS 27.0, *) {
            return await item.accessLog
        } else {
            return item.accessLog()
        }
    }

    private static func nativeCodec(in tracks: [AVAssetTrack], mediaType: AVMediaType) async -> String? {
        let matching = tracks.filter { $0.mediaType == mediaType }
        guard matching.count == 1, let track = matching.first,
              let descriptions = try? await track.load(.formatDescriptions) else { return nil }
        return YouTubeMediaDiagnostics.codec(in: descriptions)
    }

    private func logPlaybackDiagnostic(
        file: URL, engine: String, kind: StreamCandidate.Kind, codecs: (video: String?, audio: String?),
        size: CGSize, itag: Int?, accessItag: Int?, manifest: HLSResolutionPlaylist.VLCManifest? = nil, audioURL: URL? = nil
    ) {
        guard LogFileWriter.shared.currentLogFileURL == file, let id = currentVideo?.id else { return }
        let path = playbackPathMonitor.currentPath
        let interfaces: [(NWInterface.InterfaceType, String)] = [
            (.wifi, "wifi"), (.cellular, "cellular"), (.wiredEthernet, "wired")
        ]
        let names = interfaces.filter { path.usesInterfaceType($0.0) }.map(\.1)
        let network = names.isEmpty ? (path.status == .satisfied ? "other" : "unknown") : names.joined(separator: "+")
        let resolution = Self.resolution(of: size).map { "\($0)p" } ?? "unknown"
        let video = codecs.video.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        let audio = codecs.audio.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        let transport = kind == .hlsMaster ? StreamCandidate.Kind.hls.rawValue : kind.rawValue
        let videoItag = video == "unknown" ? nil : (audioURL == nil ? manifest?.videoItag : itag)
        let audioItag = audio == "unknown" ? nil : (manifest?.audioItag ?? YouTubeMediaDiagnostics.itag(in: audioURL))
        let itagSource = videoItag != nil || audioItag != nil ? (audioURL == nil ? "manifest" : "stream URL") : "unknown"
        let message = "Stream playback: id=\(id) engine=\(engine) transport=\(transport) networkPath=\(network) "
            + "resolution=\(resolution) videoCodec=\(video) audioCodec=\(audio) "
            + "videoItag=\(videoItag.map(String.init) ?? "unknown") audioItag=\(audioItag.map(String.init) ?? "unknown") "
            + "trackItagSource=\(itagSource) "
            + "sourceItag=\(itag.map(String.init) ?? "unknown") accessItag=\(accessItag.map(String.init) ?? "unknown")"
        guard lastPlaybackDiagnostic?.file != file || lastPlaybackDiagnostic?.message != message else { return }
        lastPlaybackDiagnostic = (file, message)
        log.notice("\(message, privacy: .public)")
    }

    private func switchNativeStream(
        _ candidates: [StreamCandidate], quality: VideoQuality, resolution: Int?, from previousItem: AVPlayerItem
    ) async {
        guard !Task.isCancelled, player.currentItem === previousItem else { return }
        let position = previousItem.currentTime()
        let isLive = currentVideo?.isLive == true
        let programDate = isLive ? previousItem.currentDate() : nil
        func restorePosition() async -> Bool {
            if let programDate { return await player.seek(to: programDate) }
            if !isLive, position.isNumeric, position.seconds > 0 {
                return await player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            return true
        }

        let resume = player.timeControlStatus != .paused
        let previousKind = activeStreamKind
        let previousHLS = activeHLSPlayback
        let previousSelection = previousItem.currentMediaSelection
        pause(finalizingWatchHistory: false)
        loadState = .resolving

        var switched: Bool
        if let previousHLS {
            switched = await tryHLSStream(
                previousHLS.candidate, maxHeight: quality.heightCap,
                preferHighest: quality == .highest || quality == .p2160,
                exactResolution: resolution, cachedPlaylist: previousHLS.playlist
            )
        } else {
            var attempted = StreamAttempts()
            switched = await tryStreams(candidates, maxHeight: nil, attempted: &attempted, limit: 3)
        }
        guard !Task.isCancelled else { return }
        if switched { switched = await restorePosition() }
        guard !Task.isCancelled else { return }
        if switched {
            if let item = player.currentItem {
                await restoreMediaSelection(previousSelection, from: previousItem.asset, to: item)
            }
            guard !Task.isCancelled else { return }
            selectedStreamResolution = resolution
        } else {
            if player.currentItem !== previousItem { loadItem(previousItem) }
            activateStream(previousKind, hls: previousHLS)
            loadState = .readyToPlay
            _ = await restorePosition()
        }
        guard !Task.isCancelled else { return }
        if resume { play() }
        resolutionChangeFailed = !switched
    }

    private func restoreMediaSelection(_ selection: AVMediaSelection, from original: AVAsset, to item: AVPlayerItem) async {
        for characteristic: AVMediaCharacteristic in [.audible, .legible] {
            guard let previousGroup = try? await original.loadMediaSelectionGroup(for: characteristic),
                  let nextGroup = try? await item.asset.loadMediaSelectionGroup(for: characteristic) else { continue }
            guard !Task.isCancelled, player.currentItem === item else { return }
            if let option = selection.selectedMediaOption(in: previousGroup) {
                let match = nextGroup.mediaSelectionOption(withPropertyList: option.propertyList()) ?? nextGroup.options.first {
                    $0.extendedLanguageTag == option.extendedLanguageTag && $0.displayName == option.displayName
                }
                if let match { item.select(match, in: nextGroup) }
            } else if nextGroup.allowsEmptySelection {
                item.select(nil, in: nextGroup)
            }
        }
    }

    /// Swap the player to a new item using the `AVQueuePlayer`-correct pattern. `replaceCurrentItem`
    /// is documented to be a no-op when the player's internal queue is empty (which is our usual
    /// state since the playable URL is short-lived and we never preload), so we always tear the
    /// queue down to nothing first and then insert. Also wires KVO so we hear about decode/auth
    /// failures the moment they happen (CoreMedia's `CFByteFlume err=-12939` style messages don't
    /// surface a structured `NSError` otherwise).
    private func loadItem(_ item: AVPlayerItem, isStreamCandidate: Bool = false) {
        resetPlaybackDiagnostics()
        if vlcPlayback == nil {
            endPlaybackBoost()
            cancelPendingSeek()
        }
        flushWatchHistory(state: .paused)
        clearNativeTracks()
        if vlcPlayback == nil { playbackResolution = nil }
        player.actionAtItemEnd = isMusicPlayback ? .pause : .advance
        player.removeAllItems()
        player.insert(item, after: nil)
        log.debug("loadItem: queue size after insert=\(self.player.items().count, privacy: .public)")
        observe(item: item, isStreamCandidate: isStreamCandidate)
    }

    private func observe(item: AVPlayerItem, isStreamCandidate: Bool) {
        itemStatusObservation?.invalidate()
        presentationSizeObservation?.invalidate()
        if let token = itemErrorLogObservation { NotificationCenter.default.removeObserver(token) }

        presentationSizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.vlcPlayback == nil, self.player.currentItem === item else { return }
                let resolution = Self.resolution(of: item.presentationSize)
                if self.playbackResolution != resolution {
                    self.playbackResolution = resolution
                    if let resolution { self.log.info("Playback resolution changed to \(resolution, privacy: .public)p") }
                }
            }
        }

        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.player.currentItem === item else { return }
                switch item.status {
                case .unknown:
                    self.log.info("AVPlayerItem status: unknown")
                case .readyToPlay:
                    if !isStreamCandidate { self.loadState = .readyToPlay }
                    self.loadNativeTracks(for: item)
                    self.log.info("AVPlayerItem status: readyToPlay (duration=\(item.duration.seconds, privacy: .public)s)")
                case .failed:
                    let error = item.error ?? YouTubeServiceError.streamExtractionFailed
                    let details = error as NSError
                    self.log.error("AVPlayerItem status: FAILED domain=\(details.domain, privacy: .public) code=\(details.code, privacy: .public)")
                    if self.vlcPlayback == nil, !isStreamCandidate || self.loadState == .readyToPlay {
                        if self.streamResumeCheck != nil, self.canRecoverStream {
                            self.recoverPlayback(reason: "AVPlayer failed after resuming")
                        } else {
                            if self.canRecoverStream { self.streamRecoveryPosition = self.streamPosition }
                            self.loadState = .failed(ErrorState(from: error).message)
                        }
                    }
                @unknown default:
                    break
                }
            }
        }

        itemErrorLogObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item,
            queue: .main
        ) { [log, weak item] _ in
            guard let item else { return }
            Task {
                guard let entry = await item.errorLog?.events.last else { return }
                log.error("AVPlayerItem error-log: domain=\(entry.errorDomain, privacy: .public) code=\(entry.errorStatusCode, privacy: .public)")
            }
        }
    }

    private func clearNativeTracks() {
        nativeTrackLoadTask?.cancel()
        nativeTrackLoadTask = nil
        nativeTrackGroups = [:]
        nativeMediaSelection = nil
    }

    private func loadNativeTracks(for item: AVPlayerItem) {
        nativeTrackLoadTask?.cancel()
        nativeTrackLoadTask = Task { [weak self, weak item] in
            guard let item else { return }
            async let audio = try? item.asset.loadMediaSelectionGroup(for: .audible)
            async let subtitles = try? item.asset.loadMediaSelectionGroup(for: .legible)
            let groups = await (audio, subtitles)
            guard !Task.isCancelled, let self, player.currentItem === item else { return }
            nativeTrackGroups = [.audio: groups.0, .subtitle: groups.1].compactMapValues { $0 }
            nativeMediaSelection = item.currentMediaSelection
            nativeTrackLoadTask = nil
            if selectedYouTubeSubtitleID != nil, !isAirPlayMode, vlcPlayback == nil {
                disableStreamSubtitles()
            }
        }
    }

    private func startMusicPlayback(videoID: String) async {
        if let url = MusicDownloadManager.shared.localFile(for: videoID) {
            let item = AVPlayerItem(url: url)
            if await prepareStream(item, label: "Music offline audio"), !Task.isCancelled {
                isPlayingDownloadedMusic = true
                loadState = .readyToPlay
                syncNativePlaybackState()
                play()
                readDownloadedMusicBitrate(for: item)
                return
            }
        }
        guard !Task.isCancelled else { return }
        await playMusicStream(videoID: videoID)
    }

    private func readDownloadedMusicBitrate(for item: AVPlayerItem) {
        musicBitrateTask = Task { [weak self, weak item] in
            defer { if !Task.isCancelled { self?.musicBitrateTask = nil } }
            guard let item, let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
                  let track = tracks.first, let rate = try? await track.load(.estimatedDataRate),
                  !Task.isCancelled, let self, self.player.currentItem === item,
                  let bitrate = MusicAudioBitrate(kilobitsPerSecond: Double(rate) / 1_000,
                                                  source: .localTrackEstimate) else { return }
            self.updateMusicBitrate(bitrate)
        }
    }

    private func playMusicStream(videoID: String) async {
        var attempted: Set<URL> = []
        var resolvedSource = false
        let videoService = VideoService(client: .anonymousPlayback)
        do {
            let info = try await videoService.fetchInfoViaTVHTML5(id: videoID)
            resolvedSource = true
            let candidates = MusicAudioCandidate.directAAC(from: info.formats)
            if await tryMusicStreams(candidates, source: "YouTubeKit", attempted: &attempted) { return }
        } catch {
            if !Task.isCancelled { logMusicResolutionFailure(error, source: "YouTubeKit") }
        }

        let infoService = YtDlpInfoService()
        for useVisionOSClient in [false, true] {
            guard !Task.isCancelled else { return }
            let source = useVisionOSClient ? "yt-dlp visionOS" : "yt-dlp"
            do {
                let media = try await infoService.probe(
                    url: "https://www.youtube.com/watch?v=\(videoID)", useVisionOSClient: useVisionOSClient
                )
                resolvedSource = true
                let candidates = MusicAudioCandidate.fromProbe(media.formats)
                if await tryMusicStreams(candidates, source: source, attempted: &attempted) { return }
            } catch {
                if !Task.isCancelled { logMusicResolutionFailure(error, source: source) }
            }
        }
        guard !Task.isCancelled else { return }
        if !attempted.isEmpty {
            loadState = .failed(String(localized: "The player could not open this song's audio streams."))
        } else if resolvedSource {
            loadState = .failed(String(localized: "No playable audio-only track was found for this song."))
        } else {
            loadState = .failed(String(localized: "Could not retrieve audio streams for this song."))
        }
        updateNowPlaying()
    }

    private func tryMusicStreams(
        _ candidates: [MusicAudioCandidate], source: String, attempted: inout Set<URL>
    ) async -> Bool {
        log.info("Music source \(source, privacy: .public) offered \(candidates.count, privacy: .public) audio candidates")
        var attemptsByKind: [MusicAudioCandidate.Kind: Int] = [:]
        for candidate in candidates {
            guard !Task.isCancelled else { return false }
            guard attemptsByKind[candidate.kind, default: 0] < 2,
                  attempted.insert(candidate.url).inserted else { continue }
            attemptsByKind[candidate.kind, default: 0] += 1
            let label = "Music \(source) \(candidate.kind.rawValue) format \(candidate.formatID)"
            let item = AVPlayerItem(url: candidate.url)
            guard await prepareStream(item, label: label) else { continue }
            guard !Task.isCancelled else { return false }
            if let bitrate = candidate.bitrate { updateMusicBitrate(bitrate) }
            if candidate.kind == .hlsAudio {
                pendingMusicDownloadSource = candidate
                musicHLSFormatEstimate = candidate.bitrate
                observeMusicBitrate(for: item)
            }
            loadState = .readyToPlay
            syncNativePlaybackState()
            play()
            return true
        }
        return false
    }

    private func observeMusicBitrate(for item: AVPlayerItem) {
        musicAccessLogObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newAccessLogEntryNotification, object: item, queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                self.refreshMusicBitrate(for: item)
            }
        }
        refreshMusicBitrate(for: item)
    }

    private func refreshMusicBitrate(for item: AVPlayerItem) {
        guard musicBitrateTask == nil else { return }
        nextMusicBitrateSampleTime = ContinuousClock.now.advanced(by: .seconds(3))
        musicBitrateTask = Task { [weak self, weak item] in
            defer { if !Task.isCancelled { self?.musicBitrateTask = nil } }
            guard let item, let event = await Self.accessLog(for: item)?.events.last,
                  !Task.isCancelled, let self, self.isMusicPlayback, self.player.currentItem === item else { return }
            if let bitrate = MusicAudioBitrate.hls(
                audioAverageBps: event.averageAudioBitrate, formatEstimate: self.musicHLSFormatEstimate,
                advertisedAverageBps: event.indicatedAverageBitrate,
                downloadedBytes: event.numberOfBytesTransferred, downloadedDuration: event.segmentsDownloadedDuration
            ) {
                self.updateMusicBitrate(bitrate)
            }
        }
    }

    private func updateMusicBitrate(_ bitrate: MusicAudioBitrate) {
        guard musicBitrate != bitrate, !(musicBitrate?.isEstimated == false && bitrate.isEstimated) else { return }
        musicBitrate = bitrate
        let videoID = currentVideo?.id ?? "unknown"
        log.info("Music bitrate: id=\(videoID, privacy: .public) kbps=\(bitrate.kilobitsPerSecond, privacy: .public) source=\(bitrate.source.rawValue, privacy: .public)")
    }

    private func logMusicResolutionFailure(_ error: Error, source: String) {
        let details = error as NSError
        log.notice("Music source \(source, privacy: .public) failed domain=\(details.domain, privacy: .public) code=\(details.code, privacy: .public)")
    }

    private func resolveAndPlay(
        video: Video, fileURL: URL? = nil, autoplay: Bool, skipRecommendations: Bool, startAt: StartPosition
    ) async {
        guard !Task.isCancelled else { return }
        let localFile = fileURL ?? DownloadManager.shared.localFile(for: video.id)
        let startup = StreamStartup()
        var started = await startPlayback(
            videoID: video.id, localFile: localFile, startAt: startAt, startup: startup
        )
        if !started, startAt.seconds > 0 || (startAt.deviceFallback ?? 0) > 0, !Task.isCancelled {
            log.notice("Could not start playback at the saved position. Retrying from the beginning.")
            started = await startPlayback(
                videoID: video.id, localFile: localFile, startAt: StartPosition(), startup: startup
            )
        }
        guard !Task.isCancelled else { return }
        if let probe = startup.hlsProbe, LogFileWriter.shared.isEnabled {
            // Let normal playback finish selecting its stream before making diagnostic requests.
            Task(priority: .utility) { await probe.manifest.probeStartupResources(attemptID: probe.attemptID) }
        }
        guard started else {
            showPlaybackFailure()
            return
        }

        updateNowPlaying()
        if autoplay { play() }
        if !skipRecommendations {
            await fillQueueWithRecommendations(for: video)
        }
    }

    private func resolveHistoryTarget(_ startAt: StartPosition, duration: TimeInterval) -> TimeInterval? {
        let listedDuration = currentVideo?.duration
        guard let target = startAt.historyTarget(duration: duration, listedDuration: listedDuration) else { return nil }
        log.info("History resume: requested=\(startAt.seconds, privacy: .public)s device=\(startAt.deviceFallback ?? 0, privacy: .public)s listedDuration=\(listedDuration ?? 0, privacy: .public)s mediaDuration=\(duration, privacy: .public)s target=\(target, privacy: .public)s")
        return target
    }

    private func verifyHistoryStart(_ target: TimeInterval, actual: TimeInterval, engine: String) -> Bool {
        log.info("History resume (\(engine, privacy: .public)): target=\(target, privacy: .public)s actual=\(actual, privacy: .public)s")
        return target == 0 || abs(actual - target) <= 0.5
    }

    private func startPlayback(
        videoID: String, localFile: URL?, startAt: StartPosition, startup: StreamStartup
    ) async -> Bool {
        if let localFile {
            let source = VLCSource(url: localFile)
            if isAirPlayMode { return await startNativeAirPlaySource(source, startAt: startAt) }
            return await startVLC(source, startAt: startAt)
        }
        return await startStreaming(videoID: videoID, startAt: startAt, startup: startup)
    }

    private func startStreaming(videoID: String, startAt: StartPosition, startup: StreamStartup) async -> Bool {
        let quality = DownloadManager.shared.currentStreamingQuality
        log.info("Resolving stream quality=\(quality.rawValue, privacy: .public)")
        if currentVideo?.isLive == false || quality == .highest || quality == .p2160 {
            return await startHighestStream(videoID: videoID, quality: quality, startAt: startAt, startup: startup)
        }

        let maxHeight = quality.heightCap
        var attempted = StreamAttempts()
        var fixedStreams: [StreamCandidate] = []

        for source in StreamSource.allCases {
            guard !Task.isCancelled else { return false }
            let candidates = await streamCandidates(videoID: videoID, source: source)
            fixedStreams.append(contentsOf: candidates.filter { $0.kind != .hlsMaster && $0.audioURL == nil })
            let masters = candidates.filter { $0.kind == .hlsMaster }
            let limit = source == .ytDlp || source == .ytDlpVisionOS ? 2 : 1
            if await tryStreams(masters, maxHeight: maxHeight, attempted: &attempted, limit: limit, startAt: startAt) {
                return true
            }
        }

        guard !Task.isCancelled else { return false }
        fixedStreamCandidates = fixedStreams.sorted { ($0.height ?? 0) > ($1.height ?? 0) }
        let eligible = fixedStreamCandidates.filter { candidate in
            maxHeight.map { (candidate.height ?? Int.max) <= $0 } ?? true
        }
        return await tryStreams(eligible, maxHeight: maxHeight, attempted: &attempted, limit: 3, startAt: startAt)
    }

    private func streamCandidates(
        videoID: String, source: StreamSource, deadline: ContinuousClock.Instant? = nil
    ) async -> [StreamCandidate] {
        let service = VideoService()
        switch source {
        case .ios:
            guard let info = try? await service.fetchInfo(id: videoID) else { return [] }
            return Self.nativeStreams(info, formats: info.formats, source: source)
        case .tv:
            guard let info = try? await service.fetchInfoViaTVHTML5(id: videoID) else { return [] }
            return Self.nativeStreams(info, formats: info.formats, source: source)
        case .formats:
            guard let result = try? await service.fetchInfoWithFormats(id: videoID) else { return [] }
            return Self.nativeStreams(result.info, formats: result.formats, source: source)
        case .ytDlpVisionOS, .ytDlp:
            do {
                let media = try await YtDlpInfoService().probe(
                    url: "https://www.youtube.com/watch?v=\(videoID)", useVisionOSClient: source == .ytDlpVisionOS,
                    deadline: deadline
                )
                let candidates = Self.probedStreams(from: media.formats, source: source)
                if candidates.isEmpty, !Task.isCancelled {
                    log.notice("\(source.rawValue, privacy: .public) found no compatible stream for \(videoID, privacy: .public)")
                }
                return candidates
            } catch {
                if !Task.isCancelled {
                    log.notice("\(source.rawValue, privacy: .public) playback probe failed for \(videoID, privacy: .public)")
                }
                return []
            }
        }
    }

    private func startHighestStream(
        videoID: String, quality: VideoQuality, startAt: StartPosition, startup: StreamStartup
    ) async -> Bool {
        let maxHeight = quality.heightCap
        let sources = StreamSource.allCases
        let localVOD = currentVideo?.isLive == false && !isAirPlayMode
        let highestStartup = quality == .highest && localVOD && streamRecoveryTask == nil ? startup : nil
        let preload4K = highestStartup != nil
        let (results, continuation) = AsyncStream<(StreamSource?, [StreamCandidate])>.makeStream()
        let lookups = sources.filter { $0 != .ytDlp }.map { source in
            Task { @MainActor in
                let candidates = await self.inspectStreamCandidates(videoID: videoID, source: source, preload4K: preload4K)
                guard !Task.isCancelled else { return }
                continuation.yield((source, candidates))
                if source == .ytDlpVisionOS {
                    let fallback = candidates.contains { $0.kind == .hlsMaster }
                        ? [] : await self.inspectStreamCandidates(videoID: videoID, source: .ytDlp, preload4K: preload4K)
                    guard !Task.isCancelled else { return }
                    continuation.yield((.ytDlp, fallback))
                }
            }
        }
        let comparisonDeadline = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            continuation.yield((nil, []))
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { continuation.yield((nil, [])) }
        }
        defer {
            comparisonDeadline.cancel()
            for lookup in lookups { lookup.cancel() }
            continuation.finish()
        }

        var iterator = results.makeAsyncIterator()
        var received: [StreamSource: [StreamCandidate]] = [:]
        var attempted = StreamAttempts()
        var elapsedDeadlines = 0
        // Give outstanding VOD lookups a little longer when only SD is ready.
        while received.count < sources.count, let (source, candidates) = await iterator.next() {
            if let source {
                received[source] = candidates
                if let highestStartup, attempted.early4KHLSURL == nil, !Task.isCancelled,
                   let candidate = candidates.first(where: { candidate in
                       guard let playlist = candidate.playlist, playlist.resolutions.first == 2160 else { return false }
                       return playlist.vlcPlaybackManifest(resolution: 2160) != nil
                   }) {
                    attempted.early4KHLSURL = candidate.url
                    let fixed = sources.flatMap { received[$0] ?? [] }.filter { $0.kind != .hlsMaster }
                    fixedStreamCandidates = Self.rankStreams(fixed, maxHeight: nil)
                    log.info("Highest: preparing verified 2160p HLS early; sources collected=\(received.count, privacy: .public)/\(sources.count, privacy: .public)")
                    if await tryVLCHLS(
                        candidate, maxHeight: maxHeight, selection: nil, minimumResolution: 2160,
                        startAt: startAt, highestStartup: highestStartup
                    ) {
                        return true
                    }
                    guard !Task.isCancelled else { return false }
                }
            } else {
                elapsedDeadlines += 1
            }
            guard elapsedDeadlines > 0 else { continue }
            if quality == .highest, elapsedDeadlines > 1 { break }
            let ranked = Self.rankStreams(received.values.flatMap { $0 }, maxHeight: maxHeight)
            if let best = ranked.first {
                let resolution = best.offeredResolution(maxHeight: maxHeight)
                if elapsedDeadlines > 1 || currentVideo?.isLive != false || isAirPlayMode
                    || resolution >= min(480, maxHeight ?? 480) { break }
            }
        }

        var probedFallback = false
        while !Task.isCancelled {
            let available = sources.flatMap { received[$0] ?? [] }
            let ranked = Self.rankStreams(available, maxHeight: maxHeight)
            fixedStreamCandidates = Self.rankStreams(available.filter { $0.kind != .hlsMaster }, maxHeight: nil)
            let waitingForLookups = received.count < sources.count && elapsedDeadlines < 2
            let needsFallbackProbe = !probedFallback
                && received[.ytDlpVisionOS]?.contains(where: { $0.kind == .hlsMaster }) == true
                && received[.ytDlp]?.isEmpty == true
            let canRetryVisionOS = quality == .highest && !startup.didRetryVisionOS
            let deferSD = canRetryVisionOS
                || (localVOD && (maxHeight ?? Int.max) > 360 && (waitingForLookups || needsFallbackProbe))
            if await tryStreams(
                ranked, maxHeight: maxHeight, attempted: &attempted,
                limit: max(0, 8 - attempted.combinedCount),
                preferHighestHLS: true, deferSD: deferSD, startAt: startAt, highestStartup: highestStartup
            ) {
                return true
            }
            guard !Task.isCancelled else { return false }
            if needsFallbackProbe, !waitingForLookups {
                // An advertised visionOS playlist can still fail preparation on this device.
                probedFallback = true
                received[.ytDlp] = await inspectStreamCandidates(videoID: videoID, source: .ytDlp, preload4K: preload4K)
                continue
            }
            if canRetryVisionOS, !waitingForLookups {
                startup.didRetryVisionOS = true
                if let refreshed = await retryVisionOSHLS(videoID: videoID), !Task.isCancelled {
                    // A fresh playlist can use the same URL as the one previously rejected.
                    var retryAttempts = StreamAttempts()
                    if await tryStreams(
                        [refreshed], maxHeight: maxHeight, attempted: &retryAttempts, limit: 1,
                        preferHighestHLS: true, deferSD: true, startAt: startAt, highestStartup: highestStartup
                    ) {
                        return true
                    }
                    if !Task.isCancelled { log.notice("Refreshed visionOS HLS could not start above 360p; using existing fallback candidates") }
                }
                continue
            }
            guard received.count < sources.count, let (source, candidates) = await iterator.next() else {
                let unrestrictedHLS = ranked.filter { attempted.restrictedHLS.contains($0.urls) }
                return await tryStreams(
                    unrestrictedHLS, maxHeight: maxHeight, attempted: &attempted,
                    limit: 1, preferHighestHLS: true, startAt: startAt, highestStartup: highestStartup
                )
            }
            if let source {
                received[source] = candidates
            } else {
                elapsedDeadlines += 1
            }
        }
        return false
    }

    private func retryVisionOSHLS(videoID: String) async -> StreamCandidate? {
        log.info("Highest: retrying visionOS HLS before falling back to 360p (4s lookup limit)")
        let deadline = ContinuousClock.now + .seconds(4)
        let (results, continuation) = AsyncStream<StreamCandidate>.makeStream()
        let lookup = Task { @MainActor in
            let candidates = await self.streamCandidates(videoID: videoID, source: .ytDlpVisionOS, deadline: deadline)
            guard !Task.isCancelled else { return }
            let masters = Self.rankStreams(candidates.filter { $0.kind == .hlsMaster }, maxHeight: nil)
            for var candidate in masters {
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
                let requestID = LogFileWriter.shared.isEnabled ? String(UUID().uuidString.prefix(8)) : nil
                guard let playlist = await self.inspectHLSPlaylist(at: candidate.url, diagnosticID: requestID),
                      playlist.resolutions.contains(where: { $0 > 360 }) else { continue }
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
                candidate.playlist = playlist
                candidate.manifestResolutions = playlist.resolutions.sorted()
                candidate.masterRequestID = requestID
                continuation.yield(candidate)
                continuation.finish()
                return
            }
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled { continuation.finish() }
        }
        defer {
            lookup.cancel()
            timer.cancel()
            continuation.finish()
        }

        // Python work that has already started cannot be preempted. The deadline
        // limits playback's wait even when the shared worker is busy.
        var iterator = results.makeAsyncIterator()
        let candidate = await iterator.next()
        guard !Task.isCancelled else { return nil }
        if let candidate {
            log.info("Highest: visionOS HLS retry found up to \(candidate.offeredResolution(maxHeight: nil), privacy: .public)p")
        } else if ContinuousClock.now >= deadline {
            log.notice("Highest: visionOS HLS retry timed out; using existing fallback candidates")
        } else {
            log.info("Highest: visionOS HLS retry returned no playlist above 360p")
        }
        return candidate
    }

    private static func rankStreams(_ candidates: [StreamCandidate], maxHeight: Int?) -> [StreamCandidate] {
        let cap = maxHeight ?? Int.max
        return candidates.filter { $0.kind == .hlsMaster || ($0.height ?? Int.max) <= cap }.sorted { lhs, rhs in
            let lhsResolution = lhs.offeredResolution(maxHeight: maxHeight)
            let rhsResolution = rhs.offeredResolution(maxHeight: maxHeight)
            if lhsResolution != rhsResolution { return lhsResolution > rhsResolution }
            if (lhs.audioURL == nil) != (rhs.audioURL == nil) { return lhs.audioURL == nil }
            return lhs.kind == .hlsMaster && rhs.kind != .hlsMaster
        }
    }

    private func inspectStreamCandidates(
        videoID: String, source: StreamSource, preload4K: Bool = false
    ) async -> [StreamCandidate] {
        var candidates = await streamCandidates(videoID: videoID, source: source)
        if currentVideo?.isLive != false || isAirPlayMode {
            candidates.removeAll { $0.audioURL != nil }
        }
        var triedPreloading4K = false
        for index in candidates.indices where candidates[index].kind == .hlsMaster {
            guard !Task.isCancelled else { return [] }
            let needsResolutionLookup = candidates[index].manifestResolutions.isEmpty
            let shouldPreload = preload4K && !triedPreloading4K && candidates[index].manifestResolutions.last == 2160
            if shouldPreload { triedPreloading4K = true }
            if needsResolutionLookup || shouldPreload {
                let url = candidates[index].url
                let requestID = preload4K && LogFileWriter.shared.isEnabled ? String(UUID().uuidString.prefix(8)) : nil
                if let playlist = await inspectHLSPlaylist(at: url, diagnosticID: requestID), !playlist.resolutions.isEmpty {
                    candidates[index].playlist = playlist
                    candidates[index].manifestResolutions = Array(playlist.resolutions.reversed())
                    candidates[index].masterRequestID = requestID
                } else if needsResolutionLookup, !Task.isCancelled {
                    candidates[index].manifestResolutions = await hlsResolutions(at: url)
                }
            }
            guard !Task.isCancelled else { return [] }
            let label = candidates[index].manifestResolutions.map { "\($0)p" }.joined(separator: ", ")
            log.info("HLS resolutions from \(source.rawValue, privacy: .public): \(label.isEmpty ? "unknown" : label, privacy: .public)")
        }
        let paired = Set(candidates.filter { $0.audioURL != nil }.compactMap(\.resolution)).sorted(by: >)
        let combinedCount = candidates.count(where: { $0.audioURL == nil })
        let heights = paired.map { "\($0)p" }.joined(separator: ", ")
        log.info("Stream candidates from \(source.rawValue, privacy: .public): combined=\(combinedCount, privacy: .public) separate=\(heights.isEmpty ? "none" : heights, privacy: .public)")
        return candidates
    }

    private func inspectHLSPlaylist(at url: URL, diagnosticID: String? = nil) async -> HLSResolutionPlaylist? {
        await withTaskGroup(of: HLSResolutionPlaylist?.self) { group in
            group.addTask { try? await HLSResolutionPlaylist.load(from: url, diagnosticID: diagnosticID) }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return nil
            }
            let playlist = await group.next() ?? nil
            group.cancelAll()
            return playlist
        }
    }

    private func hlsResolutions(at url: URL) async -> [Int] {
        let asset = AVURLAsset(url: url)
        let deadline = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { asset.cancelLoading() }
        }
        defer { deadline.cancel() }
        guard let variants = try? await asset.load(.variants) else { return [] }
        let resolutions = variants.compactMap { variant -> Int? in
            guard let size = variant.videoAttributes?.presentationSize else { return nil }
            let dimension = min(size.width, size.height)
            return dimension > 0 ? Int(exactly: dimension.rounded()) : nil
        }
        return Set(resolutions).sorted()
    }

    private func applyStreamLimit(_ resolution: Int?, to item: AVPlayerItem) {
        guard let resolution else {
            item.preferredMaximumResolution = .zero
            return
        }
        // Allow standard 16:9 and wider cinema variants at the selected resolution.
        item.preferredMaximumResolution = CGSize(width: resolution * 2, height: resolution)
    }

    private func tryStreams(
        _ candidates: [StreamCandidate], maxHeight: Int?, attempted: inout StreamAttempts, limit: Int,
        preferHighestHLS: Bool = false, deferSD: Bool = false, startAt: StartPosition = .init(),
        highestStartup: StreamStartup? = nil
    ) async -> Bool {
        var remaining = limit
        let hasUntriedHD = candidates.contains { candidate in
            if candidate.kind == .hlsMaster {
                let cap = maxHeight ?? Int.max
                return !attempted.restrictedHLS.contains(candidate.urls)
                    && candidate.manifestResolutions.contains { ($0 == 1080 || $0 == 720) && $0 <= cap }
            }
            guard let resolution = candidate.resolution, resolution == 1080 || resolution == 720 else { return false }
            if candidate.audioURL != nil { return !attempted.separateResolutions.contains(resolution) }
            return !attempted.urls.contains(candidate.urls)
        }
        let restrictHLS = deferSD || hasUntriedHD
        for candidate in candidates {
            guard !Task.isCancelled else { return false }
            let resolution = candidate.offeredResolution(maxHeight: maxHeight)
            if deferSD, resolution <= 360 { continue }
            if (streamRecoveryTask != nil || candidate.audioURL != nil), Self.streamHasExpired(candidate.urls) {
                log.info("Skipping expired stream: \(self.streamLabel(candidate), privacy: .public)")
                continue
            }
            if candidate.audioURL != nil {
                guard currentVideo?.isLive == false, !isAirPlayMode,
                      attempted.beginSeparateResolution(resolution) else { continue }
                if await tryVLCCandidate(candidate, maxHeight: maxHeight, startAt: startAt) { return true }
                guard !Task.isCancelled else { return false }
                if !attempted.comparedAudio, let alternate = candidate.alternateAudio {
                    var comparison = candidate
                    comparison.audio = alternate
                    if !Self.streamHasExpired(comparison.urls) {
                        attempted.comparedAudio = true
                        log.info("Retrying same video format \(candidate.formatID, privacy: .public) with audio \(alternate.formatID, privacy: .public)")
                        if await tryVLCCandidate(comparison, maxHeight: maxHeight, startAt: startAt) { return true }
                    }
                }
                continue
            }
            let isSDMP4 = candidate.kind == .mp4 && resolution <= 360
            let excludedHLSResolution = attempted.early4KHLSURL == candidate.url ? 2160 : nil
            let useReservedSD = remaining == 0 && preferHighestHLS && isSDMP4 && !attempted.usedReservedSD
                && currentVideo?.isLive == false && !isAirPlayMode
            guard remaining > 0 || useReservedSD else { continue }
            if candidate.kind == .hlsMaster, restrictHLS, currentVideo?.isLive == false, !isAirPlayMode {
                guard resolution > 360, attempted.restrictedHLS.insert(candidate.urls).inserted else { continue }
                remaining -= 1
                if await tryVLCHLS(
                    candidate, maxHeight: maxHeight, selection: nil, minimumResolution: 361,
                    startAt: startAt, highestStartup: highestStartup, excludedHLSResolution: excludedHLSResolution
                ) {
                    return true
                }
                continue
            }
            guard attempted.urls.insert(candidate.urls).inserted else { continue }
            if useReservedSD { attempted.usedReservedSD = true } else { remaining -= 1 }

            if currentVideo?.isLive == false {
                if isAirPlayMode {
                    let source = VLCSource(url: candidate.url, maximumResolution: maxHeight)
                    if await startNativeAirPlaySource(source, candidate: candidate, startAt: startAt) { return true }
                } else {
                    if isSDMP4 {
                        let tried = attempted.separateResolutions.sorted(by: >).map(String.init).joined(separator: ",")
                        let offered = Set(candidates.filter { $0.audioURL != nil }.compactMap(\.resolution))
                        let unavailable = [1080, 720].filter { !offered.contains($0) }.map(String.init).joined(separator: ",")
                        log.info("Trying SD MP4: separate-track resolutions tried=\(tried.isEmpty ? "none" : tried, privacy: .public) 1080p/720p unavailable or capped=\(unavailable.isEmpty ? "none" : unavailable, privacy: .public)")
                    }
                    if await tryVLCCandidate(
                        candidate, maxHeight: maxHeight, startAt: startAt,
                        highestStartup: highestStartup, excludedHLSResolution: excludedHLSResolution
                    ) { return true }
                }
                continue
            }
            player.allowsExternalPlayback = true

            if candidate.kind == .hlsMaster {
                if await tryHLSStream(candidate, maxHeight: maxHeight, preferHighest: preferHighestHLS) { return true }
            } else if await prepareStream(AVPlayerItem(url: candidate.url), label: streamLabel(candidate)) {
                activateStream(candidate.kind)
                loadState = .readyToPlay
                return true
            }
        }
        return false
    }

    private func startNativeAirPlaySource(
        _ source: VLCSource, candidate: StreamCandidate? = nil, startAt: StartPosition
    ) async -> Bool {
        player.allowsExternalPlayback = true
        let item = AVPlayerItem(url: source.url)
        if candidate?.kind == .hlsMaster { applyStreamLimit(source.maximumResolution, to: item) }
        guard await prepareStream(item, label: "AirPlay source"), !Task.isCancelled else { return false }
        let duration = item.duration.seconds
        if streamRecoveryTask != nil, duration > 0, startAt.seconds >= duration {
            player.removeAllItems()
            return false
        }
        let historyTarget = resolveHistoryTarget(startAt, duration: duration)
        let position = historyTarget ?? startAt.seconds
        if position > 0, !duration.isFinite || duration <= 0 || position < duration {
            let target = CMTime(seconds: position, preferredTimescale: 600)
            let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
            let didSeek = await player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
            guard !Task.isCancelled, player.currentItem === item else { return false }
            guard didSeek, item.status == .readyToPlay else {
                player.removeAllItems()
                return false
            }
        }
        if let historyTarget, !verifyHistoryStart(historyTarget, actual: item.currentTime().seconds, engine: "AVPlayer") {
            player.removeAllItems()
            return false
        }
        currentVLCSource = source
        let master = candidate.flatMap { candidate in
            candidate.kind == .hlsMaster
                ? HLSPlayback(candidate: candidate, playlist: candidate.playlist, loader: nil, resolution: nil)
                : nil
        }
        activateStream(candidate?.kind, hls: master)
        loadState = .readyToPlay
        syncNativePlaybackState()
        return true
    }

    private func tryVLCCandidate(
        _ candidate: StreamCandidate, maxHeight: Int?, selection: Int? = nil, continuing: Bool = false,
        startAt: StartPosition = .init(), highestStartup: StreamStartup? = nil, excludedHLSResolution: Int? = nil
    ) async -> Bool {
        if candidate.kind == .hlsMaster {
            return await tryVLCHLS(
                candidate, maxHeight: maxHeight, selection: selection, continuing: continuing,
                startAt: startAt, highestStartup: highestStartup, excludedHLSResolution: excludedHLSResolution
            )
        }
        let label = streamLabel(candidate)
        if candidate.audioURL != nil, Self.streamHasExpired(candidate.urls) {
            log.notice("VLCKit stream expired: \(label, privacy: .public)")
            return false
        }
        let attemptID = String(UUID().uuidString.prefix(8))
        let diagnosticLabel = "attempt=\(attemptID) \(label)"
        log.info("Trying VLCKit stream: \(diagnosticLabel, privacy: .public)")
        let expectedResolution = selection ?? (candidate.audioURL == nil ? nil : candidate.resolution)
        let source = VLCSource(
            url: candidate.url, resolution: expectedResolution, maximumResolution: maxHeight, audioURL: candidate.audioURL
        )
        guard await startVLC(
            source, selection: selection, continuing: continuing, startAt: startAt,
            startupDiagnosticLabel: attemptID
        ) else {
            if !Task.isCancelled {
                log.notice("VLCKit stream rejected: \(diagnosticLabel, privacy: .public)")
                if let audio = candidate.audio, LogFileWriter.shared.isEnabled {
                    let video = candidate.url
                    let videoID = candidate.formatID
                    Task {
                        let config = URLSessionConfiguration.ephemeral
                        config.timeoutIntervalForRequest = 3
                        config.timeoutIntervalForResource = 4
                        config.httpShouldSetCookies = false
                        config.urlCredentialStorage = nil
                        let session = URLSession(configuration: config)
                        defer { session.invalidateAndCancel() }
                        async let videoStatus = Self.streamResponseStatus(video, session: session)
                        async let audioStatus = Self.streamResponseStatus(audio.url, session: session)
                        let (videoResult, audioResult) = await (videoStatus, audioStatus)
                        self.log.info("VLCKit range probe attempt=\(attemptID, privacy: .public) video=\(videoID, privacy: .public) \(videoResult, privacy: .public) audio=\(audio.formatID, privacy: .public) \(audioResult, privacy: .public)")
                    }
                }
            }
            return false
        }
        log.info("Selected VLCKit stream: \(diagnosticLabel, privacy: .public)")
        activateStream(candidate.kind)
        return true
    }

    private nonisolated static func streamResponseStatus(_ url: URL, session: URLSession) async -> String {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host == "googlevideo.com" || host.hasSuffix(".googlevideo.com") else { return "not a YouTube media URL" }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            // Fetch headers only. A server can ignore the Range header and return the full media.
            bytes.task.cancel()
            guard let http = response as? HTTPURLResponse else { return "non-HTTP response" }
            let mime = http.mimeType?.lowercased() ?? ""
            let kind = mime.hasPrefix("video/") ? "video" : mime.hasPrefix("audio/") ? "audio" : "other"
            return "HTTP \(http.statusCode) type=\(kind)"
        } catch let error as URLError {
            return "URL error \(error.code.rawValue)"
        } catch {
            return "request failed"
        }
    }

    private func tryVLCHLS(
        _ candidate: StreamCandidate, maxHeight: Int?, selection: Int?,
        cachedPlaylist: HLSResolutionPlaylist? = nil, continuing: Bool = false, minimumResolution: Int? = nil,
        startAt: StartPosition = .init(), highestStartup: StreamStartup? = nil, excludedHLSResolution: Int? = nil
    ) async -> Bool {
        var playlist = cachedPlaylist ?? candidate.playlist
        var masterRequestID = candidate.masterRequestID
        if playlist == nil {
            if LogFileWriter.shared.isEnabled, selection == 2160 || candidate.manifestResolutions.contains(2160) {
                masterRequestID = String(UUID().uuidString.prefix(8))
            }
            playlist = try? await HLSResolutionPlaylist.load(from: candidate.url, diagnosticID: masterRequestID)
        }
        guard !Task.isCancelled else { return false }

        var activeCandidate = candidate
        activeCandidate.masterRequestID = masterRequestID
        let eligible = playlist?.resolutions.filter { $0 <= (maxHeight ?? Int.max) && $0 >= (minimumResolution ?? 0) } ?? []
        let attempts = selection.map { [$0] } ?? eligible.enumerated().compactMap { index, resolution in
            index < 3 || (minimumResolution != nil && (resolution == 1080 || resolution == 720)) ? resolution : nil
        }
        for resolution in attempts where resolution != excludedHLSResolution {
            for codec in [HLSResolutionPlaylist.VLCCodecSelection.vp9, .other] {
                guard !Task.isCancelled else { return false }
                guard let manifest = playlist?.vlcPlaybackManifest(resolution: resolution, codec: codec) else { continue }
                let isFirst4K = resolution == 2160 && highestStartup?.usedExtended4KPreparation == false
                if isFirst4K { highestStartup?.usedExtended4KPreparation = true }
                let shortPreparation = minimumResolution != nil && !requiresBufferedStreamRecovery
                let preparationSeconds = shortPreparation ? (isFirst4K ? 10 : 6) : 12
                let attemptID = resolution == 2160 ? String(UUID().uuidString.prefix(8)) : nil
                let source = VLCSource(url: candidate.url, manifest: manifest, resolution: resolution, maximumResolution: maxHeight)
                log.info("""
                    Trying VLCKit HLS resolution=\(resolution, privacy: .public)p codec=\(codec.rawValue, privacy: .public) \
                    source=\(candidate.source.rawValue, privacy: .public) attempt=\(attemptID ?? "untracked", privacy: .public) \
                    masterRequest=\(masterRequestID ?? "untracked", privacy: .public) preparationLimit=\(preparationSeconds, privacy: .public)s
                    """)
                let started = await startVLC(
                    source, selection: selection, continuing: continuing, startAt: startAt,
                    startupDiagnosticLabel: attemptID, preparationTimeout: .seconds(preparationSeconds),
                    highestStartup: highestStartup
                )
                if started {
                    if let attemptID { log.info("Selected VLCKit 2160p HLS attempt=\(attemptID, privacy: .public)") }
                    activateStream(.hlsMaster, hls: HLSPlayback(candidate: activeCandidate, playlist: playlist, loader: nil, resolution: resolution))
                    return true
                }
                if let attemptID, !Task.isCancelled {
                    log.notice("VLCKit 2160p HLS rejected attempt=\(attemptID, privacy: .public)")
                }
            }
        }

        guard selection == nil, minimumResolution == nil, !Task.isCancelled else { return false }
        for codec in [HLSResolutionPlaylist.VLCCodecSelection.preferVP9, .all] {
            guard !Task.isCancelled else { return false }
            let manifest = codec == .preferVP9 || maxHeight != nil
                ? playlist?.vlcPlaybackManifest(maximumResolution: maxHeight, codec: codec)
                : nil
            guard manifest != nil || (codec == .all && maxHeight == nil) else { continue }
            let source = VLCSource(url: candidate.url, manifest: manifest, maximumResolution: maxHeight)
            if await startVLC(source, continuing: continuing, startAt: startAt) {
                activateStream(.hlsMaster, hls: HLSPlayback(candidate: activeCandidate, playlist: playlist, loader: nil, resolution: nil))
                return true
            }
        }
        return false
    }

    private func tryHLSStream(
        _ candidate: StreamCandidate, maxHeight: Int?, preferHighest: Bool,
        exactResolution: Int? = nil, cachedPlaylist: HLSResolutionPlaylist? = nil
    ) async -> Bool {
        var playlist = cachedPlaylist ?? candidate.playlist
        if playlist == nil, preferHighest || exactResolution != nil {
            playlist = try? await HLSResolutionPlaylist.load(from: candidate.url)
        }
        guard !Task.isCancelled else { return false }

        let label = streamLabel(candidate)
        if let playlist {
            let eligible = playlist.resolutions.filter { $0 <= (maxHeight ?? Int.max) }
            let attempts = exactResolution.map { [$0] } ?? (preferHighest ? Array(eligible.prefix(3)) : [])
            for resolution in attempts {
                guard !Task.isCancelled else { return false }
                guard let playback = playlist.makePlayback(resolution: resolution) else { continue }
                let item = AVPlayerItem(asset: playback.asset)
                let timeout: Duration = exactResolution == nil ? .seconds(4) : .seconds(8)
                guard await prepareStream(item, label: "\(label) selected=\(resolution)p", expectedResolution: resolution, timeout: timeout) else { continue }
                activateStream(.hlsMaster, hls: HLSPlayback(candidate: candidate, playlist: playlist, loader: playback.loader, resolution: resolution))
                loadState = .readyToPlay
                return true
            }
        }

        guard exactResolution == nil, !Task.isCancelled else { return false }
        let item = AVPlayerItem(url: candidate.url)
        applyStreamLimit(maxHeight, to: item)
        guard await prepareStream(item, label: "\(label) adaptive") else { return false }
        activateStream(.hlsMaster, hls: HLSPlayback(candidate: candidate, playlist: playlist, loader: nil, resolution: nil))
        loadState = .readyToPlay
        return true
    }

    private func activateStream(_ kind: StreamCandidate.Kind?, hls: HLSPlayback? = nil) {
        hlsPlaylistTask?.cancel()
        hlsPlaylistTask = nil
        activeStreamKind = kind
        activeHLSPlayback = hls
        guard let hls, hls.playlist == nil, hls.resolutions.isEmpty, let item = player.currentItem else { return }

        let url = hls.candidate.url
        hlsPlaylistTask = Task { [weak self, weak item] in
            let playlist = try? await HLSResolutionPlaylist.load(from: url)
            guard !Task.isCancelled, let self, let item, self.player.currentItem === item else { return }
            self.activeHLSPlayback?.playlist = playlist
            self.hlsPlaylistTask = nil
        }
    }

    private func streamLabel(_ candidate: StreamCandidate) -> String {
        let offered = (candidate.manifestResolutions.last ?? candidate.resolution).map { "\($0)p" } ?? "unknown"
        let base = "\(candidate.source.rawValue) \(candidate.kind.rawValue) format=\(candidate.formatID) offeredMax=\(offered)"
        guard let audio = candidate.audio else { return base }
        return "\(base) videoCodec=\(candidate.videoCodec ?? "unknown") audioFormat=\(audio.formatID) audioCodec=\(audio.codec ?? "unknown")"
    }

    /// Wait for preparation before requesting playback so a timed-out item cannot write to history.
    private func prepareStream(
        _ item: AVPlayerItem, label: String, expectedResolution: Int? = nil, timeout: Duration = .seconds(8)
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        log.info("Trying stream: \(label, privacy: .public)")
        loadItem(item, isStreamCandidate: true)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !Task.isCancelled, player.currentItem === item, item.status == .unknown, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }

        guard !Task.isCancelled else { return false }
        if player.currentItem === item, item.status == .readyToPlay {
            let size = item.presentationSize
            let shortSide = min(size.width, size.height)
            if let expectedResolution, shortSide > 0, abs(shortSide - CGFloat(expectedResolution)) > 16 {
                log.notice("Stream resolution mismatch: \(label, privacy: .public) rendered=\(shortSide, privacy: .public)p")
                player.removeAllItems()
                return false
            }
            log.info("Stream ready: \(label, privacy: .public) size=\(size.width, privacy: .public)x\(size.height, privacy: .public)")
            return true
        }

        if let error = item.error as NSError? {
            log.notice("Stream failed: \(label, privacy: .public) domain=\(error.domain, privacy: .public) code=\(error.code, privacy: .public)")
        } else if player.currentItem === item, item.status == .unknown {
            log.notice("Stream preparation timed out: \(label, privacy: .public)")
        } else {
            log.notice("Stream item became unavailable: \(label, privacy: .public)")
        }
        if player.currentItem === item { player.removeAllItems() }
        return false
    }

    private static func nativeStreams(_ info: VideoInfo, formats: [VideoFormat], source: StreamSource) -> [StreamCandidate] {
        let manifest = info.streamingURL.map {
            StreamCandidate(url: $0, source: source, formatID: "manifest", kind: .hlsMaster, height: nil, width: nil)
        }
        let progressive = formats.filter {
            $0.containsBothTracks && $0.url != nil && $0.mimeType.lowercased().contains("mp4")
        }
        .compactMap { format in
            format.url.map { url in
                let itag = YouTubeMediaDiagnostics.itag(in: url)
                return StreamCandidate(
                    url: url, source: source, formatID: itag.map(String.init) ?? format.id, kind: .mp4,
                    height: format.height ?? (itag == 18 ? 360 : nil),
                    width: format.width ?? (itag == 18 ? 640 : nil)
                )
            }
        }
        let direct = formats.filter { $0.url?.scheme?.lowercased() == "https" && $0.url?.host != nil }
        let audio = direct.filter { $0.isAudioOnly && $0.mimeType.lowercased().hasPrefix("audio/mp4") }
            .max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
        let separate = direct.compactMap { format -> StreamCandidate? in
            guard let audio, let audioURL = audio.url, let url = format.url, format.isVideoOnly,
                  let height = format.height, height > 0 else { return nil }
            let mime = format.mimeType.lowercased()
            guard mime.hasPrefix("video/mp4") || mime.hasPrefix("video/webm") else { return nil }
            let videoID = YouTubeMediaDiagnostics.itag(in: url).map(String.init) ?? format.id
            let audioID = YouTubeMediaDiagnostics.itag(in: audioURL).map(String.init) ?? audio.id
            return StreamCandidate(
                url: url, source: source, formatID: videoID, kind: .separateTracks,
                height: height, width: format.width,
                audio: StreamAudio(url: audioURL, formatID: audioID, codec: audio.mimeType), videoCodec: format.mimeType
            )
        }
        return [manifest].compactMap { $0 } + progressive + separate
    }

    private static func probedStreams(from formats: [RemoteFormat], source: StreamSource) -> [StreamCandidate] {
        let playable = formats.filter {
            $0.url?.scheme?.lowercased() == "https" && $0.url?.host != nil
        }
        .sorted { ($0.height ?? 0) > ($1.height ?? 0) }
        let hlsFormats = playable.filter { $0.protocolKind == .hls }
        let manifestsWithAudio = Set(hlsFormats.filter { $0.hasAudio || $0.isHLSAudioRendition }.compactMap(\.manifestURL))
        let videoByManifest = Dictionary(grouping: hlsFormats.filter(\.hasVideo), by: \.manifestURL)
        var seenManifests: Set<URL> = []
        let masters = hlsFormats.compactMap { format -> StreamCandidate? in
            guard format.hasVideo, let url = format.manifestURL,
                  url.scheme?.lowercased() == "https", url.host != nil,
                  manifestsWithAudio.contains(url), seenManifests.insert(url).inserted else { return nil }
            let resolutions = videoByManifest[url, default: []].compactMap { variant -> Int? in
                guard let height = variant.height else { return nil }
                return min(variant.width ?? height, height)
            }
            return StreamCandidate(
                url: url, source: source, formatID: format.id, kind: .hlsMaster, height: nil, width: nil,
                manifestResolutions: Set(resolutions.filter { $0 > 0 }).sorted()
            )
        }
        let hls = masters + hlsFormats.filter { $0.isProgressive }.compactMap { format in
            format.url.map { StreamCandidate(url: $0, source: source, formatID: format.id, kind: .hls, height: format.height, width: format.width) }
        }
        let mp4 = playable.filter {
            $0.isProgressive && $0.protocolKind == .https && $0.ext.lowercased() == "mp4"
                && ($0.vcodec?.lowercased().hasPrefix("avc1") == true || $0.vcodec?.lowercased() == "h264")
                && ($0.acodec?.lowercased().hasPrefix("mp4a") == true || $0.acodec?.lowercased() == "aac")
        }
        .compactMap { format in
            format.url.map { StreamCandidate(url: $0, source: source, formatID: format.id, kind: .mp4, height: format.height, width: format.width) }
        }
        let direct = playable.filter { $0.protocolKind == .https }
        let audioFormats = direct.filter { format in
            format.isAudioOnly && format.ext.lowercased() == "m4a"
                && (format.acodec?.lowercased().hasPrefix("mp4a") == true || format.acodec?.lowercased() == "aac")
        }
        let audio = audioFormats.max { ($0.abr ?? $0.tbr ?? 0) < ($1.abr ?? $1.tbr ?? 0) }
        let alternateAudio = audioFormats.first(where: { $0.id == "140" }).flatMap { format in
            format.url.map { StreamAudio(url: $0, formatID: format.id, codec: format.acodec) }
        }
        let separate = direct.compactMap { format -> StreamCandidate? in
            guard let audio, let audioURL = audio.url, let url = format.url, format.isVideoOnly,
                  let height = format.height, height > 0, ["mp4", "webm"].contains(format.ext.lowercased())
            else { return nil }
            return StreamCandidate(
                url: url, source: source, formatID: format.id, kind: .separateTracks,
                height: height, width: format.width,
                audio: StreamAudio(url: audioURL, formatID: audio.id, codec: audio.acodec),
                alternateAudio: audio.id == "140-drc" && alternateAudio?.url != audioURL ? alternateAudio : nil,
                videoCodec: format.vcodec
            )
        }
        return hls + mp4 + separate
    }

    /// Fetches `MoreVideoInfosResponse` for the current video and appends the recommended videos to
    /// the queue. This is what makes the player behave like the YouTube app: tap any video and a
    /// fresh "up next" queue is ready to advance when the current track ends.
    private func fillQueueWithRecommendations(for seed: Video) async {
        guard !isMusicPlayback, let currentVideoID = currentVideo?.id else { return }
        do {
            let info = try await VideoService().fetchMoreInfo(id: seed.id)
            guard !Task.isCancelled, !isMusicPlayback, currentVideo?.id == currentVideoID else { return }
            if let video = currentVideo, video.id == seed.id, video.channelThumbnailURL == nil,
               let channelThumbnailURL = info.video.channelThumbnailURL {
                currentVideo = Video(
                    id: video.id,
                    title: video.title,
                    channelID: video.channelID,
                    channelName: video.channelName,
                    channelThumbnailURL: channelThumbnailURL,
                    thumbnailURL: video.thumbnailURL,
                    duration: video.duration,
                    viewCount: video.viewCount,
                    publishedAt: video.publishedAt,
                    publishedRelative: video.publishedRelative,
                    descriptionSnippet: video.descriptionSnippet,
                    isLive: video.isLive,
                    isShort: video.isShort
                )
            }
            // Only append recommendations that aren't already queued, preserving the user's own
            // ordering if they came from a "Play all" playlist load.
            let existingIDs = Set(queue.items.map(\.id))
            let toAppend = info.recommended.filter { !existingIDs.contains($0.id) }
            for rec in toAppend {
                queue.append(rec)
            }
            log.info("Queued \(toAppend.count, privacy: .public) recommendations for \(seed.id, privacy: .public)")
        } catch {
            log.notice("Recommendation fetch failed for \(seed.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private func installObservers() {
        // Periodic time observation via Combine-friendly bridging.
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard self.vlcPlayback == nil, self.streamRecoveryTask == nil else { return }
                self.sampleWatchHistory(at: time.seconds)
                self.elapsed = time.seconds.isFinite ? time.seconds : 0
                if let item = self.player.currentItem {
                    let total = item.duration.seconds
                    if total.isFinite { self.duration = total }
                    if self.player.timeControlStatus == .playing {
                        if let source = self.pendingMusicDownloadSource, let track = self.currentMusicTrack,
                           self.elapsed > 0, total.isFinite, total > 0 {
                            MusicDownloadManager.shared.rememberPlayedHLS(
                                source, trackID: track.id, duration: total, urlExpiry: Self.streamURLExpiration(source.url)
                            )
                            self.pendingMusicDownloadSource = nil
                        }
                        if self.musicAccessLogObservation != nil, self.musicBitrate?.isEstimated != false,
                           ContinuousClock.now >= self.nextMusicBitrateSampleTime {
                            self.refreshMusicBitrate(for: item)
                        }
                        self.sampleNativePlaybackDiagnostics(item)
                        self.nativeProgressItem = item
                        self.saveThumbnailProgress(at: item.currentTime().seconds, mediaDuration: total)
                    }
                }
                self.updateNowPlaying()
            }
        }

        watchHistoryTimeJumpObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            MainActor.assumeIsolated {
                guard let self, self.vlcPlayback == nil, self.player.currentItem === item,
                      self.seekTask == nil else { return }
                let position = item.currentTime().seconds
                self.flushWatchHistory(state: .playing)
                self.saveThumbnailProgress(at: position, mediaDuration: item.duration.seconds, force: true)
                self.recordWatchHistorySeek(at: position)
            }
        }

        nativeMediaSelectionObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.mediaSelectionDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item else { return }
                self.nativeMediaSelection = item.currentMediaSelection
            }
        }

        // Auto-advance on item end.
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, let item = notification.object as? AVPlayerItem else { return }
            MainActor.assumeIsolated {
                guard self.vlcPlayback == nil, self.loadState == .readyToPlay,
                      self.player.currentItem == nil || self.player.currentItem === item else { return }
                self.cancelStreamResumeCheck()
                self.streamWasPaused = false
                if self.player.currentItem === item || self.nativeProgressItem === item {
                    self.saveThumbnailProgress(at: 0, mediaDuration: item.duration.seconds, completed: true)
                    self.nativeProgressItem = nil
                }
                self.isHoldingPlaybackBoost = false
                self.endWatchHistory(at: item.currentTime().seconds)
                self.shouldRecordWatchHistory = !self.isFromURLFile && !self.isMusicPlayback
                self.isPlaying = false
                self.playbackCompletionID = UUID()
                if self.isMusicPlayback {
                    if self.hasNextMusicTrack {
                        self.playNext()
                        return
                    }
                    self.player.seek(to: .zero)
                    if self.musicQueue.repeatsOneTrack { self.play() }
                }
                self.updateNowPlaying()
                if self.preferences.autoplayNext, !self.isFromURLFile, !self.isMusicPlayback { self.playNext() }
            }
        }

        externalPlaybackObservation = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] _, change in
            guard let self, let active = change.newValue else { return }
            Task { @MainActor in
                guard self.player.isExternalPlaybackActive == active else { return }
                let wasActive = self.isExternalPlaybackActive
                self.isExternalPlaybackActive = active
                if wasActive, !active, self.isAirPlayMode, self.loadState == .readyToPlay, self.player.currentItem != nil {
                    self.stopAirPlay()
                }
            }
        }

        // Mirror AVPlayer's transport state into our `isPlaying` flag so the custom transport row
        // under the video title (and the popup-bar play/pause glyph) reflects taps on the native
        // AVPlayerViewController controls. Without this, hitting the native pause button on the
        // video surface left our SwiftUI button showing "Pause" forever.
        // Persist user-driven speed changes from AVPlayerViewController's built-in speed menu.
        // The menu writes to `defaultRate`; KVO catches the write and we save it to prefs so the
        // next app launch starts at the same speed.
        defaultRateObservation = player.observe(\.defaultRate, options: [.new]) { [weak self] _, change in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let speed = player.defaultRate
                guard speed.isFinite, speed > 0 else { return }
                storePlaybackSpeed(speed)
            }
        }

        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] avPlayer, _ in
            guard let self else { return }
            let status = avPlayer.timeControlStatus
            let observedItem = avPlayer.currentItem
            Task { @MainActor in
                guard self.vlcPlayback == nil, self.player.timeControlStatus == status,
                      self.player.currentItem === observedItem, self.streamRecoveryTask == nil else { return }
                switch status {
                case .playing:
                    if self.prepareStreamResume() { return }
                    if let observedItem {
                        let time = observedItem.currentTime().seconds
                        self.nativeProgressItem = observedItem
                        self.saveThumbnailProgress(at: time, mediaDuration: observedItem.duration.seconds)
                        self.recordWatchHistoryIfNeeded(at: time)
                        self.resumeWatchHistorySyncIfNeeded(at: time)
                        if self.watchHistoryPlayback?.lastSample == nil {
                            self.collectWatchHistorySample(at: time)
                        }
                    }
                    if !self.isPlaying {
                        self.log.info("KVO timeControlStatus → playing (sync isPlaying=true)")
                        self.isPlaying = true
                    }
                case .paused:
                    if self.canRecoverStream, self.loadState == .readyToPlay,
                       let observedItem, observedItem.status == .readyToPlay,
                       self.nativeProgressItem === observedItem || self.streamResumeCheck != nil {
                        self.cancelStreamResumeCheck()
                        self.streamWasPaused = true
                    }
                    self.endPlaybackBoost()
                    self.saveCurrentThumbnailProgress()
                    if !self.isChangingResolution {
                        self.finishPausedWatchHistory(at: observedItem?.currentTime().seconds)
                    }
                    if self.isPlaying {
                        self.log.info("KVO timeControlStatus → paused (sync isPlaying=false)")
                        self.isPlaying = false
                    }
                case .waitingToPlayAtSpecifiedRate:
                    if self.prepareStreamResume() { return }
                    // Buffering / stalled. Treat as "playing" so the UI still shows pause icon,
                    // matching what the native AVPlayerViewController shows.
                    if !self.isPlaying {
                        self.isPlaying = true
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    private func updateNowPlaying() {
        guard let video = currentVideo else { return }
        NowPlayingCenter.update(
            title: video.title,
            artist: video.channelName,
            duration: duration,
            elapsed: elapsed,
            rate: isPlaying ? 1.0 : 0.0,
            artwork: currentArtwork
        )
    }

    /// Resolves an artwork image for the given video and stores it in `currentArtwork`. Tries three
    /// sources in order:
    ///  1. Kingfisher's in-memory cache for the video's `thumbnailURL` (synchronous → no flicker).
    ///  2. `DownloadsStore`'s xattr-stored compressed thumbnail (for videos played from the Downloads tab,
    ///     where the constructed `Video` has `thumbnailURL == nil`).
    ///  3. Async network/disk fetch through Kingfisher.
    /// Clears artwork immediately so the previous video's preview doesn't linger on the lock screen.
    private func refreshArtwork(for video: Video) {
        currentArtwork = nil

        if let url = video.thumbnailURL,
           let cached = ImageCache.default.retrieveImageInMemoryCache(forKey: url.cacheKey) {
            currentArtwork = cached
            updateNowPlaying()
            return
        }

        // Xattr fallback for downloaded-only videos. `DownloadsStore.thumbnail(forVideoID:)`
        // is synchronous (the entries snapshot lives in memory) so we can decode + assign
        // inline rather than through a Task / background actor.
        let videoID = video.id
        if let data = DownloadsStore.shared.thumbnail(forVideoID: videoID),
           let image = UIImage(data: data) {
            currentArtwork = image
            updateNowPlaying()
        }

        // Async network/disk fetch as last resort.
        guard let url = video.thumbnailURL else { return }
        KingfisherManager.shared.retrieveImage(with: url) { [weak self, videoID = video.id] result in
            guard case .success(let value) = result else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Drop the result if the user switched videos while the fetch was inflight.
                guard self.currentVideo?.id == videoID else { return }
                self.currentArtwork = value.image
                self.updateNowPlaying()
            }
        }
    }
}

private nonisolated struct MusicQueue {
    private var tracks: [MusicSearchTrack] = []
    // Source indices distinguish multiple occurrences of the same song.
    private var order: [Int] = []
    private var position = 0
    private(set) var isShuffled = false
    var repeats = false

    var count: Int { order.count }
    var current: MusicSearchTrack? { order.indices.contains(position) ? tracks[order[position]] : nil }
    var repeatsOneTrack: Bool { repeats && count == 1 }

    var nextIndex: Int? {
        if position + 1 < count { return position + 1 }
        return repeats && count > 1 ? 0 : nil
    }

    var previousIndex: Int? {
        if position > 0 { return position - 1 }
        return repeats && count > 1 ? count - 1 : nil
    }

    mutating func replace(with tracks: [MusicSearchTrack], startingAt index: Int) {
        self.tracks = tracks
        order = Array(tracks.indices)
        position = index
        if isShuffled { reorderUpcomingTracks() }
    }

    mutating func removeAll() {
        tracks.removeAll()
        order.removeAll()
        position = 0
    }

    mutating func select(at index: Int) -> MusicSearchTrack? {
        guard order.indices.contains(index) else { return nil }
        position = index
        return tracks[order[index]]
    }

    mutating func toggleShuffle() {
        isShuffled.toggle()
        reorderUpcomingTracks()
    }

    private mutating func reorderUpcomingTracks() {
        guard position + 1 < count else { return }
        let upcoming = (position + 1)..<count
        let reordered = isShuffled ? order[upcoming].shuffled() : order[upcoming].sorted()
        order.replaceSubrange(upcoming, with: reordered)
    }
}
