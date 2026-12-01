import AVFoundation
import Foundation
import ImageIO
import Network
import Observation
import OSLog
import UniformTypeIdentifiers

/// Owns explicit Music downloads and keeps their audio out of the video download cache.
@available(iOS 17.0, *)
@Observable
@MainActor
final class MusicDownloadManager {
    static let shared = MusicDownloadManager()

    enum DownloadPhase {
        case findingAudio
        case downloading
        case verifying
    }

    struct ActiveSong: Identifiable {
        let track: MusicSearchTrack
        var phase: DownloadPhase
        var progress: MusicTransferProgress?

        var id: String { track.id }
    }

    private struct PlayedHLS {
        let trackID: String
        let candidate: MusicAudioCandidate
        let duration: TimeInterval
        let expiresAt: Date
    }

    private(set) var savedSongs: [String: MusicDownloadStore.Entry] = [:]
    private(set) var activeSongs: [String: ActiveSong] = [:]
    private(set) var libraryError: ErrorState?

    @ObservationIgnored private var jobs: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var progressAttempts: [String: UUID] = [:]
    @ObservationIgnored private var recentlyPlayedHLS: PlayedHLS?
    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private var artworkQueue: Set<String> = []
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private let store = MusicDownloadStore()
    @ObservationIgnored private let preferences = UserPreferences()
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let log = AppLog(subsystem: "com.leshko.freetube", category: "MusicDownloadManager")

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied, let self else { return }
            Task { @MainActor in self.loadMissingArtwork() }
        }
        pathMonitor.start(queue: DispatchQueue(label: "MusicDownloadManager.path"))
        Task { [weak self] in self?.loadSavedSongs() }
    }

    func isDownloaded(_ trackID: String) -> Bool { savedSongs[trackID] != nil }

    func isDownloading(_ trackID: String) -> Bool { activeSongs[trackID] != nil }

    /// Keeps only the most recent confirmed Music HLS rendition in memory.
    func rememberPlayedHLS(
        _ candidate: MusicAudioCandidate, trackID: String, duration: TimeInterval, urlExpiry: Date?
    ) {
        guard candidate.kind == .hlsAudio, duration.isFinite, duration > 0 else { return }
        let maximumExpiry = Date.now.addingTimeInterval(5 * 60)
        recentlyPlayedHLS = PlayedHLS(trackID: trackID, candidate: candidate, duration: duration,
                                      expiresAt: min(urlExpiry ?? maximumExpiry, maximumExpiry))
    }

    func localFile(for trackID: String) -> URL? {
        loadSavedSongs()
        guard savedSongs[trackID] != nil else { return nil }
        guard let url = store.localFile(for: trackID) else {
            savedSongs[trackID] = nil
            return nil
        }
        return url
    }

    func loadSavedSongs() {
        guard !hasLoaded else { return }
        if jobs.isEmpty { store.removeAbandonedStagingDirectories() }
        do {
            savedSongs = try store.entries()
            hasLoaded = true
            libraryError = nil
            loadMissingDurations()
            loadMissingArtwork()
        } catch {
            libraryError = ErrorState(from: error)
        }
    }

    func loadMissingArtwork() {
        for entry in savedSongs.values {
            queueArtwork(for: entry)
        }
    }

    private func queueArtwork(for entry: MusicDownloadStore.Entry) {
        guard entry.artworkFileURL == nil, entry.track.thumbnailURL != nil, canFetchArtwork else { return }
        artworkQueue.insert(entry.id)
        guard artworkTask == nil else { return }
        artworkTask = Task { [weak self] in await self?.loadQueuedArtwork() }
    }

    private var canFetchArtwork: Bool {
        let path = pathMonitor.currentPath
        return path.status == .satisfied && (preferences.allowCellularDownloads || path.usesInterfaceType(.wifi))
    }

    private func loadQueuedArtwork() async {
        defer { artworkTask = nil }
        while canFetchArtwork, let id = artworkQueue.popFirst() {
            guard let entry = savedSongs[id], entry.artworkFileURL == nil, let url = entry.track.thumbnailURL,
                  let data = await Self.fetchArtwork(from: url, allowCellular: preferences.allowCellularDownloads),
                  savedSongs[id]?.downloadedAt == entry.downloadedAt,
                  let file = try? store.saveArtwork(data, for: id) else { continue }
            savedSongs[id]?.artworkFileURL = file
        }
    }

    @concurrent
    private nonisolated static func fetchArtwork(from url: URL, allowCellular: Bool) async -> Data? {
        guard url.scheme == "https" else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = allowCellular
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (file, response) = try? await session.download(from: url) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              response.url?.scheme == "https",
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...4_000_000).contains(size),
              let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 256
              ] as CFDictionary) else { return nil }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? jpeg as Data : nil
    }

    private func loadMissingDurations() {
        let entries = savedSongs.values.filter { $0.audioDuration == nil }
        guard !entries.isEmpty else { return }
        Task { [weak self] in
            for entry in entries {
                guard let self else { return }
                guard let url = self.store.localFile(for: entry.id), let duration = await Self.readAudioDuration(at: url),
                      self.savedSongs[entry.id]?.downloadedAt == entry.downloadedAt,
                      self.store.localFile(for: entry.id) != nil else { continue }
                self.savedSongs[entry.id]?.audioDuration = duration
            }
        }
    }

    func download(_ track: MusicSearchTrack) async throws {
        guard MusicDownloadStore.isValidID(track.id) else { throw MusicDownloadError.invalidTrack }
        if localFile(for: track.id) != nil { return }
        if let currentJob = jobs[track.id] { return try await currentJob.value }

        activeSongs[track.id] = ActiveSong(track: track, phase: .findingAudio)
        let job = Task {
            defer {
                jobs[track.id] = nil
                activeSongs[track.id] = nil
            }
            let entry = try await saveSong(track)
            savedSongs[track.id] = entry
            queueArtwork(for: entry)
            log.info("Music download completed: id=\(track.id, privacy: .public)")
        }
        jobs[track.id] = job
        try await job.value
    }

    func removeDownload(for trackID: String) throws {
        try store.remove(trackID)
        savedSongs[trackID] = nil
    }

    // MARK: - Source selection

    private func saveSong(_ track: MusicSearchTrack) async throws -> MusicDownloadStore.Entry {
        try checkAllowedNetwork()
        let staging = try store.makeStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }
        let destination = staging.appending(path: "audio.m4a")
        var attempted: Set<URL> = []

        func saveVerifiedSong(duration: TimeInterval) throws -> MusicDownloadStore.Entry {
            let entry = MusicDownloadStore.Entry(track: track, downloadedAt: .now, audioDuration: duration)
            return try store.save(entry, from: staging)
        }

        if let played = recentlyPlayedHLS, played.trackID == track.id,
           played.expiresAt > Date.now.addingTimeInterval(30),
           let duration = try await saveFirstCandidate(
               [played.candidate], trackID: track.id, remoteFormats: [], to: destination,
               expectedDuration: played.duration, attempted: &attempted
           ) {
            return try saveVerifiedSong(duration: duration)
        }

        let service = YtDlpInfoService()
        for useVisionOSClient in [false, true] {
            try Task.checkCancellation()
            try checkAllowedNetwork()
            activeSongs[track.id]?.phase = .findingAudio
            let media = try? await service.probe(
                url: "https://www.youtube.com/watch?v=\(track.id)",
                useVisionOSClient: useVisionOSClient,
                priority: .low
            )
            guard let media, !media.isLive else { continue }
            if let duration = try await saveFirstCandidate(
                MusicAudioCandidate.fromProbe(media.formats), trackID: track.id, remoteFormats: media.formats,
                to: destination,
                expectedDuration: track.duration ?? media.duration, attempted: &attempted
            ) {
                return try saveVerifiedSong(duration: duration)
            }
        }

        throw attempted.isEmpty ? MusicDownloadError.noAudioSource : MusicDownloadError.couldNotDownload
    }

    private func saveFirstCandidate(
        _ candidates: [MusicAudioCandidate], trackID: String, remoteFormats: [RemoteFormat], to destination: URL,
        expectedDuration: TimeInterval?, attempted: inout Set<URL>
    ) async throws -> TimeInterval? {
        var attempts = 0
        for candidate in candidates where candidate.kind == .hlsAudio {
            try Task.checkCancellation()
            try checkAllowedNetwork()
            guard attempts < 2 else { break }
            guard attempted.insert(candidate.url).inserted else { continue }
            attempts += 1
            let headers = remoteFormats.first(where: {
                $0.url == candidate.url && $0.id == candidate.formatID
            })?.httpHeaders ?? [:]
            let attempt = UUID()
            progressAttempts[trackID] = attempt
            activeSongs[trackID]?.progress = nil
            defer { progressAttempts[trackID] = nil }
            do {
                activeSongs[trackID]?.phase = .downloading
                log.info("Music download started: id=\(trackID, privacy: .public) format=\(candidate.formatID, privacy: .public) source=\(candidate.kind.rawValue, privacy: .public)")
                let report: @MainActor @Sendable (MusicTransferProgress) -> Void = { [weak self] progress in
                    guard let self, self.progressAttempts[trackID] == attempt,
                          self.activeSongs[trackID]?.phase == .downloading,
                          self.activeSongs[trackID]?.progress != progress else { return }
                    self.activeSongs[trackID]?.progress = progress
                }
                let parallelism = max(1, min(16, preferences.concurrentFragments))
                let duration: TimeInterval
                if parallelism > 1,
                   let parallelDuration = try await saveParallelHLS(
                       candidate, trackID: trackID, headers: headers, to: destination,
                       parallelism: parallelism, expectedDuration: expectedDuration, onProgress: report
                   ) {
                    duration = parallelDuration
                } else {
                    try await Self.transferHLS(
                        candidate.url, to: destination,
                        expectedDuration: expectedDuration, onProgress: report
                    )
                    activeSongs[trackID]?.phase = .verifying
                    duration = try await Self.validateAudio(at: destination, expectedDuration: expectedDuration)
                }
                try Task.checkCancellation()
                log.info("Music download ready: format=\(candidate.formatID, privacy: .public) source=\(candidate.kind.rawValue, privacy: .public)")
                return duration
            } catch {
                activeSongs[trackID]?.progress = nil
                try? FileManager.default.removeItem(at: destination)
                try Task.checkCancellation()
                let details = error as NSError
                log.notice("Music download failed: id=\(trackID, privacy: .public) format=\(candidate.formatID, privacy: .public) domain=\(details.domain, privacy: .public) code=\(details.code, privacy: .public)")
            }
        }
        return nil
    }

    private func checkAllowedNetwork() throws {
        if !preferences.allowCellularDownloads, !pathMonitor.currentPath.usesInterfaceType(.wifi) {
            throw MusicDownloadError.wifiRequired
        }
    }

    // MARK: - Audio transport

    private func saveParallelHLS(
        _ candidate: MusicAudioCandidate, trackID: String, headers: [String: String], to destination: URL,
        parallelism: Int, expectedDuration: TimeInterval?, onProgress: @escaping @MainActor @Sendable (MusicTransferProgress) -> Void
    ) async throws -> TimeInterval? {
        let workspace = destination.deletingLastPathComponent().appending(path: "hls-segments", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: workspace) }
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
            let input = try await MusicHLSDownload.fetch(
                candidate.url, headers: headers, allowCellular: preferences.allowCellularDownloads,
                parallelism: parallelism, in: workspace, onProgress: onProgress
            )
            try Task.checkCancellation()
            activeSongs[trackID]?.phase = .verifying
            let arguments = Self.audioMuxArguments(
                input: input.path, options: ["-protocol_whitelist", "file", "-format_whitelist", "aac,mpegts,mov,mp4,m4a,3gp,3g2,mj2"],
                to: destination
            )
            guard await FFmpegRunner.shared.run(arguments) == 0 else { throw MusicDownloadError.couldNotDownload }
            let duration = try await Self.validateAudio(at: destination, expectedDuration: expectedDuration)
            log.info("Parallel HLS download verified: id=\(trackID, privacy: .public) format=\(candidate.formatID, privacy: .public) parallelism=\(parallelism)")
            return duration
        } catch {
            try? FileManager.default.removeItem(at: destination)
            try Task.checkCancellation()
            try checkAllowedNetwork()
            activeSongs[trackID]?.progress = nil
            activeSongs[trackID]?.phase = .downloading
            let failure = error as NSError
            log.notice("Parallel HLS download falling back to FFmpeg: id=\(trackID, privacy: .public) format=\(candidate.formatID, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)")
            return nil
        }
    }

    private nonisolated static func audioMuxArguments(input: String, options: [String], to destination: URL) -> [String] {
        ["ffmpeg", "-y", "-nostdin", "-loglevel", "quiet"] + options + [
            "-i", input, "-map", "0:a:0", "-vn", "-sn", "-dn", "-c:a", "copy",
            "-map_metadata", "-1", "-map_chapters", "-1", "-movflags", "+faststart", destination.path
        ]
    }

    @concurrent
    private nonisolated static func transferHLS(
        _ url: URL, to destination: URL, expectedDuration: TimeInterval?,
        onProgress: @escaping @MainActor @Sendable (MusicTransferProgress) -> Void
    ) async throws {
        // FFmpeg may correct timestamp discontinuities when stream-copying HLS.
        // Validate the finished file and expected duration after the mux.
        let progressLog = destination.deletingLastPathComponent().appending(path: "ffmpeg-progress.log")
        let monitor = Task {
            await pollProgress(onProgress: onProgress) {
                guard let log = try? String(contentsOf: progressLog, encoding: .utf8) else { return nil }
                return .hls(log: log, duration: expectedDuration)
            }
        }
        defer {
            monitor.cancel()
            try? FileManager.default.removeItem(at: progressLog)
        }
        let arguments = audioMuxArguments(
            input: url.absoluteString,
            options: ["-progress", progressLog.path, "-protocol_whitelist", "https,tls,tcp,crypto", "-rw_timeout", "20000000"],
            to: destination
        )
        let result = await FFmpegRunner.shared.run(arguments)
        guard result == 0 else { throw MusicDownloadError.couldNotDownload }
    }

    @concurrent
    private nonisolated static func pollProgress(
        onProgress: @MainActor @Sendable (MusicTransferProgress) -> Void,
        read: @Sendable () -> MusicTransferProgress.Sample?
    ) async {
        var meter = MusicTransferProgress.Meter()
        while !Task.isCancelled {
            if let sample = read(), !Task.isCancelled {
                await onProgress(meter.progress(for: sample, estimated: true))
            }
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
        }
    }

    @concurrent
    private nonisolated static func validateAudio(at file: URL, expectedDuration: TimeInterval?) async throws -> TimeInterval {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { throw MusicDownloadError.invalidAudio }
        let asset = AVURLAsset(url: file)
        let (isPlayable, isReadable, duration) = try await asset.load(.isPlayable, .isReadable, .duration)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        guard isPlayable, isReadable, duration.seconds.isFinite, duration.seconds > 0,
              !audio.isEmpty, video.isEmpty else { throw MusicDownloadError.invalidAudio }
        if let expectedDuration, expectedDuration.isFinite, expectedDuration > 0,
           duration.seconds < expectedDuration - max(3, min(12, expectedDuration * 0.02)) {
            throw MusicDownloadError.invalidAudio
        }
        return duration.seconds
    }

    @concurrent
    private nonisolated static func readAudioDuration(at file: URL) async -> TimeInterval? {
        let asset = AVURLAsset(url: file)
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 else { return nil }
        return duration.seconds
    }
}

private nonisolated enum MusicDownloadError: LocalizedError {
    case invalidTrack
    case wifiRequired
    case noAudioSource
    case couldNotDownload
    case invalidAudio

    var errorDescription: String? {
        switch self {
        case .invalidTrack: String(localized: "This song is unavailable for download.")
        case .wifiRequired: String(localized: "Connect to Wi-Fi to download this song, or enable cellular downloads in Settings.")
        case .noAudioSource: String(localized: "No downloadable audio track was found for this song.")
        case .couldNotDownload: String(localized: "Could not save this song. Try downloading it again.")
        case .invalidAudio: String(localized: "The downloaded audio was incomplete or could not be played.")
        }
    }
}
