import Foundation
import Observation

@available(iOS 17.0, *)
@Observable
@MainActor
final class AccountThumbnailProgress {
    static let shared = AccountThumbnailProgress()

    private let history: any HistoryServicing
    private var fractions: [String: Double] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var nextRefreshAt = Date.distantPast

    init(history: any HistoryServicing = HistoryService()) {
        self.history = history
    }

    func fraction(for videoID: String) -> Double? {
        fractions[videoID]
    }

    func refreshIfNeeded() {
        guard case .loggedIn = AuthState.shared.status, !YouTubeKitClient.shared.cookies.isEmpty,
              refreshTask == nil, Date.now >= nextRefreshAt else { return }

        refreshTask = Task {
            defer { if !Task.isCancelled { refreshTask = nil } }
            do {
                let first = try await history.fetch()
                try Task.checkCancellation()
                var updated = Self.index(first.items)
                if fractions.isEmpty { fractions = updated }

                var refreshInterval: TimeInterval = 300
                if let token = first.continuationToken {
                    let second = try? await history.fetchMore(continuation: token)
                    try Task.checkCancellation()
                    if let second {
                        updated.merge(Self.index(second.items)) { recent, _ in recent }
                    } else {
                        refreshInterval = 60
                    }
                }
                fractions = updated
                nextRefreshAt = .now.addingTimeInterval(refreshInterval)
            } catch {
                if !Task.isCancelled { nextRefreshAt = .now.addingTimeInterval(60) }
            }
        }
    }

    func reset() {
        refreshTask?.cancel()
        refreshTask = nil
        nextRefreshAt = .distantPast
        fractions = [:]
    }

    private static func index(_ items: [YouTubeHistoryItem]) -> [String: Double] {
        var indexed: [String: Double] = [:]
        for item in items {
            guard indexed[item.video.id] == nil, !item.video.isLive,
                  let duration = item.video.duration, duration.isFinite, duration > 0,
                  item.startAt.isFinite, item.startAt > 0 else { continue }
            indexed[item.video.id] = min(item.startAt / duration, 1)
        }
        return indexed
    }
}
