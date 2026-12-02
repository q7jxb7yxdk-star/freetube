import Kingfisher
import SwiftUI

/// Shows the sections returned by YouTube Music when no search is active.
struct MusicHomeScreen: View {
    @Environment(PlayerStateManager.self) private var player
    @AppStorage("restrictedSearchMode") private var restrictedSearchMode = false
    @State private var sections: [MusicHomeSection] = []
    @State private var loadedAuth: AuthState.Status?
    @State private var isLoading = false
    @State private var loadError = false
    @State private var request = UUID()
    @State private var retry = 0
    @State private var playlistTrack: MusicSearchTrack?
    @State private var errorState: ErrorState?

    private struct LoadKey: Equatable {
        let restricted: Bool
        let auth: AuthState.Status
        let retry: Int
    }

    var body: some View {
        let visibleSections = loadedAuth == AuthState.shared.status ? sections : []
        Group {
            if restrictedSearchMode {
                ContentUnavailableView("Music recommendations are unavailable in Restricted search mode.", systemImage: "lock")
            } else if isLoading && visibleSections.isEmpty {
                LoadingView()
            } else if loadError && visibleSections.isEmpty {
                ContentUnavailableView {
                    Label("Could not load music recommendations", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try Again") { retry += 1 }
                }
            } else if visibleSections.isEmpty {
                ContentUnavailableView("No music recommendations", systemImage: "music.note")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if loadError {
                            Button("Could not refresh recommendations. Try Again") { retry += 1 }
                                .font(.subheadline)
                                .padding(.horizontal)
                        }
                        ForEach(visibleSections) { section in
                            sectionView(section)
                        }
                    }
                    .padding(.vertical)
                }
                .refreshable { await load() }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .task(id: LoadKey(restricted: restrictedSearchMode, auth: AuthState.shared.status, retry: retry)) {
            if restrictedSearchMode {
                request = UUID()
                sections = []
                loadedAuth = nil
                isLoading = false
                loadError = false
            } else {
                await load()
            }
        }
        .sheet(item: $playlistTrack) { track in
            MusicPlaylistPicker(track: track)
        }
        .errorToast($errorState)
    }

    private func sectionView(_ section: MusicHomeSection) -> some View {
        let tracks = section.items.compactMap { item -> MusicSearchTrack? in
            if case .song(let track) = item.destination { return track }
            return nil
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: section.title).font(.title3.bold())
                Spacer()
                if !tracks.isEmpty {
                    Button("Play All", systemImage: "play.fill") { player.playMusicPlaylist(tracks) }
                        .font(.subheadline)
                }
            }
            .padding(.horizontal)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(section.items) { item in
                        itemView(item, tracks: tracks)
                    }
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private func itemView(_ item: MusicHomeItem, tracks: [MusicSearchTrack]) -> some View {
        switch item.destination {
        case .song(let track):
            Button {
                if let index = tracks.firstIndex(where: { $0.id == track.id }) {
                    player.playMusicPlaylist(tracks, startingAt: index)
                } else {
                    player.loadMusic(track)
                }
            } label: {
                itemCard(item, symbol: "music.note")
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button { playlistTrack = track } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                }
                MusicDownloadMenuButton(track: track) { errorState = $0 }
            }
        case .video(let track):
            Button {
                player.load(Video(
                    id: track.id, title: track.title, channelID: track.artistChannelID ?? "", channelName: track.artist,
                    channelThumbnailURL: nil, thumbnailURL: track.thumbnailURL, duration: track.duration,
                    viewCount: nil, publishedAt: nil, descriptionSnippet: nil, isLive: false, isShort: false
                ))
            } label: {
                itemCard(item, symbol: "play.rectangle")
            }
            .buttonStyle(.plain)
        case .collection:
            NavigationLink {
                MusicHomeCollectionScreen(item: item)
            } label: {
                itemCard(item, symbol: "music.note.list")
            }
            .buttonStyle(.plain)
        }
    }

    private func itemCard(_ item: MusicHomeItem, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            MusicHomeArtwork(url: item.thumbnailURL, symbol: symbol, size: 148)
            Text(verbatim: item.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            if !item.subtitle.isEmpty {
                Text(verbatim: item.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(width: 148, alignment: .leading)
        .contentShape(Rectangle())
    }

    @MainActor
    private func load() async {
        guard !restrictedSearchMode, !Task.isCancelled else { return }
        let auth = AuthState.shared.status
        let current = UUID()
        request = current
        isLoading = true
        loadError = false
        defer { if request == current { isLoading = false } }
        do {
            let loaded = try await MusicHomeService().loadHome()
            guard request == current, auth == AuthState.shared.status, !Task.isCancelled, !restrictedSearchMode else { return }
            sections = loaded
            loadedAuth = auth
        } catch {
            guard request == current, auth == AuthState.shared.status, !Task.isCancelled, !restrictedSearchMode else { return }
            loadError = true
        }
    }
}

private struct MusicHomeCollectionScreen: View {
    let item: MusicHomeItem
    @Environment(PlayerStateManager.self) private var player
    @State private var tracks: [MusicSearchTrack] = []
    @State private var isLoading = false
    @State private var loadError = false
    @State private var playlistTrack: MusicSearchTrack?
    @State private var errorState: ErrorState?

    var body: some View {
        Group {
            if isLoading && tracks.isEmpty {
                LoadingView()
            } else if loadError && tracks.isEmpty {
                ContentUnavailableView {
                    Label("Could not load songs", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else if tracks.isEmpty {
                ContentUnavailableView("No songs found", systemImage: "music.note")
            } else {
                List {
                    Button("Play All", systemImage: "play.fill") { player.playMusicPlaylist(tracks) }
                    ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                        HStack {
                            Button {
                                player.playMusicPlaylist(tracks, startingAt: index)
                            } label: {
                                HStack(spacing: 12) {
                                    MusicHomeArtwork(url: track.thumbnailURL, symbol: "music.note", size: 48)
                                    VStack(alignment: .leading) {
                                        Text(verbatim: track.title).lineLimit(2)
                                        if !track.artist.isEmpty {
                                            Text(verbatim: track.artist).font(.subheadline).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Menu {
                                Button { playlistTrack = track } label: {
                                    Label("Add to Playlist", systemImage: "text.badge.plus")
                                }
                                MusicDownloadMenuButton(track: track) { errorState = $0 }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                            }
                            .accessibilityLabel(Text("More Actions"))
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(item.title)
        .task { await load() }
        .sheet(item: $playlistTrack) { track in MusicPlaylistPicker(track: track) }
        .errorToast($errorState)
    }

    @MainActor
    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        loadError = false
        defer { isLoading = false }
        do {
            let loaded = try await MusicHomeService().loadCollection(item)
            guard !Task.isCancelled else { return }
            tracks = loaded
        } catch {
            guard !Task.isCancelled else { return }
            loadError = true
        }
    }
}

private struct MusicHomeArtwork: View {
    let url: URL?
    let symbol: String
    let size: CGFloat

    var body: some View {
        KFImage(url)
            .placeholder {
                ZStack {
                    Rectangle().fill(.quaternary)
                    Image(systemName: symbol).foregroundStyle(.secondary)
                }
            }
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }
}
