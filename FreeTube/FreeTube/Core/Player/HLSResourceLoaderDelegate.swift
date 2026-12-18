import Foundation
import AVFoundation
import CoreMedia
import OSLog
import UniformTypeIdentifiers

/// `AVAssetResourceLoaderDelegate` that proxies every HLS request (manifest + variant playlists +
/// every .ts/.mp4 segment) through a `URLSession` we control, so we can attach a consistent
/// `User-Agent` (and any other headers) to *all* of them.
///
/// Why this exists: `AVURLAssetHTTPHeaderFieldsKey` only applies to the initial manifest request.
/// `AVPlayer`'s internal URLSession issues segment requests with the system default UA
/// (`AppleCoreMedia/…`). YouTube's CDN signs the HLS playlist for a specific UA/IP, so a UA
/// mismatch between manifest and segments causes every segment to 403. By routing through the
/// resource loader we put every request on the same URLSession with the same headers.
///
/// How the URL rewriting works:
/// 1. Caller turns `https://manifest.googlevideo.com/...` into `freetubehls://manifest.googlevideo.com/...`
///    via `HLSResourceLoaderDelegate.rewrite(_:)` and hands it to `AVURLAsset`.
/// 2. AVPlayer requests the custom-scheme URL → `shouldWaitForLoadingOfRequestedResource` fires.
/// 3. We restore the original `https` scheme, perform the request with our headers, parse the body.
/// 4. For `.m3u8` responses we rewrite every absolute URL in the playlist back to the custom scheme,
///    so AVPlayer's subsequent segment requests also flow through this delegate.
@available(iOS 17.0, *)
final class HLSResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate {
    static let customScheme = "freetubehls"

