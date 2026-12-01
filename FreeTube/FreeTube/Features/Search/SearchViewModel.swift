import Foundation
import Observation
import OSLog

@available(iOS 17.0, *)
@Observable
@MainActor
final class SearchViewModel {
    enum Mode: Hashable { case youtube, music }
    enum MusicSearchFailure {
        case restrictedSearch
        case unreadableResults
        case requestFailed(String)
    }

    var mode: Mode = .youtube {
        didSet {
            guard mode != oldValue else { return }
            clearResults()
            if mode == .youtube { scheduleAutocomplete() }
        }
    }
    var query: String = "" {
        didSet { scheduleAutocomplete() }
    }
    private(set) var suggestions: [SearchSuggestion] = []
    private(set) var results: SearchResult?
    private(set) var musicResults: [MusicSearchTrack]?
    private(set) var musicSearchFailure: MusicSearchFailure?
    private(set) var isLoading: Bool = false
    var errorState: ErrorState?

    private let service: any SearchServicing
    private let musicService = MusicSearchService()
    private let preferences = UserPreferences()
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "SearchViewModel")

    private var autocompleteTask: Task<Void, Never>?
    private var resultsRequest = UUID()

    init(service: any SearchServicing = SearchService()) {
        self.service = service
    }

    /// Drops the previous search's results + suggestions so the embedding view can fall
    /// back to its non-search state. Called when the search field is cleared.
    func clearResults() {
        resultsRequest = UUID()
        results = nil
        musicResults = nil
        musicSearchFailure = nil
        suggestions = []
        isLoading = false
        errorState = nil
        autocompleteTask?.cancel()
    }

    func submit() async {
        let searchQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !searchQuery.isEmpty else { return }
        let request = UUID()
        resultsRequest = request
        isLoading = true
        defer { if resultsRequest == request { isLoading = false } }
        do {
            switch mode {
            case .youtube:
                let result = try await service.search(query: searchQuery, restricted: preferences.restrictedSearchMode)
                guard resultsRequest == request, !Task.isCancelled else { return }
                results = result
            case .music:
                musicResults = nil
                musicSearchFailure = nil
                if preferences.restrictedSearchMode {
                    musicSearchFailure = .restrictedSearch
                    return
                }
                let tracks = try await musicService.search(query: searchQuery)
                guard resultsRequest == request, !Task.isCancelled,
                      query.trimmingCharacters(in: .whitespacesAndNewlines) == searchQuery else { return }
                musicResults = tracks
            }
            autocompleteTask?.cancel()
            suggestions = []
        } catch {
            guard resultsRequest == request, !Task.isCancelled else { return }
            if mode == .music {
                if let searchError = error as? MusicSearchService.SearchError, case .invalidResponse = searchError {
                    musicSearchFailure = .unreadableResults
                } else {
                    musicSearchFailure = .requestFailed(ErrorState(from: error).message)
                }
            } else {
                errorState = ErrorState(from: error)
            }
        }
    }

    func loadMore() async {
        guard mode == .youtube, let token = results?.continuationToken, !isLoading else { return }
        let request = resultsRequest
        isLoading = true
        defer { if resultsRequest == request { isLoading = false } }
        do {
            let next = try await service.fetchMore(continuation: token)
            guard resultsRequest == request, !Task.isCancelled else { return }
            let mergedVideos = (results?.videos ?? []) + next.videos
            let mergedChannels = (results?.channels ?? []) + next.channels
            let mergedPlaylists = (results?.playlists ?? []) + next.playlists
            results = SearchResult(
                videos: mergedVideos,
                channels: mergedChannels,
                playlists: mergedPlaylists,
                continuationToken: next.continuationToken
            )
        } catch {
            guard resultsRequest == request, !Task.isCancelled else { return }
            errorState = ErrorState(from: error)
        }
    }

    private func scheduleAutocomplete() {
        autocompleteTask?.cancel()
        guard mode == .youtube else {
            clearResults()
            return
        }
        let snapshot = query
        autocompleteTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.runAutocomplete(snapshot)
        }
    }

    private func runAutocomplete(_ q: String) async {
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else {
            suggestions = []
            return
        }
        do {
            let entries = try await service.autocomplete(query: q)
            guard !Task.isCancelled, mode == .youtube, query == q else { return }
            suggestions = entries
        } catch {
            // Autocomplete failures are silent.
            log.debug("Autocomplete failed: \(String(describing: error), privacy: .public)")
        }
    }
}
