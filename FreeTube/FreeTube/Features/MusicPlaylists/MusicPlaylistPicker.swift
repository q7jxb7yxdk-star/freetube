import SwiftUI

/// Selects an on-device playlist for one music track.
struct MusicPlaylistPicker: View {
    let track: MusicSearchTrack
    @State private var store = MusicPlaylistStore.shared
    @State private var showingNewPlaylist = false
    @State private var name = ""
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let error = store.loadError {
                    Text(error).foregroundStyle(.secondary)
                } else {
                    Button("New Playlist", systemImage: "plus") { showingNewPlaylist = true }
                    ForEach(store.playlists) { playlist in
                        let containsTrack = playlist.tracks.contains { $0.id == track.id }
                        Button {
                            perform {
                                try store.add(track, to: playlist.id)
                                dismiss()
                            }
                        } label: {
                            HStack {
                                Text(playlist.title)
                                Spacer()
                                if containsTrack { Image(systemName: "checkmark") }
                            }
                        }
                        .disabled(containsTrack)
                    }
                }
            }
            .navigationTitle("Add to Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("New Playlist", isPresented: $showingNewPlaylist) {
                TextField("Playlist name", text: $name)
                Button("Cancel", role: .cancel) { name = "" }
                Button("Create") {
                    perform {
                        try store.create(title: name, track: track)
                        name = ""
                        dismiss()
                    }
                }
            }
            .alert("Music playlists", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = error.localizedDescription }
    }
}
