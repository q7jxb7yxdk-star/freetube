import AVFoundation
import OSLog
import UIKit
import VLCKit

private nonisolated final class VLCStartupLogger: NSObject, VLCLogging, @unchecked Sendable {
    var level: VLCLogLevel
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var suppressed = 0
    private var active = true
    private var specificNetworkFailure = false
    private let startedAt = ContinuousClock.now
    private let label: String
    private let logger = Logger(subsystem: "com.leshko.freetube", category: "VLCStartup")

    init(label: String, level: VLCLogLevel) {
        self.label = label
        self.level = level
    }

    func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?) {
        lock.lock()
        let isActive = active
        lock.unlock()
        guard isActive else { return }

        let value = message.lowercased()
        let module = context?.module.lowercased()
        let knownModules: Set<String> = ["avcodec", "videotoolbox", "vpx", "dav1d", "faad", "mp4", "mkv", "http", "access", "adaptive", "hls", "http2", "tls", "gnutls"]
        let reportedModule = module.flatMap { knownModules.contains($0) ? $0 : nil } ?? "other"
        let category: String
        if context?.objectType == "decoder" || value.contains("decoder") || value.contains("decode") || value.contains("codec") {
            category = "decoder"
        } else if context?.objectType == "demux" || value.contains("demux") {
            category = "demux"
        } else if context?.objectType == "access" || ["http", "http2", "tls", "gnutls"].contains(reportedModule)
            || value.contains("http") || value.contains("connection") || value.contains("access") {
            category = "network"
        } else if reportedModule == "hls" || reportedModule == "adaptive" {
            category = "hls"
        } else if value.contains("audio") {
            category = "audio"
        } else if value.contains("video") {
            category = "video"
        } else {
            category = "other"
        }
        let detail: String
        if value.contains("403 forbidden") || value.contains("error 403") || value.contains("status 403") { detail = "http_403" }
        else if value.contains("404 not found") || value.contains("error 404") || value.contains("status 404") { detail = "http_404" }
        else if value.contains("429 too many") || value.contains("status 429") { detail = "http_429" }
        else if value.contains("503 service unavailable") || value.contains("status 503") { detail = "http_503" }
        else if value.contains("timed out") || value.contains("timeout") { detail = "timeout" }
        else if value.contains("resolve host") || value.contains("dns") || value.contains("name resolution") { detail = "dns" }
        else if value.contains("certificate") { detail = "certificate" }
        else if value.contains("tls") || value.contains("ssl") { detail = "tls" }
        else if value.contains("retry") || value.contains("reconnect") { detail = "retry" }
        else if value.contains("initialization segment") || value.contains("initialisation segment") { detail = "initialization_segment" }
        else if value.contains("segment") { detail = "segment" }
        else if value.contains("playlist") || value.contains("manifest") { detail = "playlist" }
        else if value.contains("connect") { detail = "connection" }
        else if value.contains("unsupported") { detail = "unsupported" }
        else if value.contains("no suitable") { detail = "no_suitable_module" }
        else if value.contains("failed") || value.contains("failure") { detail = "failure" }
        else { detail = "unspecified" }
        // Debug traffic is only retained when it describes an identifiable phase.
        guard logLevel != .debug || detail != "unspecified" else { return }
        let role: String
        if value.contains("audio track") || value.contains("audio stream") { role = "audio" }
        else if value.contains("video track") || value.contains("video stream") { role = "video" }
        else { role = "unknown" }
        let key = "\(category)|\(reportedModule)|\(detail)|\(role)|\(logLevel.rawValue)"
        lock.lock()
        guard active else { lock.unlock(); return }
        if detail.hasPrefix("http_") || (logLevel == .error || logLevel == .warning)
            && (category == "network" || category == "hls") && ["timeout", "dns", "tls", "certificate"].contains(detail) {
            specificNetworkFailure = true
        }
        if let count = counts[key] {
            counts[key] = count + 1
            lock.unlock()
            return
        }
        guard counts.count < 40 else { suppressed += 1; lock.unlock(); return }
        counts[key] = 1
        let elapsed = String(describing: startedAt.duration(to: .now))
        lock.unlock()
        // VLC messages can contain signed URLs and headers. Only log fixed categories.
        logger.notice("VLCKit event attempt=\(self.label, privacy: .public) elapsed=\(elapsed, privacy: .public) category=\(category, privacy: .public) module=\(reportedModule, privacy: .public) detail=\(detail, privacy: .public) role=\(role, privacy: .public) level=\(logLevel.rawValue, privacy: .public)")
    }

    func finish() -> Bool {
        lock.lock()
        active = false
        let repeated = counts.filter { $0.value > 1 }.sorted { $0.key < $1.key }
        let overflow = suppressed
        let networkFailure = specificNetworkFailure
        lock.unlock()
        for (event, count) in repeated {
            logger.notice("VLCKit event summary attempt=\(self.label, privacy: .public) event=\(event, privacy: .public) count=\(count, privacy: .public)")
        }
        if overflow > 0 {
            logger.notice("VLCKit event summary attempt=\(self.label, privacy: .public) suppressed=\(overflow, privacy: .public)")
        }
        return networkFailure
    }
}

@MainActor
final class VLCKitPlayback: NSObject, VLCMediaPlayerDelegate {
    enum Event {
        case update
        case tracksChanged
        case ended
        case failed
    }

    enum ForegroundPreparation {
        case videoOnly
        case withAudio
    }

    private enum State {
        case idle
        case preparing
        case ready
        case finishing
        case active
        case stopped
    }

    private enum ForegroundAudioSelection {
        case deferred
        case enabled(preferredTrackID: String?)
    }

