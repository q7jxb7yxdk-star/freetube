import SwiftUI
import SwiftData
import UIKit

/// Hosts the YouTube and Music search modes, their home feeds, and shared search history.
@available(iOS 17.0, *)
struct HomeScreen: View {
    @State private var model = HomeViewModel()
    @State private var searchModel = SearchViewModel()
    @FocusState private var searchFieldFocused: Bool
    @State private var nativeSearchPresented = false
    @State private var queryAtFocus: String?
    @Environment(PlayerStateManager.self) private var player
    @Environment(\.modelContext) private var modelContext

    @Query(sort: \SearchHistoryEntry.searchedAt, order: .reverse) private var history: [SearchHistoryEntry]

    private var searchPrompt: String {
        searchModel.mode == .music ? String(localized: "Search YouTube Music") : "Search YouTube"
    }

    private var isSearchFieldFocused: Bool {
        if MacIntegration.isRunningOnMac { return searchFieldFocused }
        if #available(iOS 18.0, *) { return searchFieldFocused }
        return nativeSearchPresented
    }

    private var showsRecentSearches: Bool {
        guard isSearchFieldFocused, let queryAtFocus else { return false }
        return searchModel.query == queryAtFocus
            || searchModel.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isSearchActive: Bool {
        !searchModel.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || searchModel.results != nil
            || !searchModel.suggestions.isEmpty
            || searchModel.isLoading
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Search source", selection: $searchModel.mode) {
                    Text(verbatim: "YouTube").tag(SearchViewModel.Mode.youtube)
                    Text("Music").tag(SearchViewModel.Mode.music)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)

                if MacIntegration.isRunningOnMac {
                    MacInlineSearchField(query: $searchModel.query, isFocused: $searchFieldFocused, prompt: searchPrompt) {
                        Task { await runSearch() }
                    }
                }

                if UIDevice.current.userInterfaceIdiom == .pad && !MacIntegration.isRunningOnMac {
                    GeometryReader { geometry in
                        let isLandscape = geometry.size.width > geometry.size.height
                        tabContent(videoColumnCount: isLandscape ? 3 : 2)
                    }
                } else {
                    tabContent(videoColumnCount: 1)
                }
            }
            .navigationTitle("Search")
            .toolbarTitleDisplayMode(.inlineLarge)
            .modifier(ConditionalSearchable(
                text: $searchModel.query,
                isPresented: $nativeSearchPresented,
                isFocused: $searchFieldFocused,
                enabled: !MacIntegration.isRunningOnMac,
                prompt: searchPrompt
            ))
            .onSubmit(of: .search) {
                Task { await runSearch() }
            }
            .onChange(of: isSearchFieldFocused) { _, focused in
                queryAtFocus = focused ? searchModel.query : nil
            }
            .onChange(of: searchModel.query) { oldValue, newValue in
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchModel.clearResults()
                    if isSearchFieldFocused { queryAtFocus = newValue }
                } else if isSearchFieldFocused && queryAtFocus == nil {
                    queryAtFocus = oldValue
                }
            }
            .refreshable {
                if isSearchActive || searchModel.mode == .music {
                    await searchModel.submit()
                } else {
                    await model.refresh()
                }
            }
            .task {
                if model.sections.isEmpty { await model.load() }
            }
            // Reload the home feed whenever the auth status flips. After sign-in the
            // YouTubeModel has cookies attached, so `HomeScreenResponse` returns the user's
            // personalized feed (subscriptions, watch history hints, etc.) instead of the
            // anonymous discovery grid.
            .onChange(of: AuthState.shared.status, initial: false) { _, _ in
                Task { await model.refresh() }
            }
            .errorToast($model.errorState)
        }
    }

    @ViewBuilder
    private func tabContent(videoColumnCount: Int) -> some View {
        if showsRecentSearches && !history.isEmpty {
            recentSearches
        } else if isSearchActive || searchModel.mode == .music {
            SearchContent(
                model: searchModel,
                videoColumnCount: videoColumnCount,
                showsSuggestions: isSearchFieldFocused && queryAtFocus != nil && !showsRecentSearches
            ) {
                Task { await runSearch() }
            }
        } else {
            homeFeed(videoColumnCount: videoColumnCount)
        }
    }

    @ViewBuilder
    private func homeFeed(videoColumnCount: Int) -> some View {
        List {
            if model.sections.isEmpty && !model.isLoading {
                EmptyStateView(
                    systemImage: "play.rectangle.on.rectangle",
                    title: "Nothing here yet",
                    message: "Pull to refresh or sign in to see your home feed."
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            ForEach(model.sections) { section in
                if let title = section.title {
                    SectionHeader(title: title)
                        .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 0, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }

                if videoColumnCount > 1 {
                    SearchVideoGridRows(videos: section.videos, columnCount: videoColumnCount) { video in
                        loadMoreIfNeeded(for: video, in: section)
                    }
                } else {
                    ForEach(section.videos) { video in
                        VideoCard(
                            video: video,
                            onTap: { player.load(video, resumeFromLocalHistory: true) },
                            showsMoreMenu: true
                        )
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .onAppear { loadMoreIfNeeded(for: video, in: section) }
                    }
                }
            }

            if model.isLoading {
                LoadingView()
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
    }

    private func loadMoreIfNeeded(for video: Video, in section: HomeFeedSection) {
        guard section.id == model.sections.last?.id,
              section.videos.suffix(5).contains(where: { $0.id == video.id }),
              model.continuationToken != nil,
              !model.isLoading else { return }
        Task { await model.loadMore() }
    }

    private var recentSearches: some View {
        List {
            Section {
                ForEach(history) { entry in
                    HStack {
                        Button {
                            searchModel.query = entry.query
                            Task { await runSearch() }
                        } label: {
                            Label(entry.query, systemImage: "clock.arrow.circlepath")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            editSearchHistory { modelContext.delete(entry) }
                        } label: {
                            Image(systemName: "xmark.circle")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Delete search: \(entry.query)"))
                    }
                }
            } header: {
                HStack {
                    Text("Recent searches")
                    Spacer()
                    Button("Clear all", role: .destructive) {
                        editSearchHistory {
                            for entry in history { modelContext.delete(entry) }
                        }
                    }
                    .buttonStyle(.borderless)
                }
                .textCase(nil)
            }
        }
        .listStyle(.plain)
    }

    private func editSearchHistory(_ edit: () -> Void) {
        let hadPendingChanges = modelContext.hasChanges
        edit()
        do {
            try modelContext.save()
        } catch {
            if !hadPendingChanges { modelContext.rollback() }
            model.errorState = ErrorState(from: error)
        }
    }

    private func runSearch() async {
        let trimmed = searchModel.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        queryAtFocus = nil
        searchFieldFocused = false
        editSearchHistory {
            if let existing = history.first(where: { $0.query == trimmed }) {
                existing.searchedAt = .now
            } else {
                modelContext.insert(SearchHistoryEntry(query: trimmed))
            }
        }
        await searchModel.submit()
    }
}
