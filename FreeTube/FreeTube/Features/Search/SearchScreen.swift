import SwiftUI

/// Displays search suggestions and results inside the HomeScreen search experience.
@available(iOS 17.0, *)
struct SearchContent: View {
    @Bindable var model: SearchViewModel
    let videoColumnCount: Int
    let showsSuggestions: Bool
    let onRunSearch: () -> Void
    @Environment(PlayerStateManager.self) private var player
    @State private var playlistTrack: MusicSearchTrack?

    var body: some View {
        Group {
            if model.mode == .music {
                musicContent
            } else if showsSuggestions && !model.suggestions.isEmpty {
                ScrollView {
                    SearchSuggestionList(suggestions: model.suggestions) { suggestion in
                        model.query = suggestion.text
                        onRunSearch()
                    }
                }
            } else if let results = model.results {
                resultsList(results)
            } else if model.isLoading {
                LoadingView()
            } else {
                EmptyStateView(
                    systemImage: "magnifyingglass",
                    title: "Search YouTube",
                    message: "Find videos, channels, and playlists."
                )
            }
        }
        .sheet(item: $playlistTrack) { track in
            MusicPlaylistPicker(track: track)
        }
        .errorToast($model.errorState)
    }

    @ViewBuilder
    private var musicContent: some View {
        if model.isLoading {
            LoadingView()
        } else if let failure = model.musicSearchFailure {
            switch failure {
            case .restrictedSearch:
                ContentUnavailableView("Music search is unavailable in Restricted search mode.",
                                       systemImage: "lock")
            case .unreadableResults:
                ContentUnavailableView("Could not read song results", systemImage: "exclamationmark.triangle",
                                       description: Text("YouTube Music returned a response FreeTube could not read."))
            case .requestFailed(let message):
                ContentUnavailableView("Music search failed", systemImage: "exclamationmark.triangle",
                                       description: Text(verbatim: message))
            }
        } else if let tracks = model.musicResults {
            if tracks.isEmpty {
                ContentUnavailableView("No songs found", systemImage: "music.note")
            } else {
                List(tracks) { track in
                    musicRow(track)
                }
                .listStyle(.plain)
            }
        } else {
            if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MusicHomeScreen()
            } else {
                ContentUnavailableView("Search YouTube Music", systemImage: "music.note",
                                       description: Text("Enter a song or artist, then submit your search."))
            }
        }
    }

    private func musicRow(_ track: MusicSearchTrack) -> some View {
        HStack {
            Button {
                player.loadMusic(track)
            } label: {
                Label {
                    VStack(alignment: .leading) {
                        Text(track.title)
                        if !track.artist.isEmpty {
                            Text(track.artist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } icon: {
                    Image(systemName: "music.note")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button { playlistTrack = track } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                }
                MusicDownloadMenuButton(track: track) { model.errorState = $0 }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("More Actions"))
        }
    }

    @ViewBuilder
    private func resultsList(_ results: SearchResult) -> some View {
        List {
            if !results.channels.isEmpty {
                Section("Channels") {
                    ForEach(results.channels) { channel in
                        NavigationLink {
                            ChannelScreen(channelID: channel.id)
                        } label: {
                            ChannelRow(channel: channel)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !results.playlists.isEmpty {
                Section("Playlists") {
                    ForEach(results.playlists) { playlist in
                        NavigationLink {
                            PlaylistScreen(playlistID: playlist.id)
                        } label: {
                            PlaylistRow(playlist: playlist, showsMoreMenu: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !results.videos.isEmpty {
                Section("Videos") {
                    let lookaheadIDs = Set(results.videos.suffix(5).map(\.id))
                    let loadMoreIfNeeded: (Video) -> Void = { video in
                        guard lookaheadIDs.contains(video.id),
                              results.continuationToken != nil,
                              !model.isLoading else { return }
                        Task { await model.loadMore() }
                    }
                    if videoColumnCount > 1 {
                        SearchVideoGridRows(
                            videos: results.videos,
                            columnCount: videoColumnCount,
                            onVideoAppear: loadMoreIfNeeded
                        )
                    } else {
                        ForEach(results.videos) { video in
                            VideoRow(
                                video: video,
                                onTap: { player.load(video, resumeFromLocalHistory: true) },
                                showsMoreMenu: true
                            )
                            .onAppear { loadMoreIfNeeded(video) }
                        }
                    }
                    if model.isLoading {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
    }
}

/// Each grid row is a List row so the feed and results keep their existing row recycling.
@available(iOS 17.0, *)
struct SearchVideoGridRows: View {
    let videos: [Video]
    let columnCount: Int
    let onVideoAppear: (Video) -> Void
    @Environment(PlayerStateManager.self) private var player

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columnCount)
        let rowStarts = Array(stride(from: 0, to: videos.count, by: columnCount))

        ForEach(rowStarts, id: \.self) { start in
            let end = min(start + columnCount, videos.count)
            LazyVGrid(columns: columns, spacing: 0) {
                ForEach(videos[start..<end]) { video in
                    VideoCard(
                        video: video,
                        onTap: { player.load(video, resumeFromLocalHistory: true) },
                        showsMoreMenu: true
                    )
                    .onAppear { onVideoAppear(video) }
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 12, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
    }
}

/// Inline search field used on Mac (Designed-for-iPad-on-Mac or real Catalyst). `.searchable`
/// collapses to a trailing toolbar button on Mac runtimes — awkward at desktop widths. The
/// host view embeds this above its content and skips `.searchable` via `ConditionalSearchable`.
@available(iOS 17.0, *)
struct MacInlineSearchField: View {
    @Binding var query: String
    let isFocused: FocusState<Bool>.Binding
    let prompt: String
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(prompt, text: $query)
                .focused(isFocused)
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .onSubmit(onSubmit)
            if !query.isEmpty {
                Button {
                    query = ""
                    isFocused.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.quaternary, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

/// Keeps the native search field on iOS and iPadOS.
@available(iOS 17.0, *)
struct ConditionalSearchable: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    let isFocused: FocusState<Bool>.Binding
    let enabled: Bool
    let prompt: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            if #available(iOS 18.0, *) {
                searchableContent(content).searchFocused(isFocused)
            } else {
                searchableContent(content)
            }
        } else {
            content
        }
    }

    private func searchableContent(_ content: Content) -> some View {
        content.searchable(
            text: $text,
            isPresented: $isPresented,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(prompt)
        )
    }
}
