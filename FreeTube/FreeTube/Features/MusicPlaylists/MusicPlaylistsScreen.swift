import SwiftUI
import Kingfisher

struct MusicPlaylistsScreen: View {
    @State private var store = MusicPlaylistStore.shared
    @State private var showingNewPlaylist = false
    @State private var name = ""
    @State private var errorMessage: String?

    var body: some View {
        List {
            if let error = store.loadError {
                Text(error).foregroundStyle(.secondary)
            } else if store.playlists.isEmpty {
                ContentUnavailableView("No music playlists", systemImage: "music.note.list")
            } else {
                ForEach(store.playlists) { playlist in
                    NavigationLink {
                        MusicPlaylistScreen(playlistID: playlist.id)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(playlist.title)
                            Text("\(playlist.tracks.count) songs").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Music Playlists")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Playlist", systemImage: "plus") { showingNewPlaylist = true }
                    .disabled(store.loadError != nil)
            }
        }
        .alert("New Playlist", isPresented: $showingNewPlaylist) {
            TextField("Playlist name", text: $name)
            Button("Cancel", role: .cancel) { name = "" }
            Button("Create") {
                perform { try store.create(title: name) }
                name = ""
            }
        }
        .alert("Music playlists", isPresented: errorBinding) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = error.localizedDescription }
    }
}

private struct MusicPlaylistScreen: View {
    let playlistID: UUID
    @State private var store = MusicPlaylistStore.shared
    @State private var errorMessage: String?
    @State private var downloadError: ErrorState?
    @State private var editMode = EditMode.inactive
    @Environment(PlayerStateManager.self) private var player

    private var playlist: MusicPlaylist? { store.playlists.first { $0.id == playlistID } }

    var body: some View {
        Group {
            if let playlist {
                List {
                    if playlist.tracks.isEmpty {
                        ContentUnavailableView("No songs in this playlist", systemImage: "music.note")
                    } else {
                        Button("Play All", systemImage: "play.fill") {
                            player.playMusicPlaylist(playlist.tracks)
                        }
                        ForEach(Array(playlist.tracks.enumerated()), id: \.element.id) { index, track in
                            songRow(track) {
                                player.playMusicPlaylist(playlist.tracks, startingAt: index)
                            }
                        }
                        .onMove { offsets, destination in
                            perform { try store.moveTracks(from: offsets, to: destination, in: playlistID) }
                        }
                    }
                }
                .navigationTitle(playlist.title)
                .toolbar { EditButton() }
            } else {
                ContentUnavailableView("Playlist unavailable", systemImage: "music.note.list")
            }
        }
        .environment(\.editMode, $editMode)
        .errorToast($downloadError)
        .alert("Music playlists", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func songRow(_ track: MusicSearchTrack, play: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Button(action: play) {
                HStack(spacing: 12) {
                    KFImage(track.thumbnailURL)
                        .thumbnail(size: CGSize(width: 44, height: 44)) {
                            Rectangle()
                                .fill(.quaternary)
                                .overlay {
                                    Image(systemName: "music.note")
                                        .foregroundStyle(.secondary)
                                }
                        }
                        .resizable()
                        .scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(.rect(cornerRadius: 6))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading) {
                        Text(track.title)
                        if !track.artist.isEmpty {
                            Text(track.artist).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !editMode.isEditing {
                Menu {
                    MusicDownloadMenuButton(track: track) { downloadError = $0 }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("More Actions"))
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = error.localizedDescription }
    }
}
