import Foundation
import OSLog
import YouTubeKit

struct YouTubeHistoryItem: Identifiable, Sendable {
    let id: UUID
    let video: Video
    let startAt: TimeInterval
    let suppressToken: String?

    nonisolated init(_ video: YTVideo, suppressToken: String?) {
        id = UUID()
        self.video = Mappers.video(from: video)
        startAt = TimeInterval(video.startTime ?? 0)
        self.suppressToken = suppressToken?.isEmpty == false ? suppressToken : nil
    }
}

struct WatchHistoryPage: Sendable {
    let items: [YouTubeHistoryItem]
    let continuationToken: String?
}

protocol HistoryServicing: Sendable {
    func fetch() async throws -> WatchHistoryPage
    func fetchMore(continuation: String) async throws -> WatchHistoryPage
    func remove(suppressToken: String) async throws
}

private enum HistoryRemovalError: LocalizedError {
    case rejected

    var errorDescription: String? {
        String(localized: "YouTube couldn’t remove this item from watch history.")
    }
}

/// Wraps `HistoryResponse` (groups videos by date) and `RemoveVideoFromHistroryResponse`. The
/// raw response splits videos into `HistoryBlock`s keyed by a localized date string; we flatten
/// them into a single list here. Day groupings are still available in the response if a
/// future UI needs them, but the current `HistoryScreen` just shows a flat list.
final class HistoryService: HistoryServicing {
    private let client: YouTubeKitClient
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "HistoryService")

    nonisolated init(client: YouTubeKitClient = .shared) {
        self.client = client
    }

    @available(iOS 17.0, *)
    @MainActor
    func resumePosition(for video: Video) async -> TimeInterval? {
        guard !Task.isCancelled, case .loggedIn = AuthState.shared.status else { return nil }
        let cookies = client.cookies
        guard !cookies.isEmpty else { return nil }

        // YouTubeKit's callback-based request can outlive cancellation. Let playback
        // continue when the deadline wins, even if the request has not returned yet.
        let (positions, continuation) = AsyncStream<TimeInterval?>.makeStream()
        let lookup = Task {
            let position = try? await findResumePosition(for: video, cookies: cookies)
            if !Task.isCancelled { continuation.yield(position) }
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { continuation.finish() }
        }
        defer {
            lookup.cancel()
            deadline.cancel()
            continuation.finish()
        }

        var iterator = positions.makeAsyncIterator()
        let position = await iterator.next() ?? nil
        guard !Task.isCancelled, case .loggedIn = AuthState.shared.status, client.cookies == cookies else { return nil }
        return position
    }

    private func findResumePosition(for video: Video, cookies: String) async throws -> TimeInterval? {
        var page = try await fetch()
        try Task.checkCancellation()
        guard client.cookies == cookies else { return nil }

        if !page.items.contains(where: { $0.video.id == video.id }), let token = page.continuationToken {
            page = try await fetchMore(continuation: token)
            try Task.checkCancellation()
        }

        guard let item = page.items.first(where: { $0.video.id == video.id }),
              item.startAt > 0,
              (item.video.duration.map { $0 <= 0 || item.startAt < $0 } ?? true),
              (video.duration.map { $0 <= 0 || item.startAt < $0 } ?? true) else { return nil }
        return item.startAt
    }

    func fetch() async throws -> WatchHistoryPage {
        if #available(iOS 17.0, *) {
            await WatchHistorySyncService.shared.waitForPendingProgress()
        }
        try Task.checkCancellation()
        log.info("Fetching watch history")
        let model: YouTubeModel
        #if DEBUG
        let probe = HistoryResponseProbe()
        model = YouTubeModel()
        model.selectedLocale = client.model.selectedLocale
        model.cookies = client.model.cookies
        model.alwaysUseCookies = client.model.alwaysUseCookies
        model.visitorData = client.model.visitorData
        model.customHeaders[.historyHeaders] = client.model.getHeaders(forType: .historyHeaders)
        model.logger = probe
        var parsedMatch: Bool?
        defer {
            let raw = probe.rawMatch.map { String($0) } ?? "unavailable"
            let parsed = parsedMatch.map { String($0) } ?? "unavailable"
            log.info("History probe first page raw=\(raw, privacy: .public) parsed=\(parsed, privacy: .public)")
        }
        #else
        model = client.model
        #endif

        let response: HistoryResponse
        do {
            response = try await HistoryResponse.sendThrowingRequest(
                youtubeModel: model,
                data: [:]
            )
        } catch {
            log.error("HistoryResponse failed: \(String(describing: error), privacy: .public)")
            throw YouTubeServiceError.network(error)
        }
        guard !response.isDisconnected else {
            throw YouTubeServiceError.notAuthenticated
        }
        let items = flatten(response.results)
        #if DEBUG
        parsedMatch = items.contains { $0.video.id == HistoryResponseProbe.videoID }
        #endif
        return WatchHistoryPage(items: items, continuationToken: response.continuationToken)
    }

    func fetchMore(continuation: String) async throws -> WatchHistoryPage {
        let response: HistoryResponse.Continuation
        do {
            response = try await HistoryResponse.Continuation.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.continuation: continuation]
            )
        } catch {
            throw YouTubeServiceError.network(error)
        }
        guard !response.isDisconnected else {
            throw YouTubeServiceError.notAuthenticated
        }
        return WatchHistoryPage(
            items: flatten(response.results),
            continuationToken: response.continuationToken
        )
    }

    func remove(suppressToken: String) async throws {
        guard !client.cookies.isEmpty else { throw YouTubeServiceError.notAuthenticated }

        let response: RemoveVideoFromHistroryResponse
        do {
            response = try await RemoveVideoFromHistroryResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.movingVideoId: suppressToken]
            )
        } catch {
            throw YouTubeServiceError.network(error)
        }
        guard !response.isDisconnected else { throw YouTubeServiceError.notAuthenticated }
        guard response.success else { throw HistoryRemovalError.rejected }
    }

    /// Flattens `HistoryBlock` groups into a single list, preserving the response's
    /// newest-first ordering of videos and Shorts.
    private func flatten(_ blocks: [HistoryResponse.HistoryBlock]) -> [YouTubeHistoryItem] {
        var out: [YouTubeHistoryItem] = []
        for block in blocks {
            for entry in block.contentsArray {
                switch entry {
                case let video as HistoryResponse.HistoryBlock.VideoWithToken:
                    out.append(YouTubeHistoryItem(video.video, suppressToken: video.suppressToken))
                case let group as HistoryResponse.HistoryBlock.ShortsBlock:
                    for (index, short) in group.shorts.enumerated() {
                        let token = group.suppressTokens.indices.contains(index) ? group.suppressTokens[index] : nil
                        out.append(YouTubeHistoryItem(short, suppressToken: token))
                    }
                default:
                    break
                }
            }
        }
        return out
    }
}

#if DEBUG
/// Captures one match from the History request without retaining request or response data.
private nonisolated final class HistoryResponseProbe: RequestsLogger, @unchecked Sendable {
    static let videoID = "LXPQE8cnhXU"
    private static let quotedVideoID = Data("\"\(videoID)\"".utf8)

    var logs: [any GenericRequestLog] = []
    var isLogging = true
    var maximumCacheSize: Int? = 0
    var loggedTypes: [any YouTubeResponse.Type]?

    private let lock = NSLock()
    private var match: Bool?

    var rawMatch: Bool? { lock.withLock { match } }

    func addLog(_ log: any GenericRequestLog) {
        let containsID = log.responseData.map { $0.range(of: Self.quotedVideoID) != nil }
        lock.withLock { match = containsID }
    }
}
#endif
