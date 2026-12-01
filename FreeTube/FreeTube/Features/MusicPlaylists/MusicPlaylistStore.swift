import Foundation
import Observation
import SwiftUI

struct MusicPlaylist: Codable, Identifiable {
    let id: UUID
    var title: String
    var tracks: [MusicSearchTrack]
}

/// Stores local music playlists independently from YouTube account playlists.
@MainActor
@Observable
final class MusicPlaylistStore {
    static let shared = MusicPlaylistStore()

    private(set) var playlists: [MusicPlaylist] = []
    private(set) var loadError: String?
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? URL.applicationSupportDirectory.appendingPathComponent("MusicPlaylists.json")
        do {
            if FileManager.default.fileExists(atPath: self.fileURL.path) {
                playlists = try JSONDecoder().decode([MusicPlaylist].self, from: Data(contentsOf: self.fileURL))
            }
        } catch {
            loadError = error.localizedDescription
        }
    }

    func create(title: String, track: MusicSearchTrack? = nil) throws {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw PlaylistError.emptyName }
        var updated = playlists
        updated.append(MusicPlaylist(id: UUID(), title: name, tracks: track.map { [$0] } ?? []))
        try save(updated)
    }

    func add(_ track: MusicSearchTrack, to id: UUID) throws {
        var updated = playlists
        guard let index = updated.firstIndex(where: { $0.id == id }) else { throw PlaylistError.missingPlaylist }
        guard !updated[index].tracks.contains(where: { $0.id == track.id }) else { return }
        updated[index].tracks.append(track)
        try save(updated)
    }

    func moveTracks(from offsets: IndexSet, to destination: Int, in id: UUID) throws {
        var updated = playlists
        guard let index = updated.firstIndex(where: { $0.id == id }) else { throw PlaylistError.missingPlaylist }
        updated[index].tracks.move(fromOffsets: offsets, toOffset: destination)
        try save(updated)
    }

    private func save(_ updated: [MusicPlaylist]) throws {
        guard loadError == nil else { throw PlaylistError.unreadableStore }
        let data = try JSONEncoder().encode(updated)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        playlists = updated
    }

    private enum PlaylistError: LocalizedError {
        case emptyName, missingPlaylist, unreadableStore

        var errorDescription: String? {
            switch self {
            case .emptyName: return "Enter a playlist name."
            case .missingPlaylist: return "This playlist no longer exists."
            case .unreadableStore: return "Music playlists could not be loaded."
            }
        }
    }
}