    private let userAgent: String
    private let session: URLSession
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "HLSLoader")

    init(userAgent: String) {
        self.userAgent = userAgent
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
        super.init()
    }

    /// Replaces the URL's scheme with our custom one so AVPlayer routes its requests through us.
    ///
    /// IMPORTANT: this is implemented via direct string surgery, NOT via `URLComponents`. YouTube's
    /// signed `googlevideo.com` URLs encode their signature into the query string, and `URLComponents`
    /// will silently re-encode characters like `%2C` (comma) on round-trip. Any re-encoding makes the
    /// CDN's signature check fail with HTTP 403. Preserving the exact byte sequence is mandatory.
    static func rewrite(_ url: URL) -> URL? {
        let s = url.absoluteString
        if s.hasPrefix("https://") {
            return URL(string: "\(customScheme)+https://" + s.dropFirst("https://".count))
        }
        if s.hasPrefix("http://") {
            return URL(string: "\(customScheme)+http://" + s.dropFirst("http://".count))
        }
        return nil
    }

    private static func restoreScheme(_ url: URL) -> URL? {
        let s = url.absoluteString
        let httpsPrefix = "\(customScheme)+https://"
        let httpPrefix = "\(customScheme)+http://"
        if s.hasPrefix(httpsPrefix) {
            return URL(string: "https://" + s.dropFirst(httpsPrefix.count))
        }
        if s.hasPrefix(httpPrefix) {
            return URL(string: "http://" + s.dropFirst(httpPrefix.count))
        }
        return nil
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard
            let requestedURL = loadingRequest.request.url,
            requestedURL.scheme?.hasPrefix(Self.customScheme) == true,
            let realURL = Self.restoreScheme(requestedURL)
        else {
            return false
        }

        Task { await handle(loadingRequest: loadingRequest, realURL: realURL) }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        // The URLSession data task will finish on its own; we just won't ship the bytes anywhere.
    }

    // MARK: - Request handling

    private func handle(loadingRequest: AVAssetResourceLoadingRequest, realURL: URL) async {
        var request = URLRequest(url: realURL)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        log.debug("→ GET \(realURL.absoluteString, privacy: .public)")

        // Honor any byte-range the player asked for. AVPlayer issues ranged GETs for media segments;
        // for the playlist itself we typically get an "all bytes" request.
        var rangeHeader: String?
        if let dataRequest = loadingRequest.dataRequest {
            let offset = dataRequest.requestedOffset
            if dataRequest.requestsAllDataToEndOfResource {
                if offset > 0 { rangeHeader = "bytes=\(offset)-" }
            } else {
                let length = max(dataRequest.requestedLength, 1)
                let end = offset + Int64(length) - 1
                rangeHeader = "bytes=\(offset)-\(end)"
            }
            if let rangeHeader {
                request.setValue(rangeHeader, forHTTPHeaderField: "Range")
            }
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                log.error("← non-HTTP response for \(realURL.absoluteString.prefix(100), privacy: .public)")
                loadingRequest.finishLoading(with: URLError(.badServerResponse))
                return
            }

            log.debug("← HTTP \(http.statusCode, privacy: .public) mime=\(http.mimeType ?? "?", privacy: .public) bytes=\(data.count, privacy: .public) range=\(rangeHeader ?? "(full)", privacy: .public) url=\(realURL.absoluteString.prefix(100), privacy: .public)")

            if http.statusCode >= 400 {
                log.error("HTTP \(http.statusCode, privacy: .public) for \(realURL.absoluteString.prefix(120), privacy: .public)")
                loadingRequest.finishLoading(with: NSError(
                    domain: "HLSLoaderHTTP",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) from \(realURL.host ?? "?")"]
                ))
                return
            }

            let mime = http.mimeType ?? ""
            let isPlaylist = mime.contains("mpegurl") || mime.contains("m3u8")
                || realURL.path.hasSuffix(".m3u8")

            // Rewrite m3u8 contents so segment URLs in the playlist also use our custom scheme.
            // Then every segment fetch comes back to us, preserving the same UA + auth context.
            let outgoing: Data
            if isPlaylist, let text = String(data: data, encoding: .utf8) {
                outgoing = rewriteManifest(text).data(using: .utf8) ?? data
            } else {
                outgoing = data
            }

            if let contentInfo = loadingRequest.contentInformationRequest {
                contentInfo.contentType = mime
                contentInfo.isByteRangeAccessSupported = !isPlaylist
                // For ranged responses, contentLength is the FULL resource length, not the slice
                // we just received; parse from Content-Range when present.
                if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                   let totalString = contentRange.split(separator: "/").last,
                   let total = Int64(totalString) {
                    contentInfo.contentLength = total
                } else {
                    contentInfo.contentLength = Int64(outgoing.count)
                }
            }

            loadingRequest.dataRequest?.respond(with: outgoing)
            loadingRequest.finishLoading()
        } catch {
            log.error("Fetch failed for \(realURL.absoluteString.prefix(120), privacy: .public): \(String(describing: error), privacy: .public)")
            loadingRequest.finishLoading(with: error)
        }
    }

    /// Walks the m3u8 line-by-line, rewriting absolute URLs (both standalone lines and quoted
    /// `URI="…"` attributes inside `#EXT-X-MEDIA` / `#EXT-X-MAP` / `#EXT-X-KEY`) from `https://`
    /// to our custom scheme. Relative paths are left alone — AVPlayer resolves them against the
    /// (already rewritten) playlist's own URL, so they'll inherit the custom scheme.
    private func rewriteManifest(_ manifest: String) -> String {
        manifest.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let trimmed = String(line).trimmingCharacters(in: .whitespaces)

            // Standalone URL line (segment or sub-playlist reference).
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                if let url = URL(string: trimmed), let rewritten = Self.rewrite(url) {
                    return rewritten.absoluteString
                }
            }

            // Tag lines that embed URIs as quoted attributes.
            if trimmed.hasPrefix("#") && trimmed.contains("URI=\"") {
                return rewriteURIAttributes(in: String(line))
            }

            return String(line)
        }
        .joined(separator: "\n")
    }

    private func rewriteURIAttributes(in line: String) -> String {
        var result = ""
        var remainder = Substring(line)
        let marker = "URI=\""
        while let markerRange = remainder.range(of: marker) {
            result.append(String(remainder[..<markerRange.upperBound]))
            remainder = remainder[markerRange.upperBound...]
            guard let closing = remainder.firstIndex(of: "\"") else {
                result.append(String(remainder))
                return result
            }
            let urlText = String(remainder[..<closing])
            if let url = URL(string: urlText), let rewritten = Self.rewrite(url) {
                result.append(rewritten.absoluteString)
            } else {
                result.append(urlText)
            }
            remainder = remainder[closing...]
        }
        result.append(String(remainder))
        return result
    }
}

