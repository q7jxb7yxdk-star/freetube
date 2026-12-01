import Foundation

/// Downloads a finite, unencrypted media playlist and preserves its segment order for remuxing.
nonisolated enum MusicHLSDownload {
    enum Failure: Error {
        case unsupportedPlaylist
        case incompleteResponse
    }

    struct Playlist {
        let initialization: URL?
        let segments: [URL]

        init(_ text: String, relativeTo base: URL) throws {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard lines.first == "#EXTM3U", lines.last == "#EXT-X-ENDLIST" else {
                throw Failure.unsupportedPlaylist
            }
            var initialization: URL?
            var segments: [URL] = []
            var expectsSegment = false
            for line in lines.dropFirst().dropLast() {
                switch line {
                case let line where line.hasPrefix("#EXTINF:"):
                    guard !expectsSegment else { throw Failure.unsupportedPlaylist }
                    expectsSegment = true
                case let line where line.hasPrefix("#EXT-X-MAP:"):
                    let prefix = "#EXT-X-MAP:URI=\""
                    guard initialization == nil, segments.isEmpty, !expectsSegment,
                          line.hasPrefix(prefix), line.hasSuffix("\"") else { throw Failure.unsupportedPlaylist }
                    let uri = String(line.dropFirst(prefix.count).dropLast())
                    guard !uri.contains("\"") else { throw Failure.unsupportedPlaylist }
                    initialization = try Self.resolve(uri, relativeTo: base)
                case "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-KEY:METHOD=NONE":
                    continue
                case let line where line.hasPrefix("#EXT-X-VERSION:") || line.hasPrefix("#EXT-X-TARGETDURATION:")
                    || line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") || line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:"):
                    continue
                case let line where line.hasPrefix("#EXT"):
                    throw Failure.unsupportedPlaylist
                case let line where line.hasPrefix("#"):
                    continue
                default:
                    guard expectsSegment else { throw Failure.unsupportedPlaylist }
                    segments.append(try Self.resolve(line, relativeTo: base))
                    expectsSegment = false
                }
            }
            guard !expectsSegment, !segments.isEmpty else { throw Failure.unsupportedPlaylist }
            self.initialization = initialization
            self.segments = segments
        }

        private static func resolve(_ value: String, relativeTo base: URL) throws -> URL {
            guard !value.isEmpty, !value.contains("{$"),
                  let url = URL(string: value, relativeTo: base)?.absoluteURL, allows(url, from: base) else {
                throw Failure.unsupportedPlaylist
            }
            return url
        }
    }

    @concurrent
    static func fetch(
        _ url: URL, headers: [String: String], allowCellular: Bool, parallelism: Int, in workspace: URL,
        onProgress: @MainActor @Sendable (MusicTransferProgress) -> Void
    ) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = allowCellular
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.httpMaximumConnectionsPerHost = parallelism
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let manifest = workspace.appending(path: "playlist.m3u8")
        let response = try await download(url, via: session, headers: headers, to: manifest, maxBytes: 1_048_576)
        let playlist = try Playlist(String(contentsOf: manifest, encoding: .utf8), relativeTo: response.url)
        let initialization = workspace.appending(path: "initialization")
        if let url = playlist.initialization {
            _ = try await download(url, via: session, headers: headers, to: initialization)
        }

        try await fetchSegments(playlist.segments, parallelism: parallelism, download: { index, url in
            try await download(url, via: session, headers: headers, to: segment(index, in: workspace)).bytes
        }, onProgress: onProgress)

        let input = workspace.appending(path: "source.media")
        guard FileManager.default.createFile(atPath: input.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: input)
        defer { try? output.close() }
        if playlist.initialization != nil { try append(initialization, to: output) }
        for index in playlist.segments.indices {
            try Task.checkCancellation()
            try append(segment(index, in: workspace), to: output)
        }
        try output.close()
        return input
    }

    private static func fetchSegments(
        _ urls: [URL], parallelism: Int,
        download: @escaping @Sendable (Int, URL) async throws -> Int64,
        onProgress: @MainActor @Sendable (MusicTransferProgress) -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Int64.self) { group in
            let initial = min(parallelism, urls.count)
            for index in 0..<initial {
                group.addTask { try await download(index, urls[index]) }
            }
            var next = initial
            var completed = 0
            var received: Int64 = 0
            var meter = MusicTransferProgress.Meter()
            var lastReport = ContinuousClock.now
            while let bytes = try await group.next() {
                try Task.checkCancellation()
                if next < urls.count {
                    let index = next
                    group.addTask { try await download(index, urls[index]) }
                    next += 1
                }
                completed += 1
                received += bytes
                let now = ContinuousClock.now
                if lastReport.duration(to: now) >= .milliseconds(500) || completed == urls.count {
                    let sample = MusicTransferProgress.Sample(bytes: received, fraction: Double(completed) / Double(urls.count))
                    await onProgress(meter.progress(for: sample, estimated: true, speedEstimated: false, at: now))
                    lastReport = now
                }
            }
        }
    }

    private static func download(
        _ url: URL, via session: URLSession, headers: [String: String], to destination: URL,
        maxBytes: Int = 32 * 1_024 * 1_024
    ) async throws -> (url: URL, bytes: Int64) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        // Segments may use a different Google Video CDN host from the playlist.
        for (key, value) in headers where ["user-agent", "accept"].contains(key.lowercased()) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, let finalURL = http.url, allows(finalURL, from: url),
              http.statusCode == 200, let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...maxBytes).contains(size), http.expectedContentLength < 0 || Int64(size) == http.expectedContentLength else {
            throw Failure.incompleteResponse
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        return (finalURL, Int64(size))
    }

    private static func segment(_ index: Int, in workspace: URL) -> URL {
        workspace.appending(path: "segment-\(index)")
    }

    private static func append(_ file: URL, to output: FileHandle) throws {
        try output.write(contentsOf: Data(contentsOf: file, options: .alwaysMapped))
        try FileManager.default.removeItem(at: file)
    }

    private static func allows(_ url: URL, from base: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(), let baseHost = base.host?.lowercased(),
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        let port = url.port ?? 443
        let basePort = base.port ?? 443
        if host == baseHost, port == basePort { return true }
        return port == 443 && basePort == 443 && host.hasSuffix(".googlevideo.com") && baseHost.hasSuffix(".googlevideo.com")
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url, let original = task.originalRequest?.url, allows(url, from: original) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }
}
