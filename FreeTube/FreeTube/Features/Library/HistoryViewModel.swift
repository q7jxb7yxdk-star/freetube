import Foundation
import Observation

@available(iOS 17.0, *)
@Observable
@MainActor
final class HistoryViewModel {
    private(set) var items: [YouTubeHistoryItem] = []
    private(set) var isLoading: Bool = false
    /// Separate flag for "load more in progress" so the row-level prefetch trigger can avoid
    /// firing duplicate continuation requests while the previous page is still en route.
    private(set) var isLoadingMore: Bool = false
    /// Continuation token from the most recent response. Nil → no more pages, the list is done.
    private(set) var continuationToken: String?
    var errorState: ErrorState?

    private let service: any HistoryServicing
    private var refreshID = UUID()
    private var removalRequests = Set<String>()
    private var removedTokens = Set<String>()

    init(service: any HistoryServicing = HistoryService()) {
        self.service = service
    }

    func load() async {
        guard !Task.isCancelled else { return }
        let requestID = UUID()
        refreshID = requestID
        let removalsBeforeRefresh = removedTokens
        isLoading = true
        defer {
            if refreshID == requestID { isLoading = false }
        }
        do {
            let page = try await service.fetch()
            guard !Task.isCancelled, refreshID == requestID else { return }
            // A new fetch can include a video watched again after an earlier deletion.
            removedTokens.subtract(removalsBeforeRefresh)
            items = excludingRemovedItems(page.items)
            continuationToken = page.continuationToken
        } catch {
            guard !Task.isCancelled, refreshID == requestID else { return }
            errorState = ErrorState(from: error)
        }
    }

    /// True when more pages remain AND we're not already fetching one. The screen reads this
    /// from its row `.onAppear` to decide whether to trigger another `loadMore`.
    var canLoadMore: Bool {
        continuationToken != nil && !isLoadingMore && !isLoading
    }

    /// Appends the next history page. Dedupes concurrent callers via `isLoadingMore`.
    func loadMore() async {
        guard let token = continuationToken, canLoadMore, !Task.isCancelled else { return }
        let requestID = refreshID
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await service.fetchMore(continuation: token)
            guard !Task.isCancelled, refreshID == requestID else { return }
            items.append(contentsOf: excludingRemovedItems(page.items))
            continuationToken = page.continuationToken
        } catch {
            guard !Task.isCancelled, refreshID == requestID else { return }
            errorState = ErrorState(from: error)
        }
    }

    func remove(_ item: YouTubeHistoryItem) async {
        guard items.contains(where: { $0.id == item.id }) else { return }
        guard let token = item.suppressToken else {
            errorState = ErrorState(message: String(localized: "YouTube didn’t provide a way to remove this item from watch history."))
            return
        }
        guard removalRequests.insert(token).inserted else { return }
        defer { removalRequests.remove(token) }
        do {
            try await service.remove(suppressToken: token)
            removedTokens.insert(token)
            items.removeAll { $0.suppressToken == token }
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    private func excludingRemovedItems(_ pageItems: [YouTubeHistoryItem]) -> [YouTubeHistoryItem] {
        // A refresh or continuation started before the deletion may still return that record.
        pageItems.filter { item in
            guard let token = item.suppressToken else { return true }
            return !removedTokens.contains(token)
        }
    }
}