/// A snapshot of the master playlist for building exact-resolution or capped adaptive assets.
nonisolated struct HLSResolutionPlaylist: Sendable {
    struct VLCManifest: Sendable {
        let data: Data
        let videoItag: Int?
        let audioItag: Int?
        fileprivate let startupPlaylists: [HLSStartupRequest.Playlist]

        func probeStartupResources(attemptID: String) async {
            await withTaskGroup(of: Void.self) { group in
                for playlist in startupPlaylists {
                    group.addTask { await HLSStartupRequest.probe(playlist, attemptID: attemptID) }
                }
            }
            if startupPlaylists.isEmpty {
                HLSStartupRequest.log.info("HLS request attempt=\(attemptID, privacy: .public) mode=independentProbe result=ambiguousStartupPlaylists")
            }
        }
    }

    enum VLCCodecSelection: String, Sendable {
        case all
        case vp9
        case other
        case preferVP9
    }

    private struct Entry: Sendable {
        let text: String
        let resolution: Int?

        var isStreamVariant: Bool { text.hasPrefix("#EXT-X-STREAM-INF:") }
    }

    private struct VLCVariant {
        let entry: Entry
        let groups: [Substring: Substring]
        let isVP9: Bool
    }

    private let entries: [Entry]
    private let query: String?
    let resolutions: [Int]

    static func load(from url: URL, diagnosticID: String? = nil) async throws -> HLSResolutionPlaylist {
        guard url.scheme?.lowercased() == "https" else { throw URLError(.unsupportedURL) }
        if let diagnosticID {
            let (data, response) = try await HLSStartupRequest.fetch(
                url, attemptID: diagnosticID, resource: "master", role: "shared"
            )
            return try parseMaster(data, response: response)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 4
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(from: url)
        try Task.checkCancellation()
        return try parseMaster(data, response: response)
    }

    private static func parseMaster(_ data: Data, response: URLResponse) throws -> HLSResolutionPlaylist {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let baseURL = http.url, baseURL.scheme?.lowercased() == "https" else {
            throw URLError(.badServerResponse)
        }
        guard let manifest = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotParseResponse)
        }
        return try HLSResolutionPlaylist(manifest: manifest, baseURL: baseURL)
    }

    @MainActor
    func makePlayback(resolution: Int) -> (asset: AVURLAsset, loader: HLSResolutionResourceLoader)? {
        guard resolutions.contains(resolution) else { return nil }
        let lines = entries.compactMap { entry in
            entry.resolution == resolution || (entry.resolution == nil && !entry.isStreamVariant) ? entry.text : nil
        }
        var urlString = "freetubehlsresolution://playlist/\(UUID().uuidString)/master.m3u8"
        // QUERYPARAM definitions in the master must also work for IMPORT tags in child playlists.
        if let query { urlString += "?" + query }
        guard let url = URL(string: urlString, encodingInvalidCharacters: false) else { return nil }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        let loader = HLSResolutionResourceLoader(url: url, data: data)
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: .main)
        return (asset, loader)
    }

    func vlcPlaybackManifest(
        resolution: Int? = nil, maximumResolution: Int? = nil, codec: VLCCodecSelection = .all
    ) -> VLCManifest? {
        // VLC's local master cannot supply variables that a child playlist imports.
        guard !entries.contains(where: { $0.text.hasPrefix("#EXT-X-DEFINE:") }) else {
            return nil
        }
        let whitelist: Set<Int>?
        if let resolution {
            guard resolutions.contains(resolution), resolution <= (maximumResolution ?? resolution) else { return nil }
            whitelist = [resolution]
        } else if let maximumResolution {
            whitelist = Set(resolutions.filter { $0 <= maximumResolution })
        } else {
            whitelist = nil
        }

        let renditionTypes: Set<Substring> = ["AUDIO", "VIDEO", "SUBTITLES", "CLOSED-CAPTIONS"]
        let renditions = entries.compactMap { entry -> (type: Substring, group: Substring, line: String, isSupported: Bool)? in
            guard entry.text.hasPrefix("#EXT-X-MEDIA:") else { return nil }
            let attributes = Self.attributes(in: entry.text)
            guard let type = attributes["TYPE"], renditionTypes.contains(type), let group = attributes["GROUP-ID"] else {
                return nil
            }
            return (type, group, entry.text, Self.hasHTTPSURI(in: attributes))
        }
        let groupsByType = Dictionary(grouping: renditions, by: \.type)
            .mapValues { Dictionary(grouping: $0, by: \.group) }
        var variants: [VLCVariant] = []
        for entry in entries where entry.isStreamVariant {
            if let whitelist {
                guard let size = entry.resolution, whitelist.contains(size) else { continue }
            }
            guard let tag = entry.text.split(separator: "\n", maxSplits: 1).first else { continue }
            let attributes = Self.attributes(in: String(tag))
            let groups = attributes.filter { type, group in
                renditionTypes.contains(type) && !(type == "CLOSED-CAPTIONS" && group == "NONE")
            }
            guard groups.allSatisfy({ type, group in
                groupsByType[type]?[group]?.allSatisfy(\.isSupported) == true
            }) else { continue }
            let isVP9 = attributes["CODECS"]?.split(separator: ",").contains { codec in
                let name = codec.trimmingCharacters(in: .whitespaces).lowercased()
                return name == "vp9" || name == "vp09" || name.hasPrefix("vp9.") || name.hasPrefix("vp09.")
            } ?? false
            variants.append(VLCVariant(entry: entry, groups: groups, isVP9: isVP9))
        }

        let selected = switch codec {
        case .all:
            variants
        case .vp9:
            variants.filter { $0.isVP9 }
        case .other:
            variants.filter { !$0.isVP9 }
        case .preferVP9:
            variantsPreferringVP9(variants)
        }
        guard !selected.isEmpty else { return nil }
        // The adaptive preference only needs a local master when it changes a resolution's variants.
        if codec == .preferVP9, selected.count == variants.count { return nil }

        var selectedGroups: [Substring: Set<Substring>] = [:]
        for variant in selected {
            for (type, group) in variant.groups {
                selectedGroups[type, default: []].insert(group)
            }
        }

        // Retain the master tags needed by the selected streams. Stream and rendition URLs
        // were resolved against the final HTTPS response URL before changing to a local file.
        var headers: [String] = []
        for entry in entries {
            let line = entry.text
            if line == "#EXTM3U" || line.hasPrefix("#EXT-X-VERSION:") || line == "#EXT-X-INDEPENDENT-SEGMENTS" {
                headers.append(line)
            } else if line.hasPrefix("#EXT-X-SESSION-KEY:") {
                guard Self.hasHTTPSURI(in: Self.attributes(in: line)) else { return nil }
                headers.append(line)
            }
        }
        let selectedRenditions = renditions.filter { selectedGroups[$0.type]?.contains($0.group) == true }.map(\.line)
        let selectedVariants = selected.map { $0.entry.text }
        let data = Data(((headers + selectedRenditions + selectedVariants).joined(separator: "\n") + "\n").utf8)

        // Report a manifest-derived ID only when every playable choice leads to the same ID.
        let videoItag = Self.commonItag(selected.map { variant in
            guard variant.groups["VIDEO"] == nil,
                  let uri = variant.entry.text.split(separator: "\n", maxSplits: 1).dropFirst().first else { return nil }
            return YouTubeMediaDiagnostics.itag(in: URL(string: String(uri)))
        })
        let audioItag = Self.commonItag(selected.map { variant in
            guard let group = variant.groups["AUDIO"], let tracks = groupsByType["AUDIO"]?[group] else { return nil }
            return Self.commonItag(tracks.map { track in
                let uri = Self.attributes(in: track.line)["URI"].map(String.init)
                return YouTubeMediaDiagnostics.itag(in: uri.flatMap { URL(string: $0) })
            })
        })
        var startupPlaylists: [HLSStartupRequest.Playlist] = []
        if resolution == 2160, selected.count == 1, let variant = selected.first,
           !headers.contains(where: { $0.hasPrefix("#EXT-X-SESSION-KEY:") }) {
            if variant.groups["VIDEO"] == nil,
               let uri = variant.entry.text.split(separator: "\n", maxSplits: 1).dropFirst().first,
               let url = URL(string: String(uri), encodingInvalidCharacters: false) {
                let role = variant.groups["AUDIO"] == nil ? "muxed" : "video"
                startupPlaylists.append(.init(url: url, role: role))
            }
            if let group = variant.groups["AUDIO"], let tracks = groupsByType["AUDIO"]?[group] {
                let choices = tracks.count == 1 ? tracks : tracks.filter {
                    Self.attributes(in: $0.line)["DEFAULT"] == "YES"
                }
                if choices.count == 1, let choice = choices.first,
                   let uri = Self.attributes(in: choice.line)["URI"],
                   let url = URL(string: String(uri), encodingInvalidCharacters: false) {
                    startupPlaylists.append(.init(url: url, role: "defaultAudio"))
                }
            }
        }
        return VLCManifest(data: data, videoItag: videoItag, audioItag: audioItag, startupPlaylists: startupPlaylists)
    }

    private static func commonItag(_ itags: [Int?]) -> Int? {
        guard let itag = itags.first ?? nil, itags.allSatisfy({ $0 == itag }) else { return nil }
        return itag
    }

    private func variantsPreferringVP9(_ variants: [VLCVariant]) -> [VLCVariant] {
        let vp9Resolutions = Set(variants.compactMap { $0.isVP9 ? $0.entry.resolution : nil })
        return variants.filter { variant in
            guard !variant.isVP9, let resolution = variant.entry.resolution else { return true }
            return !vp9Resolutions.contains(resolution)
        }
    }

    private static func hasHTTPSURI(in attributes: [Substring: Substring]) -> Bool {
        guard let uri = attributes["URI"] else { return true }
        guard let url = URL(string: String(uri), encodingInvalidCharacters: false) else { return false }
        return url.scheme?.lowercased() == "https" && url.host != nil
    }

    private init(manifest: String, baseURL: URL) throws {
        let lines = manifest.split(whereSeparator: \.isNewline)
        guard lines.first == "#EXTM3U" else { throw URLError(.cannotParseResponse) }

        let baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: true)
        var usesQuery = false
        var variables: [String: String] = [:]
        var found: Set<Int> = []
        var parsed: [Entry] = []
        var pendingVariant: (tag: String, resolution: Int?)?

        for rawLine in lines {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if !line.hasPrefix("#") {
                guard let variant = pendingVariant else { throw URLError(.cannotParseResponse) }
                pendingVariant = nil
                let uri = try Self.resolveURI(line, against: baseURL, variables: variables)
                guard let url = URL(string: uri, encodingInvalidCharacters: false),
                      url.scheme?.lowercased() == "https", url.host != nil else { continue }
                if let resolution = variant.resolution { found.insert(resolution) }
                parsed.append(Entry(text: variant.tag + "\n" + uri, resolution: variant.resolution))
                continue
            }

            let tag = line.prefix { $0 != ":" }
            let attributes = Self.attributes(in: line)
            switch tag {
            case "#EXT-X-STREAM-INF":
                guard pendingVariant == nil else { throw URLError(.cannotParseResponse) }
                pendingVariant = (line, Self.resolution(from: attributes["RESOLUTION"]))
                continue
            case "#EXT-X-CONTENT-STEERING":
                // A steering manifest can replace signed variant and rendition URLs.
                continue
            case "#EXT-X-DEFINE":
                if let parameter = attributes["QUERYPARAM"] {
                    guard let value = baseComponents?.queryItems?.first(where: { $0.name == parameter })?.value else {
                        throw URLError(.cannotParseResponse)
                    }
                    variables[String(parameter)] = value
                    usesQuery = true
                } else if let name = attributes["NAME"], let value = attributes["VALUE"] {
                    variables[String(name)] = try Self.expandVariables(in: String(value), using: variables)
                }
            default:
                break
            }

            let resolution: Int?
            if tag == "#EXT-X-I-FRAME-STREAM-INF" {
                guard let size = Self.resolution(from: attributes["RESOLUTION"]) else { continue }
                resolution = size
            } else {
                resolution = nil
            }
            if let uri = attributes["URI"] {
                let absoluteURI = try Self.resolveURI(String(uri), against: baseURL, variables: variables)
                line.replaceSubrange(uri.startIndex..<uri.endIndex, with: absoluteURI)
            }
            parsed.append(Entry(text: line, resolution: resolution))
        }

        guard pendingVariant == nil, parsed.contains(where: \.isStreamVariant) else { throw URLError(.cannotParseResponse) }
        resolutions = found.sorted(by: >)
        entries = parsed
        query = usesQuery ? baseComponents?.percentEncodedQuery : nil
    }

    fileprivate static func attributes(in line: String) -> [Substring: Substring] {
        guard line.hasPrefix("#EXT-X-"), let colon = line.firstIndex(of: ":") else { return [:] }
        let list = line[line.index(after: colon)...]
        var attributes: [Substring: Substring] = [:]
        // Quoted values can contain commas, including codec lists, names, and signed URLs.
        for match in list.matches(of: #/(?:^|,)([A-Z0-9-]+)=(?:"([^"]*)"|([^,]+))/#) {
            attributes[match.1] = match.2 ?? match.3
        }
        return attributes
    }

    private static func resolution(from dimensions: Substring?) -> Int? {
        guard let parts = dimensions?.split(separator: "x", omittingEmptySubsequences: false),
              parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]),
              width > 0, height > 0 else { return nil }
        return min(width, height)
    }

    private static func expandVariables(in value: String, using variables: [String: String]) throws -> String {
        var expanded = value
        for match in value.matches(of: #/\{\$([a-zA-Z0-9_-]+)\}/#).reversed() {
            guard let replacement = variables[String(match.1)] else { throw URLError(.cannotParseResponse) }
            expanded.replaceSubrange(match.range, with: replacement)
        }
        return expanded
    }

    fileprivate static func resolveURI(_ uri: String, against baseURL: URL, variables: [String: String]) throws -> String {
        let expanded = try expandVariables(in: uri, using: variables)
        guard !expanded.isEmpty, let reference = URL(string: expanded, encodingInvalidCharacters: false) else {
            throw URLError(.badURL)
        }
        // Preserve the original spelling and percent escapes of signed absolute URLs.
        if reference.scheme != nil { return expanded }
        guard let resolved = URL(string: expanded, relativeTo: baseURL)?.absoluteURL else {
            throw URLError(.badURL)
        }
        return resolved.absoluteString
    }
}