    var drawable: UIView { videoDrawable }
    var onPictureInPicturePlay: (() -> Void)?
    var onPictureInPicturePause: (() -> Void)?
    var onPictureInPictureSeek: ((TimeInterval, @escaping () -> Void) -> Void)?
    var onPictureInPictureEnded: (() -> Void)?
    var onEvent: ((Event) -> Void)?
    private(set) var elapsed: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var isPlaying = false
    private(set) var videoSize = CGSize.zero
    private(set) var startupFailureReason: String?
    private(set) var startupHasSpecificNetworkFailure = false

    var displayedVideoFrames: UInt64 { player.media?.statistics.displayedPictures ?? 0 }
    var playbackPosition: TimeInterval { nativeElapsed ?? elapsed }
    var isPictureInPictureActive: Bool { (drawable as? PictureInPictureView)?.isPictureInPictureActive == true }

    var selectedCodecs: (video: String?, audio: String?) {
        (selectedCodec(in: player.videoTracks), selectedCodec(in: player.audioTracks))
    }

    private func selectedCodec(in tracks: [VLCMediaPlayer.Track]) -> String? {
        guard let track = tracks.first(where: \.isSelected) else { return nil }
        let name = track.codecName()
        return name.isEmpty ? VLCMedia.codecName(forFourCC: track.codec, trackType: track.type) : name
    }

