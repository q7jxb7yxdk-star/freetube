import AVFoundation
import CoreMedia
import FFmpegSupport
import Foundation
import Network
import OSLog
import SwiftData

/// Queues yt-dlp work by priority and executes it on a serial utility queue.
@available(iOS 17.0, *)
actor PythonRunner {
    static let shared = PythonRunner()

    enum Priority {
        case high
        case low
    }

    private typealias Job = @Sendable () -> Void
    private let worker = DispatchQueue(label: "com.leshko.freetube.python", qos: .utility)
    private var highPriority: [Job] = []
    private var lowPriority: [Job] = []
    private var isRunning = false

    private init() {}

    /// Run a synchronous Python operation. Only Swift values may leave the interpreter.
    func runIsolated<T: Sendable>(
        priority: Priority = .high, _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await submit(priority: priority, work)
    }

    private func submit<T: Sendable>(
        priority: Priority,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let job: Job = {
                do {
                    let moduleURL = try YtDlpModule.activeArchive()
                    let result = try EmbeddedPython.withInterpreter(moduleURL: moduleURL) {
                        do {
                            return try work()
                        } catch {
                            // PythonKit errors may own Python objects. Format and release
                            // them before the interpreter lock is released.
                            throw PythonJobError(message: String(describing: error))
                        }
                    }
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            switch priority {
            case .high: highPriority.append(job)
            case .low: lowPriority.append(job)
            }
            guard !isRunning else { return }
            isRunning = true
            Task { await drain() }
        }
    }

    private func drain() async {
        while !highPriority.isEmpty || !lowPriority.isEmpty {
            let job = highPriority.isEmpty ? lowPriority.removeFirst() : highPriority.removeFirst()
            await withCheckedContinuation { continuation in
                worker.async {
                    job()
                    continuation.resume(returning: ())
                }
            }
        }
        isRunning = false
    }

    private nonisolated struct PythonJobError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}

/// Serializes every call into the ffmpeg C library.
///
/// **Why this is necessary:** `FFmpegSupport.ffmpeg(_:)` is a re-entrant entry point into a C
/// library with shared global state — most painfully the `+faststart` post-pass (which calls
/// `ff_format_shift_data` to move the moov atom to the front of the file). That pass walks
/// global I/O buffers and is *not* thread-safe; two concurrent invocations on the cooperative
/// thread pool race on `_platform_memmove` and crash with EXC_BAD_ACCESS. The `Hook.m` shim also
/// uses `setjmp`/`longjmp`, which has undefined behavior across concurrent calls.
///
/// Parallel playlist downloads (Download All firing N `ensureDownloaded` tasks at once) was the
/// trigger that exposed this — each yt-dlp completion fed into its own `Task.detached` ffmpeg
/// call. With this actor, every ffmpeg invocation chains strictly behind the previous one
/// through `pending`, same FIFO pattern `PythonRunner` uses for yt-dlp.
@available(iOS 17.0, *)
actor FFmpegRunner {
    static let shared = FFmpegRunner()

    /// Tail of the in-flight FIFO. New callers await this before invoking ffmpeg, so only one
    /// ffmpeg call is ever in flight at a time even though the actor body itself can suspend.
    private var pending: Task<Void, Never>?

    private init() {}

    /// Runs ffmpeg with the given argv off the main actor and returns its exit code. Concurrent
    /// callers are queued — they don't run until the previous ffmpeg call has fully returned.
    func run(_ args: [String]) async -> Int32 {
        let previous = pending

        // Detach onto a `.utility` worker so the ffmpeg C work doesn't block the actor's own
        // executor *and* doesn't compete with main-thread UI priority. We `await previous?.value`
        // first to enforce the serial-FIFO invariant.
        let task = Task<Int32, Never>.detached(priority: .utility) {
            await previous?.value
            return Int32(ffmpeg(args))
        }

        pending = Task<Void, Never> { _ = await task.value }

        return await task.value
    }
}

/// Owns the on-disk video cache and publishes progress for direct HTTPS downloads.
/// yt-dlp resolves the track URLs, and FFmpeg combines the locally downloaded tracks.
@available(iOS 17.0, *)
@Observable
@MainActor
final class DownloadManager: TemporaryDownloading {
    static let shared = DownloadManager()

    /// Live snapshots of every in-flight + recently completed download. Both the Downloads screen
    /// and the tab-badge model observe this directly via `@Observable`. Previous design used a
    /// single-consumer `AsyncStream` which silently dropped events for the second subscriber — that
    /// is why the Downloads tab looked empty while the badge was incrementing.
    private(set) var activeTasks: [DownloadTaskSnapshot] = []

    /// Per-video downloaded progress (0…1).
    private(set) var progressByVideoID: [String: Double] = [:]
    /// Per-video phase label while the video, audio, or mux is in progress.
    private(set) var phaseByVideoID: [String: String] = [:]
    private var tasks: [String: DownloadTaskSnapshot] = [:]

    /// Coalesces concurrent `ensureDownloaded` calls for the same video so we don't start two
    /// downloads in parallel for the same id (which would race on the destination path).
    private var inflight: [String: Task<URL, Error>] = [:]
    private let preferences = UserPreferences()
    @ObservationIgnored private let log = AppLog(subsystem: "com.leshko.freetube", category: "DownloadManager")
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    private var currentPath: NWPath?

    private init() {
        startMonitoringPath()
    }

    // MARK: - Public surface

    func isDownloading(videoID: String) -> Bool {
        inflight[videoID] != nil
    }

    /// Returns the local file only after its download and mux have finished.
    func localFile(for videoID: String) -> URL? {
        guard !isDownloading(videoID: videoID) else { return nil }
        let url = Self.fileURL(for: videoID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Either returns the existing local file URL, or downloads the video over HTTPS and returns
    /// the freshly-written path. Coalesces parallel callers for the same `videoID`.
    ///
    /// `priority` controls where the download lands in `PythonRunner`'s queue. `.userInitiated`
    /// jumps ahead of pending `.background` items such as playlist Download All. The currently-running
    /// yt-dlp cannot be preempted, but the new high-priority item runs immediately after it.
    func ensureDownloaded(video: Video, priority: DownloadPriority = .background) async throws -> URL {
        try await ensureDownloaded(video: video, quality: nil, priority: priority)
    }

    func ensureDownloaded(video: Video, quality: VideoQuality, priority: DownloadPriority = .background) async throws -> URL {
        try await ensureDownloaded(video: video, quality: Optional(quality), priority: priority)
    }

    private func ensureDownloaded(video: Video, quality: VideoQuality?, priority: DownloadPriority) async throws -> URL {
        if let existing = localFile(for: video.id) {
            log.info("ensureDownloaded(\(video.id, privacy: .public)): cache hit")
            return existing
        }

        if let inflightTask = inflight[video.id] {
            log.info("ensureDownloaded(\(video.id, privacy: .public)): joining inflight task")
            return try await inflightTask.value
        }

        let path = currentPath ?? pathMonitor.currentPath
        try checkAllowedNetwork(path)
        let selectedQuality = quality ?? currentDownloadQuality
        log.info("ensureDownloaded(\(video.id, privacy: .public)): quality=\(selectedQuality.rawValue, privacy: .public) priority=\(String(describing: priority), privacy: .public)")

        let task = Task<URL, Error> { @MainActor [weak self] in
            guard let self else { throw YouTubeServiceError.unknown(NSError(domain: "DownloadManager", code: -1)) }
            defer { self.inflight[video.id] = nil }
            return try await self.runDirectDownload(video: video, quality: selectedQuality, priority: priority)
        }
        inflight[video.id] = task
        return try await task.value
    }

    /// Removes the downloaded file (if any) plus its SwiftData row. Safe to call when nothing is on
    /// disk — just no-ops. The `context` parameter is kept for source compatibility but the actual
    /// SwiftData delete now goes through the background `PersistenceWriter` so we don't block the
    /// main thread on the SQL queue.
    func deleteDownloaded(videoID: String, context: ModelContext) {
        let url = Self.fileURL(for: videoID)
        // File-system backed: removing the file drops its xattr too. `DownloadsStore` posts
        // the change notification on our behalf so the Downloads tab refreshes.
        DownloadsStore.shared.delete(at: url)
        log.info("Deleted download \(videoID, privacy: .public)")
    }

    func cancel(taskID: String) {
        guard let snapshot = tasks[taskID] else { return }
        tasks[taskID] = nil
        publishSnapshots()
        // Keep the video reserved until the worker finishes cleaning up its files.
        inflight[snapshot.videoID]?.cancel()
    }

    // MARK: - TemporaryDownloading

    /// Legacy path retained to satisfy the resolver protocol. The new resolver calls
    /// `ensureDownloaded` directly; this is just a thin wrapper.
    func downloadTemporary(videoID: String, format: VideoFormat) async throws -> URL {
        let placeholder = Video(
            id: videoID,
            title: videoID,
            channelID: "",
            channelName: "",
            channelThumbnailURL: nil,
            thumbnailURL: nil,
            duration: nil,
            viewCount: nil,
            publishedAt: nil,
            descriptionSnippet: nil,
            isLive: false,
            isShort: false
        )
        return try await ensureDownloaded(video: placeholder)
    }

    // MARK: - Direct HTTPS downloads

    private func runDirectDownload(video: Video, quality: VideoQuality, priority: DownloadPriority) async throws -> URL {
        let startedAt = ContinuousClock.now
        let snapshotID = UUID().uuidString
        let createdAt = Date()
        let destination = Self.fileURL(for: video.id)
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(snapshotID, isDirectory: true)
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID, videoID: video.id, title: video.title, state: .queued, createdAt: createdAt
        ))
        defer {
            try? FileManager.default.removeItem(at: workspace)
            phaseByVideoID.removeValue(forKey: video.id)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = preferences.allowCellularDownloads
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: HTTPSRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let parallelRanges = max(1, min(16, preferences.concurrentFragments))
        let probe = YtDlpInfoService()

        func resolveMedia() async throws -> RemoteMedia {
            try Task.checkCancellation()
            try checkAllowedNetwork(currentPath ?? pathMonitor.currentPath)
            let media = try await probe.probe(
                url: "https://www.youtube.com/watch?v=\(video.id)",
                useVisionOSClient: true,
                priority: priority == .userInitiated ? .high : .low
            )
            try Task.checkCancellation()
            return media
        }

        do {
            let media = try await resolveMedia()
            let tracks = try Self.selectDirectTracks(from: media.formats, quality: quality)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            async let thumbnail = Self.downloadThumbnailData(url: video.thumbnailURL)
            let videoHeight = tracks.video?.height

            func transfer(_ format: RemoteFormat, to file: URL, stage: DownloadTaskSnapshot.TransferStage) async throws {
                phaseByVideoID[video.id] = stage.rawValue
                let report: @MainActor @Sendable (Int64, Int64) -> Void = { [self] received, total in
                    let fraction = total > 0 ? Double(received) / Double(total) : 0
                    publish(snapshot: DownloadTaskSnapshot(
                        id: snapshotID, videoID: video.id, title: video.title,
                        state: .downloading(progress: fraction), createdAt: createdAt,
                        videoHeight: videoHeight, transferStage: stage, isProgressIndeterminate: total == 0
                    ))
                }

                report(0, 0)
                log.info("HTTPS[\(video.id, privacy: .public)] downloading \(stage.rawValue, privacy: .public) itag=\(format.id, privacy: .public)")
                do {
                    try await Self.downloadTrack(format, to: file, session: session, parallelRanges: parallelRanges, progress: report)
                } catch let error as DirectDownloadError where error.requiresFreshURL {
                    log.notice("HTTPS[\(video.id, privacy: .public)] refreshing \(stage.rawValue, privacy: .public) URL after \(error.localizedDescription, privacy: .public)")
                    let refreshed = try await resolveMedia()
                    guard let replacement = refreshed.formats.last(where: {
                        $0.id == format.id && $0.height == format.height && $0.vcodec == format.vcodec
                            && $0.acodec == format.acodec && Self.isDirectTrack($0)
                    }) else { throw error }

                    try FileManager.default.removeItem(at: file)
                    report(0, 0)
                    try await Self.downloadTrack(replacement, to: file, session: session, parallelRanges: parallelRanges, progress: report)
                }
                log.info("HTTPS[\(video.id, privacy: .public)] \(stage.rawValue, privacy: .public) finished")
            }

            let videoFile = workspace.appendingPathComponent("video")
            let audioFile = workspace.appendingPathComponent("audio")
            if let videoTrack = tracks.video {
                try await transfer(videoTrack, to: videoFile, stage: .video)
            }
            try await transfer(tracks.audio, to: audioFile, stage: .audio)

            try Task.checkCancellation()
            let output = workspace.appendingPathComponent("output.mp4")
            markProcessing(snapshotID: snapshotID, stage: tracks.video == nil ? .processing : .merging)
            if tracks.video != nil {
                try await muxToDestination(primary: videoFile, audio: audioFile, destination: output)
            } else {
                try await muxToDestination(primary: audioFile, audio: nil, destination: output)
            }

            let fileSize = (try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard fileSize > 0 else { throw DirectDownloadError.incompleteOutput }
            let diagnostic = await Self.completedDownloadDiagnostic(
                videoID: video.id, fileURL: output, videoFormat: tracks.video, audioFormat: tracks.audio
            )
            let thumbnailData = await thumbnail
            try Task.checkCancellation()

            try FileManager.default.moveItem(at: output, to: destination)
            persistDownloaded(video: video, fileURL: destination, size: fileSize, thumbnail: thumbnailData)
            publish(snapshot: DownloadTaskSnapshot(
                id: snapshotID, videoID: video.id, title: video.title, state: .completed(destination), createdAt: createdAt,
                videoHeight: videoHeight
            ))
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                self.tasks[snapshotID] = nil
                self.publishSnapshots()
            }
            let elapsed = startedAt.duration(to: .now)
            log.info("HTTPS[\(video.id, privacy: .public)] SUCCESS in \(String(describing: elapsed), privacy: .public)")
            log.notice("\(diagnostic, privacy: .public)")
            return destination
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            log.error("HTTPS[\(video.id, privacy: .public)] failed: \(error.localizedDescription, privacy: .private)")
            publish(snapshot: DownloadTaskSnapshot(
                id: snapshotID, videoID: video.id, title: video.title, state: .failed(error.localizedDescription), createdAt: createdAt
            ))
            throw error
        }
    }

    private nonisolated static func isDirectTrack(_ format: RemoteFormat) -> Bool {
        format.rawProtocol == "https" && format.url?.scheme == "https" && format.url?.host != nil
    }

    private static func selectDirectTracks(
        from formats: [RemoteFormat], quality: VideoQuality
    ) throws -> (video: RemoteFormat?, audio: RemoteFormat) {
        let direct = formats.filter(Self.isDirectTrack)
        guard let audio = direct.last(where: {
            let codec = $0.acodec?.lowercased() ?? ""
            return $0.isAudioOnly && (codec == "aac" || codec.hasPrefix("mp4a.40."))
        }) else { throw DirectDownloadError.noAudio }
        if quality == .audioOnly { return (nil, audio) }

        let videos = direct.filter {
            guard $0.isVideoOnly, let height = $0.height, height > 0, let codec = $0.vcodec else { return false }
            let family = codec.lowercased().split(separator: ".").first
            return family == "vp9" || family == "vp09"
        }
        let height: Int?
        switch quality {
        case .auto:
            let cap = quality.heightCap ?? 1080
            height = videos.compactMap(\.height).filter { $0 <= cap }.max()
        case .highest:
            height = videos.compactMap(\.height).max()
        default:
            height = quality.heightCap
        }

        guard let height, let video = videos.last(where: { $0.height == height }) else {
            throw DirectDownloadError.noVideo(height: quality == .auto ? nil : quality.heightCap)
        }
        return (video, audio)
    }

    @concurrent
    private nonisolated static func downloadTrack(
        _ format: RemoteFormat,
        to file: URL,
        session: URLSession,
        parallelRanges: Int,
        progress: @MainActor @Sendable (Int64, Int64) -> Void
    ) async throws {
        guard let url = format.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (name, value) in format.httpHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }

        let rangeDirectory = file.appendingPathExtension("ranges")
        try FileManager.default.createDirectory(at: rangeDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: rangeDirectory) }

        func appendRange(_ range: (file: URL, count: Int64)) throws {
            let data = try Data(contentsOf: range.file)
            guard Int64(data.count) == range.count else { throw DirectDownloadError.invalidRange }
            try output.write(contentsOf: data)
            try FileManager.default.removeItem(at: range.file)
        }

        let rangeSize: Int64 = 4 * 1024 * 1024
        // Read the total from the CDN. yt-dlp can report an estimate or omit the size.
        let first = try await requestRange(
            session: session, request: request, start: 0, end: rangeSize - 1, total: nil, directory: rangeDirectory
        )
        try appendRange((first.file, first.count))
        let total = first.total
        var written = first.count
        await progress(written, total)

        while written < total {
            try Task.checkCancellation()
            let remaining = total - written
            let ranges = (0..<parallelRanges).compactMap { index -> Int64? in
                let offset = Int64(index) * rangeSize
                return offset < remaining ? written + offset : nil
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for start in ranges {
                    group.addTask { [request] in
                        let end = start + min(rangeSize, total - start) - 1
                        _ = try await requestRange(
                            session: session, request: request, start: start, end: end, total: total, directory: rangeDirectory
                        )
                    }
                }
                try await group.waitForAll()
            }
            for start in ranges {
                let file = rangeDirectory.appendingPathComponent(String(start))
                let count = min(rangeSize, total - start)
                try appendRange((file, count))
                written += count
            }
            await progress(written, total)
        }
        try output.close()
    }

    private nonisolated static func requestRange(
        session: URLSession, request: URLRequest, start: Int64, end: Int64, total: Int64?, directory: URL
    ) async throws -> (file: URL, count: Int64, total: Int64) {
        var request = request
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        for attempt in 0..<3 {
            do {
                let (file, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: file) }
                guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else {
                    throw DirectDownloadError.invalidRange
                }
                guard http.statusCode == 206 else { throw DirectDownloadError.httpStatus(http.statusCode) }

                let header = http.value(forHTTPHeaderField: "Content-Range") ?? ""
                let parts = header.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, let returnedTotal = Int64(parts[1]), returnedTotal > start,
                      total == nil || total == returnedTotal else { throw DirectDownloadError.invalidRange }
                let returnedEnd = min(end, returnedTotal - 1)
                let count = returnedEnd - start + 1
                guard parts[0] == "bytes \(start)-\(returnedEnd)",
                      try file.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == count else {
                    throw DirectDownloadError.invalidRange
                }
                let range = directory.appendingPathComponent(String(start))
                try FileManager.default.moveItem(at: file, to: range)
                return (range, count, returnedTotal)
            } catch {
                let retryableHTTP = (error as? DirectDownloadError)?.isTransient == true
                let retryableNetwork = (error as? URLError).map {
                    [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains($0.code)
                } ?? false
                guard attempt < 2, retryableHTTP || retryableNetwork else { throw error }
                try await Task.sleep(for: .seconds(attempt + 1))
            }
        }
        throw DirectDownloadError.invalidRange
    }

    private nonisolated final class HTTPSRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(request.url?.scheme == "https" ? request : nil)
        }
    }

    private nonisolated enum DirectDownloadError: LocalizedError {
        case noAudio
        case noVideo(height: Int?)
        case httpStatus(Int)
        case invalidRange
        case incompleteOutput

        var requiresFreshURL: Bool {
            guard case .httpStatus(let status) = self else { return false }
            return status == 401 || status == 403
        }

        var isTransient: Bool {
            guard case .httpStatus(let status) = self else { return false }
            return [429, 500, 502, 503, 504].contains(status)
        }

        var errorDescription: String? {
            switch self {
            case .noAudio:
                return String(localized: "No AAC audio is available for direct HTTPS download.")
            case .noVideo(let height):
                if let height {
                    let resolution = "\(height)p"
                    return String(localized: "No VP9 video is available at \(resolution) for direct HTTPS download.")
                }
                return String(localized: "No VP9 video is available for direct HTTPS download.")
            case .httpStatus(let status):
                return String(localized: "Direct HTTPS download failed (HTTP \(status)).")
            case .invalidRange:
                return String(localized: "The server returned an incomplete HTTPS download.")
            case .incompleteOutput:
                return String(localized: "FFmpeg did not produce a complete download.")
            }
        }
    }

    private func markProcessing(snapshotID: String, stage: DownloadTaskSnapshot.TransferStage) {
        guard var snapshot = tasks[snapshotID], case .downloading = snapshot.state else { return }
        snapshot.transferStage = stage
        snapshot.isProgressIndeterminate = true
        snapshot.transferDetails = nil
        phaseByVideoID[snapshot.videoID] = "muxing"
        publish(snapshot: snapshot)
    }

    // MARK: - SwiftData

    private func persistDownloaded(video: Video, fileURL: URL, size: Int64, thumbnail: Data?) {
        log.debug("persistDownloaded(\(video.id, privacy: .public)) thumbnailBytes=\(thumbnail?.count ?? 0, privacy: .public) size=\(size, privacy: .public)")
        // File-system + xattr backed (no SwiftData): the metadata travels with the file.
        // `DownloadsStore.write` compresses the thumbnail to ~10 KB JPEG and posts the
        // change notification so the Downloads tab re-renders.
        DownloadsStore.shared.write(
            videoID: video.id,
            title: video.title,
            channelName: video.channelName,
            formatID: "ytdl",
            originalURL: nil,
            rawThumbnail: thumbnail,
            at: fileURL
        )
        log.info("persistDownloaded(\(video.id, privacy: .public)) wrote xattr size=\(size, privacy: .public) bytes")
        enforceCacheLimit()
    }

    /// Runs the LRU eviction sweep against the user's current cache-size preference. The newest
    /// download is preserved (the one we just persisted), so this never sabotages the playback
    /// request that triggered it. Now driven by `DownloadsStore` over the filesystem.
    private func enforceCacheLimit() {
        let limit = UserPreferences().downloadCacheLimit.bytes
        DownloadsStore.shared.enforceCacheLimit(limit)
    }

    private nonisolated static func downloadThumbnailData(url: URL?) async -> Data? {
        guard let url else { return nil }
        return try? await URLSession.shared.data(from: url).0
    }

    // MARK: - Muxing (direct ffmpeg call, no Python)

    /// Muxes downloaded HTTPS tracks into MP4 using `ffmpeg -c copy`.
    ///
    /// **Why ffmpeg:** yt-dlp delivers YouTube's DASH-fragmented mp4. AVFoundation parses these
    /// containers with halved frame rate (per-frame PTS values in the fragmented mp4 read as 2× the
    /// real values), so any AVAssetExportSession/AVAssetReader-based mux produces a doubled-duration
    /// output. `ffmpeg -c copy` is the canonical fixup — it rewrites the moov atom into a regular
    /// (non-fragmented) mp4 with correct timestamps without re-encoding.
    ///
    /// **Why not via yt-dlp's Popen:** the previous hang we hit was Python's `Popen.communicate`
    /// never returning after ffmpeg's `longjmp` tore through the Python interpreter's stack. Calling
    /// `FFmpegSupport.ffmpeg(_:)` *directly* from Swift sidesteps Python entirely — the longjmp
    /// lands at the C `setjmp` inside the library and control returns to Swift cleanly.
    private func muxToDestination(primary: URL, audio: URL?, destination: URL) async throws {
        log.info("mux via ffmpeg: primary=\(primary.lastPathComponent, privacy: .public) audio=\(audio?.lastPathComponent ?? "none", privacy: .public)")
        try? FileManager.default.removeItem(at: destination)

        var args = [
            "ffmpeg",
            "-y",
            "-hide_banner",
            "-xerror",
            "-loglevel", "warning",
            "-i", primary.path,
        ]
        if let audio {
            args += ["-i", audio.path, "-map", "0:v:0", "-map", "1:a:0"]
        } else {
            args += ["-map", "0:a:0"]
        }
        args += [
            "-c", "copy",
            "-movflags", "+faststart",
            destination.path
        ]
        log.info("ffmpeg argv: \(args.joined(separator: " "), privacy: .public)")

        let startedAt = ContinuousClock.now
        // Route every ffmpeg invocation through the shared `FFmpegRunner` actor. ffmpeg's C
        // library is **not** thread-safe — the `+faststart` post-pass crashes on concurrent
        // calls (see FFmpegRunner doc comment). Plain `Task.detached` here was the bug: each
        // parallel playlist download finishing its yt-dlp step fired its own ffmpeg detach,
        // and two of them stomping global buffers blew up inside `ff_format_shift_data`.
        let exitCode = await FFmpegRunner.shared.run(args)
        let elapsed = startedAt.duration(to: .now)
        log.info("ffmpeg[\(destination.lastPathComponent, privacy: .public)] returned exit=\(exitCode, privacy: .public) after \(String(describing: elapsed), privacy: .public) including queue time")

        guard exitCode == 0 else {
            log.error("ffmpeg failed exit=\(exitCode, privacy: .public)")
            throw YouTubeServiceError.streamExtractionFailed
        }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            log.error("ffmpeg returned 0 but output missing at \(destination.path, privacy: .public)")
            throw YouTubeServiceError.streamExtractionFailed
        }

        // Sanity-log the final duration so any future regression is obvious in os_log.
        let asset = AVURLAsset(url: destination)
        if let dur = try? await asset.load(.duration) {
            log.info("ffmpeg-muxed file duration=\(dur.seconds, privacy: .public)s path=\(destination.lastPathComponent, privacy: .public)")
        }
    }

    // MARK: - File locations + format selection

    /// Canonical on-disk location for a downloaded video. Files land at the **Documents
    /// root** so they're visible in the system Files app under "On My iPhone" /
    /// "On My iPad" (gated by `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`
    /// in Info.plist). Every download is saved as an MP4 container.
    static func fileURL(for videoID: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("\(videoID).mp4")
    }

    private nonisolated static func completedDownloadDiagnostic(
        videoID: String, fileURL: URL, videoFormat: RemoteFormat?, audioFormat: RemoteFormat
    ) async -> String {
        let asset = AVURLAsset(url: fileURL)
        async let videoCodec = completedDownloadCodec(in: asset, for: .video)
        async let audioCodec = completedDownloadCodec(in: asset, for: .audio)
        let (videoName, audioName) = await (videoCodec, audioCodec)
        let resolution = videoFormat?.height.map { "\($0)p" } ?? "none"
        let videoItag = videoFormat.flatMap { format in
            format.url.flatMap { YouTubeMediaDiagnostics.itag(in: $0) }.map(String.init) ?? format.id
        } ?? "none"
        let audioItag = audioFormat.url.flatMap { YouTubeMediaDiagnostics.itag(in: $0) }.map(String.init) ?? audioFormat.id
        return "Download completed: id=\(videoID) transport=HTTPS resolution=\(resolution) "
            + "videoCodec=\(videoName ?? "unknown") audioCodec=\(audioName ?? "unknown") "
            + "videoItag=\(videoItag) audioItag=\(audioItag)"
    }

    private nonisolated static func completedDownloadCodec(in asset: AVURLAsset, for type: AVMediaType) async -> String? {
        guard let tracks = try? await asset.loadTracks(withMediaType: type), tracks.count == 1, let track = tracks.first,
              let descriptions = try? await track.load(.formatDescriptions) else { return nil }
        return YouTubeMediaDiagnostics.codec(in: descriptions)
    }

    // MARK: - Networking gate + snapshots

    private func startMonitoringPath() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            Task { @MainActor in self.currentPath = path }
        }
        pathMonitor.start(queue: DispatchQueue(label: "DownloadManager.path"))
    }

    var currentDownloadQuality: VideoQuality {
        preferences.downloadQuality
    }

    var currentStreamingQuality: VideoQuality {
        let path = currentPath ?? pathMonitor.currentPath
        return usesCellularQuality(for: path) ? preferences.cellularStreamingQuality : preferences.wifiStreamingQuality
    }

    private func usesCellularQuality(for path: NWPath) -> Bool {
        path.status != .satisfied || (path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi))
    }

    private func checkAllowedNetwork(_ path: NWPath) throws {
        // Permissive default: if the user allows cellular, never block.
        if preferences.allowCellularDownloads { return }
        if path.usesInterfaceType(.wifi) { return }
        throw YouTubeServiceError.network(NSError(
            domain: "FreeTube.DownloadManager",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Cellular downloads are disabled in Settings, but Wi-Fi isn't currently available."]
        ))
    }

    private func publish(snapshot: DownloadTaskSnapshot) {
        tasks[snapshot.id] = snapshot
        if case .downloading(let value) = snapshot.state {
            progressByVideoID[snapshot.videoID] = snapshot.isProgressIndeterminate ? nil : value
        } else if case .completed = snapshot.state {
            progressByVideoID.removeValue(forKey: snapshot.videoID)
        } else if case .failed = snapshot.state {
            progressByVideoID.removeValue(forKey: snapshot.videoID)
        }
        publishSnapshots()
    }

    /// Publish a snapshot owned by a different downloader (currently just `URLDownloadManager`)
    /// into the shared transfer-queue. The convention is that **external snapshots use an
    /// `id` prefixed with `"fetch-"`** so cancel-routing in `DownloadsViewModel.cancel` knows
    /// to delegate back to the originating manager. Removal is handled by the publisher —
    /// when an external download finishes, it calls `removeExternalSnapshot(id:)` after the
    /// usual 2-second auto-dismiss delay (matching the YouTube flow's UX).
    func publishExternal(snapshot: DownloadTaskSnapshot) {
        publish(snapshot: snapshot)
    }

    /// Remove a previously-published external snapshot. Called by the originating downloader
    /// once it's decided the row should disappear from the transfer queue. No-op if the id
    /// is unknown (terminal snapshots may have already been swept).
    func removeExternalSnapshot(id: String) {
        tasks[id] = nil
        publishSnapshots()
    }

    private func publishSnapshots() {
        activeTasks = Array(tasks.values).sorted { $0.createdAt > $1.createdAt }
        log.debug("publishSnapshots: \(self.activeTasks.count, privacy: .public) entries")
    }
}