/// Independent probes are capped and report their own requests, not VLC's network timings.
fileprivate nonisolated enum HLSStartupRequest {
    static let log = AppLog(subsystem: "com.leshko.freetube", category: "HLSStartup")

    struct Playlist: Sendable {
        let url: URL
        let role: String
    }

    private struct Result: Sendable {
        let data: Data
        let response: HTTPURLResponse?
        let error: (any Error)?
        let connect: TimeInterval
        let firstByte: TimeInterval
        let bodyLimited: Bool
    }

    static func fetch(
        _ url: URL, attemptID: String, resource: String, role: String, limit: Int? = nil, range: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        let independent = resource != "master"
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if range, let limit { request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = independent ? 2 : 3
        configuration.timeoutIntervalForResource = independent ? 3 : 4
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let (results, continuation) = AsyncStream<Result>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let delegate = RequestDelegate(limit: limit, requiresRange: range, independent: independent, result: continuation)
        // Delegate callbacks are serialized by the session's default delegate queue.
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        let started = ContinuousClock.now
        let mode = independent ? "independentProbe" : "playback"
        let result = await withTaskCancellationHandler {
            task.resume()
            var iterator = results.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            task.cancel()
        }
        let elapsed = String(describing: started.duration(to: .now))
        if Task.isCancelled {
            log.info("""
                HLS request attempt=\(attemptID, privacy: .public) mode=\(mode, privacy: .public) role=\(role, privacy: .public) \
                resource=\(resource, privacy: .public) elapsed=\(elapsed, privacy: .public) result=cancelled
                """)
            throw CancellationError()
        }
        guard let result else { throw URLError(.unknown) }

        let error = result.error as NSError?
        let domain: String
        switch error?.domain {
        case NSURLErrorDomain: domain = "URL"
        case NSPOSIXErrorDomain: domain = "POSIX"
        case NSCocoaErrorDomain: domain = "Cocoa"
        case nil: domain = "none"
        default: domain = "other"
        }
        log.info("""
            HLS request attempt=\(attemptID, privacy: .public) mode=\(mode, privacy: .public) role=\(role, privacy: .public) resource=\(resource, privacy: .public) \
            status=\(result.response?.statusCode ?? 0, privacy: .public) elapsed=\(elapsed, privacy: .public) connect=\(result.connect, privacy: .public)s \
            firstByte=\(result.firstByte, privacy: .public)s bytes=\(result.data.count, privacy: .public) limited=\(result.bodyLimited, privacy: .public) \
            errorDomain=\(domain, privacy: .public) errorCode=\(error?.code ?? 0, privacy: .public)
            """)
        guard let response = result.response else { throw result.error ?? URLError(.badServerResponse) }
        if result.bodyLimited {
            if range { return (result.data, response) }
            throw URLError(.dataLengthExceedsMaximum)
        }
        if let error = result.error { throw error }
        return (result.data, response)
    }

    static func probe(_ playlist: Playlist, attemptID: String) async {
        guard isProbeURL(playlist.url), !Task.isCancelled,
              let (data, response) = try? await fetch(
                  playlist.url, attemptID: attemptID, resource: "childPlaylist", role: playlist.role, limit: 256 * 1024
              ),
              (200..<300).contains(response.statusCode),
              let baseURL = response.url, let text = String(data: data, encoding: .utf8) else { return }
        let resources = firstSegment(in: text, baseURL: baseURL)
        if resources.isEmpty {
            log.info("HLS request attempt=\(attemptID, privacy: .public) mode=independentProbe role=\(playlist.role, privacy: .public) result=ambiguousFirstSegment")
        }
        for (resource, url) in resources {
            guard !Task.isCancelled else { return }
            _ = try? await fetch(url, attemptID: attemptID, resource: resource, role: playlist.role, limit: 1024, range: true)
        }
    }

    private static func firstSegment(in text: String, baseURL: URL) -> [(String, URL)] {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first == "#EXTM3U" else { return [] }
        var mapURL: URL?
        var expectsSegment = false
        for line in lines.dropFirst() {
            let tag = line.prefix { $0 != ":" }
            switch tag {
            case "#EXT-X-DEFINE", "#EXT-X-BYTERANGE", "#EXT-X-GAP", "#EXT-X-STREAM-INF":
                return []
            case "#EXT-X-KEY":
                guard HLSResolutionPlaylist.attributes(in: line)["METHOD"] == "NONE" else { return [] }
            case "#EXT-X-MAP":
                let attributes = HLSResolutionPlaylist.attributes(in: line)
                guard attributes["BYTERANGE"] == nil, let uri = attributes["URI"],
                      let url = resolve(String(uri), baseURL: baseURL) else { return [] }
                mapURL = url
            case "#EXTINF":
                expectsSegment = true
            default:
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                guard expectsSegment, let url = resolve(line, baseURL: baseURL) else { return [] }
                let initSegment = mapURL.map { [("initSegment", $0)] } ?? []
                return initSegment + [("firstListedSegment", url)]
            }
        }
        return []
    }

    private static func resolve(_ value: String, baseURL: URL) -> URL? {
        guard let uri = try? HLSResolutionPlaylist.resolveURI(value, against: baseURL, variables: [:]),
              let url = URL(string: uri, encodingInvalidCharacters: false), isProbeURL(url) else { return nil }
        return url
    }

    private static func isProbeURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return false }
        return host == "googlevideo.com" || host.hasSuffix(".googlevideo.com")
    }

    private final class RequestDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int?
        private let requiresRange: Bool
        private let independent: Bool
        private let result: AsyncStream<Result>.Continuation
        private var data = Data()
        private var response: HTTPURLResponse?
        private var connect: TimeInterval = -1
        private var firstByte: TimeInterval = -1
        private var bodyLimited = false
        private var redirected = false

        init(limit: Int?, requiresRange: Bool, independent: Bool, result: AsyncStream<Result>.Continuation) {
            self.limit = limit
            self.requiresRange = requiresRange
            self.independent = independent
            self.result = result
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url, !independent || (!redirected && HLSStartupRequest.isProbeURL(url)) else {
                completionHandler(nil)
                return
            }
            redirected = true
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            self.response = response as? HTTPURLResponse
            // Refuse an ignored Range response before receiving its potentially large body.
            if (requiresRange && self.response?.statusCode != 206)
                || limit.map({ response.expectedContentLength > Int64($0) }) == true {
                bodyLimited = true
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if let limit, data.count > limit - self.data.count {
                self.data.append(data.prefix(limit - self.data.count))
                bodyLimited = true
                dataTask.cancel()
            } else {
                self.data.append(data)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let transaction = metrics.transactionMetrics.last else { return }
            if let start = transaction.connectStartDate, let end = transaction.connectEndDate {
                connect = end.timeIntervalSince(start)
            }
            if let start = transaction.requestStartDate, let end = transaction.responseStartDate {
                firstByte = end.timeIntervalSince(start)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            result.yield(.init(
                data: data, response: response, error: error, connect: connect, firstByte: firstByte, bodyLimited: bodyLimited
            ))
            result.finish()
        }
    }
}

/// Serves one in-memory master. AVPlayer loads the referenced HTTPS playlists and media directly.
nonisolated final class HLSResolutionResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let url: URL
    private let data: Data

    fileprivate init(url: URL, data: Data) {
        self.url = url
        self.data = data
        super.init()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url == url else { return false }

        if let content = loadingRequest.contentInformationRequest {
            let contentType = UTType.m3uPlaylist.identifier
            if content.allowedContentTypes?.contains(contentType) != false {
                content.contentType = contentType
            }
            content.contentLength = Int64(data.count)
            content.isByteRangeAccessSupported = true
        }
        if let request = loadingRequest.dataRequest {
            let requestedOffset = request.requestedOffset
            let offset = max(request.currentOffset, requestedOffset)
            guard requestedOffset >= 0, let start = Int(exactly: offset), start <= data.count else {
                loadingRequest.finishLoading(with: URLError(.badServerResponse))
                return true
            }
            let available = data.count - start
            let length = request.requestsAllDataToEndOfResource
                ? available
                : min(max(0, request.requestedLength - (start - Int(requestedOffset))), available)
            if length > 0 {
                request.respond(with: data.subdata(in: start..<(start + length)))
            }
        }
        loadingRequest.finishLoading()
        return true
    }
}

nonisolated enum YouTubeMediaDiagnostics {
    static func codec(in descriptions: [CMFormatDescription]) -> String? {
        let codes = Set(descriptions.map { CMFormatDescriptionGetMediaSubType($0) })
        guard codes.count == 1, let code = codes.first, code != 0 else { return nil }
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        guard bytes.allSatisfy({ (32...126).contains($0) }) else { return String(format: "0x%08x", code) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    static func itag(in url: URL?) -> Int? {
        guard let url, let host = url.host?.lowercased(),
              host == "googlevideo.com" || host.hasSuffix(".googlevideo.com") else { return nil }
        let queryItag = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "itag" })?.value
        let components = url.pathComponents
        let pathItag = components.firstIndex(of: "itag").flatMap { components.dropFirst($0 + 1).first }
        guard let value = queryItag ?? pathItag, let itag = Int(value), itag > 0 else { return nil }
        return itag
    }
}