    private let player: VLCMediaPlayer
    private let videoDrawable: DrawableView
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "VLCKitPlayback")
    private let expectsVideo: Bool
    private let requiresExternalAudio: Bool
    private let startupDiagnosticLabel: String?
    private var startupLogger: VLCStartupLogger?
    private var startupStartedAt: ContinuousClock.Instant?
    private var startupMilestones: Set<String> = []
    private var nextStartupSampleAt: ContinuousClock.Instant?
    private var startupBufferingProgress: Float?
    private var startupSawOpening = false
    private let temporaryPlaylistURL: URL?
    private var state = State.idle
    private var startupStage = "waiting for the video surface"
    private var bufferingFinished = false
    private var needsAudioRestore: Bool
    private var isHoldingForegroundPause = false
    private var foregroundAudioSelection: ForegroundAudioSelection?
    private var isAwaitingForegroundPromotion: Bool

    convenience init(
        url: URL, audioURL: URL? = nil, bufferedResume: Bool = false,
        foregroundPreparation: ForegroundPreparation? = nil, allowsPictureInPicture: Bool = false,
        startupDiagnosticLabel: String? = nil
    ) throws {
        guard let media = VLCMedia(url: url) else { throw URLError(.unsupportedURL) }
        if let audioURL {
            let audio = VLCMediaSlave(url: audioURL, type: .audio, priority: 4)
            let attached = media.addSlave(audio)
            if LogFileWriter.shared.isEnabled {
                let log = AppLog(subsystem: "com.leshko.freetube", category: "VLCKitPlayback")
                log.info("External audio attachment attempt=\(startupDiagnosticLabel ?? "unknown", privacy: .public) added=\(attached, privacy: .public)")
            }
            guard attached else { throw URLError(.cannotOpenFile) }
        }
        if bufferedResume, !url.isFileURL { media.addOption(":network-caching=2000") }
        self.init(
            media: media, expectsVideo: audioURL != nil, requiresExternalAudio: audioURL != nil,
            startupDiagnosticLabel: startupDiagnosticLabel,
            bufferedResume: bufferedResume, foregroundPreparation: foregroundPreparation,
            allowsPictureInPicture: allowsPictureInPicture
        )
    }

    convenience init(
        playlistData: Data, bufferedResume: Bool = false, foregroundPreparation: ForegroundPreparation? = nil,
        allowsPictureInPicture: Bool = false, startupDiagnosticLabel: String? = nil
    ) throws {
        let playlistURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FreeTube-\(UUID().uuidString).m3u8")
        try playlistData.write(to: playlistURL, options: [.atomic, .completeFileProtection])
        guard let media = VLCMedia(url: playlistURL) else {
            try? FileManager.default.removeItem(at: playlistURL)
            throw URLError(.cannotOpenFile)
        }
        let variantPrefix = "#EXT-X-STREAM-INF:"
        let variants = String(decoding: playlistData, as: UTF8.self).split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix(variantPrefix) }
        // A generated master can describe video before the live track list is populated.
        let expectsVideo = !variants.isEmpty && variants.allSatisfy {
            $0.dropFirst(variantPrefix.count).contains(#/(?:^|,)RESOLUTION=[1-9][0-9]*x[1-9][0-9]*(?:,|$)/#)
        }
        self.init(
            media: media, temporaryPlaylistURL: playlistURL, expectsVideo: expectsVideo,
            startupDiagnosticLabel: startupDiagnosticLabel,
            bufferedResume: bufferedResume, foregroundPreparation: foregroundPreparation,
            allowsPictureInPicture: allowsPictureInPicture
        )
    }

    private init(
        media: VLCMedia, temporaryPlaylistURL: URL? = nil, expectsVideo: Bool = false,
        requiresExternalAudio: Bool = false, startupDiagnosticLabel: String? = nil,
        bufferedResume: Bool, foregroundPreparation: ForegroundPreparation?, allowsPictureInPicture: Bool
    ) {
        self.temporaryPlaylistURL = temporaryPlaylistURL
        self.expectsVideo = expectsVideo
        self.requiresExternalAudio = requiresExternalAudio
        self.startupDiagnosticLabel = startupDiagnosticLabel
        videoDrawable = allowsPictureInPicture ? PictureInPictureView() : DrawableView()
        needsAudioRestore = bufferedResume
        isAwaitingForegroundPromotion = foregroundPreparation != nil
        if case .videoOnly = foregroundPreparation {
            // An explicit unmatched ID prevents VLC from selecting a default audio track during preparation.
            media.addOption(":audio-track-id=freetube-foreground-preparation")
            foregroundAudioSelection = .deferred
        }
        // The iOS output can reset mute when it starts. Set its initial software gain instead.
        var options = ["--quiet"]
        if (requiresExternalAudio || startupDiagnosticLabel != nil), LogFileWriter.shared.isEnabled {
            options = [temporaryPlaylistURL == nil ? "--verbose=1" : "--verbose=2"]
        }
        if bufferedResume { options.append(contentsOf: ["--audiounit_ios-gain=0", "--no-volume-save"]) }
        player = VLCMediaPlayer(options: options)
        super.init()

        (drawable as? PictureInPictureView)?.playback = self
        player.drawable = drawable
        player.timeChangeUpdateInterval = 0.25
        player.media = media
        player.delegate = self
    }

    deinit {
        if let temporaryPlaylistURL { try? FileManager.default.removeItem(at: temporaryPlaylistURL) }
    }

    func start(at seconds: TimeInterval, autoplay: Bool, rate: Float) async -> Bool {
        guard seconds.isFinite, await prepare() else { return false }
        return await finish(at: seconds, autoplay: autoplay, rate: rate)
    }

    func prepare(timeout: Duration = .seconds(12)) async -> Bool {
        guard state == .idle else { return false }
        state = .preparing
        defer {
            if state == .preparing { failStartup() }
        }
        if (requiresExternalAudio || startupDiagnosticLabel != nil), LogFileWriter.shared.isEnabled {
            let logger = VLCStartupLogger(
                label: startupDiagnosticLabel ?? "unknown", level: temporaryPlaylistURL == nil ? .warning : .debug
            )
            startupLogger = logger
            player.libraryInstance.loggers = [logger]
            startupStartedAt = .now
            logStartupSnapshot(outcome: "preparing")
        }
        defer {
            if let startupLogger {
                // Keep the closed logger attached so libVLC can't fall back to raw logging.
                startupHasSpecificNetworkFailure = startupLogger.finish()
                self.startupLogger = nil
            }
        }
        let deadline = ContinuousClock.now + timeout
        // The iOS video output creates its framebuffer from the drawable's initial layout.
        guard await wait(in: .preparing, until: deadline, for: {
            self.hasReadyVideoViewport
        }), state == .preparing, !Task.isCancelled else { return false }
        startupStage = "preparing muted audio"
        guard let audio = player.audio else { return false }
        // Let the decoder prime normally with the previous video surface still visible.
        audio.isMuted = true
        startupStage = requiresExternalAudio ? "waiting for video and external audio tracks" : "waiting for playback tracks"
        logVideoViewport(at: "start")
        player.play()
        guard await wait(in: .preparing, until: deadline, for: {
            self.isReadyToPlay
        }), state == .preparing, !Task.isCancelled, player.state == .playing else { return false }
        startupStage = "waiting for playback handoff"
        state = .ready
        logStartupSnapshot(outcome: "ready")
        return true
    }

    func finish(at seconds: TimeInterval, autoplay: Bool, rate: Float, requireBufferedVideo: Bool = false) async -> Bool {
        guard state == .ready else { return false }
        state = .finishing
        defer {
            if state == .finishing { failStartup() }
        }
        guard seconds.isFinite, !Task.isCancelled, !hasStartupPlaybackStopped, let audio = player.audio else {
            return false
        }
        let seekStartedAt = ContinuousClock.now
        let seekDeadline = seekStartedAt + .seconds(requireBufferedVideo ? 8 : 4)
        startupStage = "seeking to the previous position"
        let target = clampedTime(seconds)
        var framesBeforeSeek = requireBufferedVideo ? displayedVideoFrames : 0
        let needsSeek = abs((nativeElapsed ?? 0) - target) > 0.5 && (target > 0 || player.isSeekable)
        if needsSeek {
            var seekConfirmed = false
            defer {
                let seekTime = String(describing: seekStartedAt.duration(to: .now))
                log.info("""
                    VLCKit startup seek: attempt=\(self.startupDiagnosticLabel ?? "untracked", privacy: .public) \
                    target=\(target, privacy: .public)s actual=\(self.nativeElapsed ?? -1, privacy: .public)s \
                    elapsed=\(seekTime, privacy: .public) confirmed=\(seekConfirmed, privacy: .public)
                    """)
            }
            guard await wait(in: .finishing, until: seekDeadline, for: { self.player.isSeekable }),
                  let time = nativeTime(for: target) else { return false }
            if requireBufferedVideo {
                framesBeforeSeek = displayedVideoFrames
                bufferingFinished = false
            }
            player.time = time
            guard await wait(in: .finishing, until: seekDeadline, for: {
                guard let time = self.nativeElapsed else { return false }
                return abs(time - target) <= 0.5
            }), state == .finishing, !Task.isCancelled, !hasStartupPlaybackStopped else { return false }
            seekConfirmed = true
        }

        if requireBufferedVideo {
            startupStage = "waiting for buffering and a video frame"
            guard await wait(in: .finishing, until: seekDeadline, for: {
                self.bufferingFinished && self.displayedVideoFrames > framesBeforeSeek && self.isAtResumePosition(target)
            }) else { return false }
        }

        guard state == .finishing, !Task.isCancelled, !hasStartupPlaybackStopped else { return false }
        if rate.isFinite, rate > 0 { player.rate = rate }
        let expectedState: VLCMediaPlayerState = autoplay ? .playing : .paused
        // VLCKit applies play and pause asynchronously. Give the state change its own
        // allowance after seeking and buffering have completed.
        let handoffStartedAt = ContinuousClock.now
        if autoplay {
            startupStage = "restoring the playing state"
            if player.state == .paused { player.play() }
        } else {
            startupStage = "restoring the paused state"
            player.pause()
        }
        let stateConfirmed = await wait(in: .finishing, until: handoffStartedAt + .seconds(2)) {
            self.player.state == expectedState
        }
        let handoffTime = String(describing: handoffStartedAt.duration(to: .now))
        let expected = autoplay ? "playing" : "paused"
        let size = player.videoSize
        log.info("""
            VLCKit startup handoff: attempt=\(self.startupDiagnosticLabel ?? "untracked", privacy: .public) \
            expected=\(expected, privacy: .public) state=\(self.player.state.rawValue, privacy: .public) \
            size=\(size.width, privacy: .public)x\(size.height, privacy: .public) elapsed=\(handoffTime, privacy: .public) \
            confirmed=\(stateConfirmed, privacy: .public)
            """)
        guard stateConfirmed else { return false }
        if requireBufferedVideo {
            startupStage = "verifying the buffered resume position"
            guard isAtResumePosition(target) else {
                log.notice("VLCKit rejected buffered position \(self.nativeElapsed ?? -1, privacy: .public)s; expected \(target, privacy: .public)s")
                return false
            }
        }
        if isForegroundAudioDeferred, player.audioTracks.contains(where: \.isSelected) {
            startupStage = "verifying audio is disabled during foreground preparation"
            return false
        }
        if requiresExternalAudio, !isForegroundAudioDeferred, !player.audioTracks.contains(where: \.isSelected) {
            startupStage = "verifying the external audio track after seeking"
            return false
        }
        if decodedVideoSize != nil {
            startupStage = "waiting for the video viewport to settle"
            guard await wait(in: .finishing, until: .now + .seconds(2), for: { self.hasReadyVideoViewport }) else {
                logVideoViewport(at: "handoff timeout")
                return false
            }
            videoDrawable.synchronizeVideoOutput()
            logVideoViewport(at: "handoff")
        }
        sample()
        guard state == .finishing, !Task.isCancelled, player.state == expectedState else { return false }
        state = .active
        if autoplay, !isAwaitingForegroundPromotion {
            restorePlaybackAudio(audio)
        } else if !needsAudioRestore {
            audio.isMuted = false
        }
        return true
    }

    func play() {
        guard state == .active, !isAwaitingForegroundPromotion else { return }
        restorePlaybackAudioIfNeeded()
        player.play()
    }

    func verifyForegroundPlayback(at position: TimeInterval, preferredAudioTrackID: String?) async -> Bool {
        guard isAwaitingForegroundPromotion, isPaused(at: position), !Task.isCancelled else { return false }
        let deadline = ContinuousClock.now + .seconds(2)
        if isForegroundAudioDeferred {
            enableForegroundAudio(preferredTrackID: preferredAudioTrackID)
        } else if let preferredAudioTrackID,
                  !player.audioTracks.contains(where: { $0.isSelected && $0.trackId == preferredAudioTrackID }) {
            selectTrack(preferredAudioTrackID, for: .audio)
        }
        if requiresExternalAudio || preferredAudioTrackID != nil || !player.audioTracks.isEmpty {
            guard await wait(in: .active, until: deadline, for: {
                let tracks = self.player.audioTracks
                if let preferred = tracks.first(where: { $0.trackId == preferredAudioTrackID }) {
                    return preferred.isSelected
                }
                return tracks.contains(where: \.isSelected)
            }) else { return false }
        }
        let frames = displayedVideoFrames
        player.play()
        guard await wait(in: .active, until: deadline, for: {
            self.player.state == .playing && self.displayedVideoFrames > frames
                && self.decodedVideoSize != nil && self.isAtResumePosition(position)
                && self.hasReadyVideoViewport
        }), !Task.isCancelled else { return false }
        videoDrawable.synchronizeVideoOutput()
        logVideoViewport(at: "foreground handoff")
        return true
    }

    func releaseForegroundAudio() {
        isAwaitingForegroundPromotion = false
    }

    private var isForegroundAudioDeferred: Bool {
        if case .deferred = foregroundAudioSelection { return true }
        return false
    }

    private func enableForegroundAudio(preferredTrackID: String?) {
        guard state == .active, isForegroundAudioDeferred else { return }
        foregroundAudioSelection = .enabled(preferredTrackID: preferredTrackID)
        selectForegroundAudioIfNeeded()
    }

    private func selectForegroundAudioIfNeeded() {
        guard case let .enabled(preferredTrackID) = foregroundAudioSelection else { return }
        let tracks = player.audioTracks
        guard !tracks.contains(where: \.isSelected) else { return }
        let track = tracks.first { $0.trackId == preferredTrackID } ?? tracks.first
        track?.isSelectedExclusively = true
    }

    private func restorePlaybackAudioIfNeeded() {
        guard !isAwaitingForegroundPromotion, !isForegroundAudioDeferred, needsAudioRestore || isHoldingForegroundPause,
              let audio = player.audio else { return }
        if case .enabled = foregroundAudioSelection,
           !player.audioTracks.contains(where: \.isSelected) { return }
        restorePlaybackAudio(audio)
    }

    private func restorePlaybackAudio(_ audio: VLCAudio) {
        if needsAudioRestore {
            audio.volume = 100
            // An audio track may only create its output after playback has started.
            needsAudioRestore = audio.volume <= 0
        }
        isHoldingForegroundPause = false
        audio.isMuted = false
    }

    func pause() {
        guard state == .active else { return }
        player.pause()
    }

    func holdPausedForForegroundResume() {
        guard state == .active else { return }
        isHoldingForegroundPause = true
        player.audio?.isMuted = true
        player.pause()
    }

    func isPaused(at position: TimeInterval) -> Bool {
        state == .active && player.state == .paused && isAtResumePosition(position)
    }

    func setPlaybackSpeed(_ speed: Float) {
        guard state == .active else { return }
        player.rate = speed
    }

    func tracks(for kind: PlaybackTrackKind) -> [PlaybackTrack] {
        nativeTracks(for: kind).map {
            PlaybackTrack(id: $0.trackId, title: $0.trackName, isSelected: $0.isSelected)
        }
    }

    func selectTrack(_ id: String?, for kind: PlaybackTrackKind) {
        guard state == .active else { return }
        switch kind {
        case .audio:
            guard let id, let track = player.audioTracks.first(where: { $0.trackId == id }) else { return }
            if case .enabled = foregroundAudioSelection {
                foregroundAudioSelection = .enabled(preferredTrackID: id)
            }
            track.isSelectedExclusively = true
        case .subtitle:
            guard let id else {
                log.info("VLC subtitle off requested")
                player.deselectAllTextTracks()
                return
            }
            let tracks = player.textTracks
            guard let track = tracks.first(where: { $0.trackId == id }) else {
                log.notice("VLC subtitle selection requested for an unavailable track (available=\(tracks.count, privacy: .public))")
                return
            }
            log.info("VLC subtitle selection requested (alreadySelected=\(track.isSelected, privacy: .public))")
            player.selectTextTracks([track])
        }
    }

    private func nativeTracks(for kind: PlaybackTrackKind) -> [VLCMediaPlayer.Track] {
        switch kind {
        case .audio: player.audioTracks
        case .subtitle: player.textTracks
        }
    }

    func seek(to seconds: TimeInterval) async -> TimeInterval? {
        guard state == .active, !Task.isCancelled, seconds.isFinite, player.isSeekable else { return nil }
        let target = clampedTime(seconds)
        let previous = nativeElapsed
        if let previous, abs(previous - target) <= 0.001 { return previous }

        // Setting the native clock leaves the current play/pause state in place.
        var landedPosition: TimeInterval?
        let requestedJump: Bool
        if let previous,
           let currentMilliseconds = Int32(exactly: (previous * 1000).rounded()),
           let targetMilliseconds = Int32(exactly: (target * 1000).rounded()) {
            requestedJump = player.jump(withOffset: targetMilliseconds - currentMilliseconds) { [weak self] in
                Task { @MainActor in landedPosition = self?.nativeElapsed }
            }
        } else {
            requestedJump = false
        }
        if !requestedJump {
            guard let time = nativeTime(for: target) else { return nil }
            player.time = time
        }

        let tolerance = min(0.5, max(0.001, abs((previous ?? 0) - target) / 2))
        let deadline = ContinuousClock.now + .seconds(4)
        guard await wait(in: .active, until: deadline, for: {
            if landedPosition != nil { return true }
            guard let position = self.nativeElapsed else { return false }
            return abs(position - target) <= tolerance
        }), state == .active, !Task.isCancelled else { return nil }

        publishUpdate()
        return landedPosition ?? nativeElapsed
    }

    func stop() {
        guard state != .stopped else { return }
        state = .stopped
        isPlaying = false
        (drawable as? PictureInPictureView)?.detach()
        player.delegate = nil
        player.audio?.isMuted = true
        player.stop()
        if let temporaryPlaylistURL {
            try? FileManager.default.removeItem(at: temporaryPlaylistURL)
        }
    }

    nonisolated func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        let rawValue = newState.rawValue
        Task { @MainActor [weak self] in
            guard let newState = VLCMediaPlayerState(rawValue: rawValue) else { return }
            self?.handleState(newState)
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.publishUpdate() }
    }

    nonisolated func mediaPlayerBufferingChanged(_ progress: Float) {
        Task { @MainActor [weak self] in
            guard let self, self.state != .stopped, progress.isFinite else { return }
            self.bufferingFinished = progress >= 1
            if self.state == .preparing, self.startupLogger != nil {
                self.startupBufferingProgress = progress
            }
        }
    }

    nonisolated func mediaPlayerTrackAdded(_ trackID: String, with trackType: VLCMedia.TrackType) {
        publishTrackChange(audioTracksChanged: trackType == .audio)
    }

    nonisolated func mediaPlayerTrackRemoved(_ trackID: String, with trackType: VLCMedia.TrackType) {
        publishTrackChange(audioTracksChanged: trackType == .audio)
    }

    nonisolated func mediaPlayerTrackUpdated(_ trackID: String, with trackType: VLCMedia.TrackType) {
        publishTrackChange()
        Task { @MainActor [weak self] in self?.publishUpdate() }
    }

    nonisolated func mediaPlayerTrackSelected(_ type: VLCMedia.TrackType, selectedId: String, unselectedId: String) {
        publishTrackChange(audioTracksChanged: type == .audio, subtitleSelectionChanged: type == .text)
    }

    private nonisolated func publishTrackChange(audioTracksChanged: Bool = false, subtitleSelectionChanged: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self, state != .stopped else { return }
            if audioTracksChanged, isForegroundAudioDeferred, player.audioTracks.contains(where: \.isSelected) {
                player.audio?.isMuted = true
                player.deselectAllAudioTracks()
            }
            guard state == .active else { return }
            if audioTracksChanged {
                selectForegroundAudioIfNeeded()
                if player.state == .playing, !isHoldingForegroundPause { restorePlaybackAudioIfNeeded() }
            }
            if subtitleSelectionChanged {
                let selectedCount = player.textTracks.count(where: \.isSelected)
                log.info("VLC reported a subtitle selection change (selected=\(selectedCount, privacy: .public))")
            }
            onEvent?(.tracksChanged)
        }
    }

    nonisolated func mediaPlayerLengthChanged(_ length: Int64) {
        guard length > 0 else { return }
        Task { @MainActor [weak self] in
            guard let self, state != .idle && state != .stopped else { return }
            duration = TimeInterval(length) / 1000
            publishUpdate()
        }
    }

    private var hasDrawable: Bool {
        drawable.window != nil && drawable.bounds.width > 0 && drawable.bounds.height > 0
    }

    private var hasReadyVideoViewport: Bool {
        (drawable.superview as? VLCKitSurface.Container)?.isReadyForPlayback(drawable) == true
    }

    private func logVideoViewport(at stage: String) {
        guard LogFileWriter.shared.isEnabled else { return }
        let viewport = drawable.superview?.bounds.size ?? .zero
        let drawableSize = drawable.bounds.size
        let output = videoDrawable.sampleBufferDisplayLayer?.bounds.size ?? drawable.subviews.first?.bounds.size
        let outputSize = output.map { "\($0.width)x\($0.height)" } ?? "pending"
        log.info("""
            VLCKit video viewport: stage=\(stage, privacy: .public) \
            attempt=\(self.startupDiagnosticLabel ?? "untracked", privacy: .public) \
            viewport=\(viewport.width, privacy: .public)x\(viewport.height, privacy: .public) \
            drawable=\(drawableSize.width, privacy: .public)x\(drawableSize.height, privacy: .public) \
            output=\(outputSize, privacy: .public)
            """)
    }

    private var decodedVideoSize: CGSize? {
        guard player.hasVideoOut else { return nil }
        let size = player.videoSize
        return size.width > 0 && size.height > 0 ? size : nil
    }

    private var isReadyToPlay: Bool {
        guard player.state == .playing, player.isPlaying, nativeElapsed != nil else { return false }
        if requiresExternalAudio {
            let tracks = player.audioTracks
            guard isForegroundAudioDeferred ? !tracks.isEmpty : tracks.contains(where: \.isSelected) else { return false }
        }
        if hasDrawable, decodedVideoSize != nil { return true }

        // Track selection can lag the initial playing state, especially with separate HLS audio.
        guard bufferingFinished, !expectsVideo, player.videoTracks.isEmpty,
              player.media?.tracksInformation.contains(where: { $0.type == .video }) != true else { return false }
        return player.audioTracks.contains(where: \.isSelected)
    }

    private var nativeElapsed: TimeInterval? {
        guard let milliseconds = player.time.value?.doubleValue, milliseconds >= 0 else { return nil }
        return milliseconds / 1000
    }

    private func isAtResumePosition(_ position: TimeInterval) -> Bool {
        guard let time = nativeElapsed else { return false }
        return abs(time - position) <= 0.5
    }

    var currentDuration: TimeInterval {
        let seconds = (player.media?.length.value?.doubleValue ?? 0) / 1000
        return seconds.isFinite && seconds > 0 ? seconds : duration
    }

    private func clampedTime(_ seconds: TimeInterval) -> TimeInterval {
        let length = currentDuration
        return max(0, length > 0 ? min(seconds, length) : seconds)
    }

    private func nativeTime(for seconds: TimeInterval) -> VLCTime? {
        // VLCKit converts millisecond values to native microseconds internally.
        guard let milliseconds = Int64(exactly: (seconds * 1000).rounded()),
              milliseconds <= Int64.max / 1000 else { return nil }
        return VLCTime(number: NSNumber(value: milliseconds))
    }

    private func sample() {
        if let time = nativeElapsed { elapsed = time }
        duration = currentDuration
        videoSize = decodedVideoSize ?? .zero
        isPlaying = player.isPlaying
    }

    func publishUpdate() {
        guard state == .active, player.state == .playing || player.state == .paused else { return }
        if player.state == .playing, needsAudioRestore, !isHoldingForegroundPause { restorePlaybackAudioIfNeeded() }
        sample()
        refreshPictureInPictureState()
        onEvent?(.update)
    }

    func refreshPictureInPictureState() {
        (drawable as? PictureInPictureView)?.refreshPlaybackState()
    }

    private class DrawableView: UIView {
        override func didAddSubview(_ subview: UIView) {
            super.didAddSubview(subview)
            // VLC can attach its window after the drawable has already changed size.
            // Fit the window to the drawable and leave video placement to VLC.
            subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            subview.frame = bounds
        }

        func synchronizeVideoOutput() {
            for output in subviews {
                if output.frame != bounds { output.frame = bounds }
                output.setNeedsLayout()
                output.layoutIfNeeded()
            }
        }

        var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer? {
            // VLCKit wraps its sample buffer view in a window view inside the drawable.
            firstSampleBufferDisplayLayer(in: layer)
        }

        private func firstSampleBufferDisplayLayer(in layer: CALayer) -> AVSampleBufferDisplayLayer? {
            if let displayLayer = layer as? AVSampleBufferDisplayLayer { return displayLayer }
            for child in layer.sublayers ?? [] {
                if let displayLayer = firstSampleBufferDisplayLayer(in: child) { return displayLayer }
            }
            return nil
        }
    }

    // VLCKit prepares the drawable on the main queue and calls its media controls from AVKit.
    private final class PictureInPictureView: DrawableView, @preconcurrency VLCPictureInPictureDrawable,
        @preconcurrency VLCPictureInPictureMediaControlling {
        weak var playback: VLCKitPlayback?
        private weak var controller: VLCPictureInPictureWindowControlling?
        private(set) var isPictureInPictureActive = false
        private var diagnosticTask: Task<Void, Never>?
        private var lastDecodeFailure: String?
        private var lastPlaying = false
        private var lastSeekable = false
        private var lastDuration: Int64 = 0

        func mediaController() -> VLCPictureInPictureMediaControlling { self }

        func pictureInPictureReady() -> ((VLCPictureInPictureWindowControlling?) -> Void)? {
            { [weak self] controller in
                guard let self, let playback = self.playback, playback.state != .stopped else { return }
                self.controller?.stateChangeEventHandler = nil
                self.diagnosticTask?.cancel()
                self.diagnosticTask = nil
                self.stopObservingDecodeFailures()
                self.controller = controller
                if controller != nil, let displayLayer = self.sampleBufferDisplayLayer {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(self.displayLayerFailedToDecode(_:)),
                        name: .AVSampleBufferDisplayLayerFailedToDecode, object: displayLayer
                    )
                }
                controller?.stateChangeEventHandler = { [weak self] isStarted in
                    self?.pictureInPictureDidChange(isStarted: isStarted)
                }
                controller?.invalidatePlaybackState()
            }
        }

        @objc func canStartPictureInPictureAutomaticallyFromInline() -> Bool { true }

        func play() {
            guard let playback, playback.state == .active else { return }
            playback.onPictureInPicturePlay?()
        }

        func pause() {
            guard let playback, playback.state == .active else { return }
            playback.onPictureInPicturePause?()
        }

        func seek(by offset: Int64, completion: @escaping () -> Void) {
            guard let playback, playback.state == .active, let seek = playback.onPictureInPictureSeek else {
                completion()
                return
            }
            seek(playback.playbackPosition + TimeInterval(offset) / 1000, completion)
        }

        func mediaLength() -> Int64 { Int64(exactly: ((playback?.currentDuration ?? 0) * 1000).rounded()) ?? 0 }
        func mediaTime() -> Int64 { Int64(exactly: ((playback?.playbackPosition ?? 0) * 1000).rounded()) ?? 0 }
        func isMediaSeekable() -> Bool { playback?.player.isSeekable == true }

        func isMediaPlaying() -> Bool {
            // A preparing player may decode frames, but only the active player can enter PiP.
            guard let playback, playback.state == .active, playback.onPictureInPicturePlay != nil,
                  playback.displayedVideoFrames > 0 else { return false }
            return playback.player.isPlaying
        }

        func refreshPlaybackState() {
            guard let controller else { return }
            let playing = isMediaPlaying()
            let seekable = isMediaSeekable()
            let duration = mediaLength()
            guard playing != lastPlaying || seekable != lastSeekable || duration != lastDuration else { return }
            lastPlaying = playing
            lastSeekable = seekable
            lastDuration = duration
            controller.invalidatePlaybackState()
        }

        func detach() {
            diagnosticTask?.cancel()
            diagnosticTask = nil
            stopObservingDecodeFailures()
            controller?.stateChangeEventHandler = nil
            if isPictureInPictureActive { controller?.stopPictureInPicture() }
            isPictureInPictureActive = false
            controller = nil
        }

        private func stopObservingDecodeFailures() {
            NotificationCenter.default.removeObserver(self, name: .AVSampleBufferDisplayLayerFailedToDecode, object: nil)
            lastDecodeFailure = nil
        }

        @objc private nonisolated func displayLayerFailedToDecode(_ notification: Notification) {
            guard let layer = notification.object as? AVSampleBufferDisplayLayer else { return }
            let layerID = ObjectIdentifier(layer)
            let error = notification.userInfo?[AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey] as? NSError
            let failure = error.map { "\($0.domain):\($0.code)" } ?? "unspecified"
            Task { @MainActor [weak self] in
                guard let self, self.controller != nil, let currentLayer = self.sampleBufferDisplayLayer,
                      ObjectIdentifier(currentLayer) == layerID else { return }
                self.lastDecodeFailure = failure
            }
        }

        private func pictureInPictureDidChange(isStarted: Bool) {
            isPictureInPictureActive = isStarted
            diagnosticTask?.cancel()
            diagnosticTask = nil
            guard isStarted else {
                playback?.onPictureInPictureEnded?()
                return
            }
            let startedAt = ContinuousClock.now
            logVideoOutput(sample: "started", since: startedAt)
            diagnosticTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                self.logVideoOutput(sample: "follow-up", since: startedAt)
                self.diagnosticTask = nil
            }
        }

        private func logVideoOutput(sample: String, since startedAt: ContinuousClock.Instant) {
            guard let playback, playback.state == .active, let media = playback.player.media else { return }
            let stats = media.statistics
            let hasDisplayLayer = sampleBufferDisplayLayer != nil
            let decodeFailure = lastDecodeFailure ?? "noneObserved"
            lastDecodeFailure = nil
            let sampleAge = String(describing: ContinuousClock.now - startedAt)
            let appState = UIApplication.shared.applicationState.rawValue
            let position = playback.nativeElapsed ?? -1
            playback.log.notice("""
                PiP video \(sample, privacy: .public) after \(sampleAge, privacy: .public): \
                appState=\(appState, privacy: .public) position=\(position, privacy: .public)s \
                decoded=\(stats.decodedVideo, privacy: .public) displayed=\(stats.displayedPictures, privacy: .public) \
                lost=\(stats.lostPictures, privacy: .public) displayLayerPresent=\(hasDisplayLayer, privacy: .public) \
                decodeFailure=\(decodeFailure, privacy: .public)
                """)
        }
    }

    private var hasStartupPlaybackStopped: Bool {
        let playbackState = player.state
        return playbackState == .stopped || playbackState == .stopping || playbackState == .error
    }

    private func failStartup() {
        let size = player.videoSize
        startupFailureReason = "\(startupStage), state=\(player.state.rawValue), size=\(size.width)x\(size.height)"
        logStartupSnapshot(outcome: "failed")
        stop()
    }

    private func logStartupSnapshot(outcome: String) {
        guard (requiresExternalAudio || startupDiagnosticLabel != nil), LogFileWriter.shared.isEnabled else { return }
        let videoTracks = player.videoTracks
        let audioTracks = player.audioTracks
        let codecs = selectedCodecs
        let statistics = player.media?.statistics
        let openingElapsed = startupStartedAt.map { String(describing: $0.duration(to: .now)) } ?? "unknown"
        log.notice("""
            VLCKit startup attempt=\(self.startupDiagnosticLabel ?? "unknown", privacy: .public) outcome=\(outcome, privacy: .public) \
            stage=\(self.startupStage, privacy: .public) state=\(self.player.state.rawValue, privacy: .public) elapsed=\(openingElapsed, privacy: .public) \
            buffering=\(self.startupBufferingProgress ?? -1, privacy: .public) \
            videoTracks=\(videoTracks.count, privacy: .public) audioTracks=\(audioTracks.count, privacy: .public) \
            videoSelected=\(videoTracks.contains(where: \.isSelected), privacy: .public) audioSelected=\(audioTracks.contains(where: \.isSelected), privacy: .public) \
            videoCodec=\(codecs.video ?? "unknown", privacy: .public) audioCodec=\(codecs.audio ?? "unknown", privacy: .public) \
            statisticsAvailable=\(statistics != nil, privacy: .public) \
            readBytes=\(statistics?.readBytes ?? 0, privacy: .public) demuxBytes=\(statistics?.demuxReadBytes ?? 0, privacy: .public) \
            decodedVideo=\(statistics?.decodedVideo ?? 0, privacy: .public) decodedAudio=\(statistics?.decodedAudio ?? 0, privacy: .public) \
            displayed=\(statistics?.displayedPictures ?? 0, privacy: .public)
            """)
    }

    private func wait(in waitingState: State, until deadline: ContinuousClock.Instant, for condition: () -> Bool) async -> Bool {
        while state == waitingState && !Task.isCancelled && ContinuousClock.now < deadline {
            if waitingState == .finishing && hasStartupPlaybackStopped { return false }
            if waitingState == .preparing, temporaryPlaylistURL != nil, startupLogger != nil {
                logStartupMilestones()
            }
            if condition() { return true }
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return false
            }
        }
        return false
    }

    private func logStartupMilestones() {
        guard let startedAt = startupStartedAt else { return }
        let now = ContinuousClock.now
        if let nextStartupSampleAt, now < nextStartupSampleAt { return }
        nextStartupSampleAt = now + .milliseconds(250)
        let stats = player.media?.statistics
        let elapsed = startedAt.duration(to: now)
        let milestones: [(String, Bool)] = [
            ("firstData", (stats?.readBytes ?? 0) > 0),
            ("firstDemux", (stats?.demuxReadBytes ?? 0) > 0),
            ("videoTrack", !player.videoTracks.isEmpty),
            ("audioTrack", !player.audioTracks.isEmpty),
            ("videoDecoded", (stats?.decodedVideo ?? 0) > 0),
            ("audioDecoded", (stats?.decodedAudio ?? 0) > 0),
            ("firstFrame", (stats?.displayedPictures ?? 0) > 0),
            ("bufferingStarted", startupBufferingProgress != nil),
            ("bufferingHalf", (startupBufferingProgress ?? -1) >= 0.5),
            ("bufferingComplete", bufferingFinished),
            ("after2s", elapsed >= .seconds(2)),
            ("after5s", elapsed >= .seconds(5)),
            ("after9s", elapsed >= .seconds(9))
        ]
        let reached = milestones.compactMap { name, reached in
            reached && startupMilestones.insert(name).inserted ? name : nil
        }
        if !reached.isEmpty { logStartupSnapshot(outcome: reached.joined(separator: "+")) }
    }

    private func handleState(_ newState: VLCMediaPlayerState) {
        if state == .preparing || state == .ready || state == .finishing {
            if state == .preparing, newState == .opening { startupSawOpening = true }
            if (requiresExternalAudio || startupDiagnosticLabel != nil), LogFileWriter.shared.isEnabled {
                log.info("VLCKit startup state attempt=\(self.startupDiagnosticLabel ?? "unknown", privacy: .public) state=\(newState.rawValue, privacy: .public)")
            }
            let hlsStoppedAfterOpening = state == .preparing && temporaryPlaylistURL != nil && startupDiagnosticLabel != nil
                && startupSawOpening && newState == .stopped && player.state == .stopped
            if newState == .error || newState == .stopping || (newState == .stopped && state != .preparing)
                || hlsStoppedAfterOpening {
                failStartup()
            }
            return
        }
        guard state == .active else { return }
        switch newState {
        case .stopped, .error:
            // This version of VLCKit reports natural EOF and unexpected stops as .stopped.
            let endTolerance = min(2, duration / 2)
            let reachedEnd = newState == .stopped && duration > 0
                && max(elapsed, nativeElapsed ?? 0) >= duration - endTolerance
            if reachedEnd { elapsed = duration }
            stop()
            onEvent?(reachedEnd ? .ended : .failed)
        case .playing, .paused:
            publishUpdate()
        default:
            break
        }
    }
}
