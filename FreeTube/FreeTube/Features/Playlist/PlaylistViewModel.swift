import Foundation
import Observation

@available(iOS 17.0, *)
@Observable
@MainActor
final class PlaylistViewModel {
    enum MoveDirection: Int {
        case up = -1
        case down = 1
    }

    let playlistID: String
    private(set) var details: PlaylistDetails?
    private(set) var isLoading: Bool = false
    /// Separate flag so the row-level prefetch trigger doesn't fire while a previous
    /// `loadMore` is still in flight.
    private(set) var isLoadingMore: Bool = false
    private(set) var isEditing = false
    private(set) var needsReloadAfterEdit = false
    var errorState: ErrorState?

    private let service: any PlaylistServicing

    init(playlistID: String, service: any PlaylistServicing = PlaylistService()) {
        self.playlistID = playlistID
        self.service = service
    }

    func load() async {
        guard !isLoading, !isLoadingMore, !isEditing else { return }
        isLoading = true
        defer { isLoading = false }
        let minimumCount = needsReloadAfterEdit ? details?.videos.count ?? 0 : 0
        do {
            try await reload(minimumCount: minimumCount)
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    var isWatchLater: Bool {
        playlistID == "VLWL" || playlistID == "WL"
    }

    var canEdit: Bool {
        guard isWatchLater, case .loggedIn = AuthState.shared.status else { return false }
        return !isLoading && !isLoadingMore && !isEditing && !needsReloadAfterEdit
    }

    /// True when the current page has a continuation token and no fetch is in flight.
    var canLoadMore: Bool {
        details?.continuationToken != nil && !isLoadingMore && !isLoading
            && !isEditing && !needsReloadAfterEdit
    }

    /// Appends the next page of videos from the playlist's continuation. Replaces `details`
    /// with a new value (so `@Observable` notices), preserving the playlist header and the
    /// already-loaded videos.
    func loadMore() async {
        guard canLoadMore, let current = details, let token = current.continuationToken else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await service.fetchMore(continuation: token)
            details = current.appending(page)
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func canMove(at index: Int, in direction: MoveDirection) -> Bool {
        canEdit && moveIDs(at: index, in: direction) != nil
    }

    func move(_ video: Video, at index: Int, in direction: MoveDirection) async {
        guard canEdit, let details, details.videos.indices.contains(index),
              details.videos[index].id == video.id,
              let ids = moveIDs(at: index, in: direction) else { return }

        await edit(minimumCount: details.videos.count) {
            try await service.move(playlistVideoID: ids.moving, after: ids.predecessor, in: playlistID)
        }
    }

    func remove(_ video: Video) async {
        guard canEdit, let details, details.videos.contains(where: { $0.id == video.id }) else { return }
        await edit(minimumCount: details.videos.count - 1) {
            try await service.removeVideo(byID: video.id, from: playlistID)
        }
    }

    private func moveIDs(at index: Int, in direction: MoveDirection) -> (moving: String, predecessor: String)? {
        // Either direction swaps two adjacent entries. Moving the earlier entry
        // after the later one also works for a swap involving the first row.
        let neighbor = index + direction.rawValue
        let earlier = min(index, neighbor)
        let later = max(index, neighbor)
        guard let ids = details?.playlistVideoIDs, ids.indices.contains(earlier), ids.indices.contains(later),
              let moving = ids[earlier], let predecessor = ids[later],
              !moving.isEmpty, !predecessor.isEmpty, moving != predecessor else { return nil }
        return (moving, predecessor)
    }

    private func edit(minimumCount: Int, _ action: () async throws -> Void) async {
        isEditing = true
        defer { isEditing = false }
        errorState = nil
        do {
            try await action()
            needsReloadAfterEdit = true
            try await reload(minimumCount: minimumCount)
        } catch {
            errorState = needsReloadAfterEdit
                ? ErrorState(message: String(localized: "Watch later was updated. Reload the list to see the changes."))
                : ErrorState(from: error)
        }
    }

    private func reload(minimumCount: Int) async throws {
        var current = try await service.fetchPlaylist(id: playlistID)
        defer {
            details = current
            needsReloadAfterEdit = false
        }

        // Reload the visible range with fresh continuation tokens after an edit.
        var requestedTokens = Set<String>()
        while current.videos.count < minimumCount,
              let token = current.continuationToken,
              requestedTokens.insert(token).inserted {
            let page = try await service.fetchMore(continuation: token)
            current = current.appending(page)
        }
    }
}
