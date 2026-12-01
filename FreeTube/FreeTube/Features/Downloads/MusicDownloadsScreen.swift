import SwiftUI
import UIKit

@available(iOS 17.0, *)
struct MusicDownloadsScreen: View {
    @Environment(PlayerStateManager.self) private var player
    @State private var music = MusicDownloadManager.shared
    @State private var pendingRemoval: MusicDownloadStore.Entry?
    @State private var errorState: ErrorState?

    private var downloadedSongs: [MusicDownloadStore.Entry] {
        music.savedSongs.values.sorted { first, second in
            if first.downloadedAt == second.downloadedAt { return first.id < second.id }
            return first.downloadedAt > second.downloadedAt
        }
    }

    var body: some View {
        List {
            if !music.activeSongs.isEmpty {
                Section("Transfer queue") {
                    ForEach(music.activeSongs.values.sorted { $0.track.title.localizedStandardCompare($1.track.title) == .orderedAscending }) { song in
                        VStack(alignment: .leading, spacing: 6) {
                            Label {
                                songDetails(song.track)
                            } icon: {
                                Image(systemName: "music.note")
                                    .foregroundStyle(.secondary)
                            }
                            transferProgress(song)
                        }
                    }
                }
            }
            if music.savedSongs.isEmpty, music.activeSongs.isEmpty, music.libraryError == nil {
                ContentUnavailableView(
                    "No downloaded songs", systemImage: "arrow.down.circle",
                    description: Text("Use Download Song from a Music search result or from the player.")
                )
            } else if !music.savedSongs.isEmpty {
                Section("Downloaded songs") {
                    ForEach(downloadedSongs) { entry in
                        Button {
                            playDownloadedSong(id: entry.id)
                        } label: {
                            HStack(spacing: 12) {
                                DownloadedSongArtwork(fileURL: entry.artworkFileURL)
                                songDetails(entry.track, fileDetails: fileDetails(for: entry))
                            }
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions(allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingRemoval = entry
                            } label: {
                                Label("Remove Download", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            if let libraryError = music.libraryError {
                ContentUnavailableView(
                    "Could not open downloaded music", systemImage: "exclamationmark.triangle",
                    description: Text(verbatim: libraryError.message)
                )
            }
        }
        .navigationTitle("Music")
        .task {
            music.loadSavedSongs()
            music.loadMissingArtwork()
        }
        .confirmationDialog(
            "Remove Download?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { entry in
            Button("Remove Download", role: .destructive) {
                do {
                    try music.removeDownload(for: entry.id)
                } catch {
                    errorState = ErrorState(from: error)
                }
            }
        } message: { entry in
            Text("Remove the offline copy of “\(entry.track.title)”?")
        }
        .errorToast($errorState)
    }

    private func playDownloadedSong(id: String) {
        let entries = downloadedSongs
        guard let index = entries.firstIndex(where: { $0.id == id }), music.localFile(for: id) != nil else {
            errorState = ErrorState(message: String(localized: "This song is no longer downloaded."))
            return
        }
        // Start with the tapped song and wrap the list so every other download can be shuffled.
        let remaining = entries.dropFirst(index + 1) + entries.prefix(index)
        let tracks = remaining.compactMap { entry in music.localFile(for: entry.id) == nil ? nil : entry.track }
        player.playMusicPlaylist([entries[index].track] + tracks)
    }

    @ViewBuilder
    private func transferProgress(_ song: MusicDownloadManager.ActiveSong) -> some View {
        let progress = song.progress
        let fraction = progress?.fraction.flatMap { value in
            value.isFinite ? min(max(value, 0), 0.99) : nil
        }

        VStack(alignment: .leading, spacing: 3) {
            if let fraction {
                ProgressView(value: fraction)
                    .accessibilityLabel(Text("Download progress"))
            } else {
                ProgressView()
                    .accessibilityLabel(phaseLabel(song.phase))
            }

            HStack(spacing: 4) {
                phaseLabel(song.phase)
                if let fraction {
                    let percent = Int(fraction * 100)
                    if progress?.isEstimated == true {
                        Text("≈\(percent)%")
                    } else {
                        Text("\(percent)%")
                    }
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if song.phase == .downloading, let rate = progress?.bytesPerSecond, rate > 0 {
                let speed = ByteCountFormatter.string(fromByteCount: rate, countStyle: .decimal)
                if progress?.isSpeedEstimated == true {
                    Text("Estimated speed \(speed)/s")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(speed)/s")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .progressViewStyle(.linear)
        .tint(.red)
    }

    private func phaseLabel(_ phase: MusicDownloadManager.DownloadPhase) -> Text {
        switch phase {
        case .findingAudio: Text("Finding audio…")
        case .downloading: Text("Downloading Song…")
        case .verifying: Text("Verifying audio…")
        }
    }

    private func fileDetails(for entry: MusicDownloadStore.Entry) -> String? {
        var details: [String] = []
        if let size = entry.fileSize, size > 0 {
            details.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if let seconds = entry.audioDuration, let total = Int(exactly: seconds.rounded(.down)), total > 0 {
            let pattern: Duration.TimeFormatStyle.Pattern = total >= 3_600 ? .hourMinuteSecond : .minuteSecond
            details.append(Duration.seconds(total).formatted(.time(pattern: pattern)))
        }
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    private func songDetails(_ track: MusicSearchTrack, fileDetails: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(track.title)
            if !track.artist.isEmpty {
                Text(track.artist).font(.subheadline).foregroundStyle(.secondary)
            }
            if let fileDetails {
                Text(verbatim: fileDetails).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

private struct DownloadedSongArtwork: View {
    let fileURL: URL?
    @State private var artwork: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
        .task(id: fileURL) {
            artwork = fileURL.flatMap { UIImage(contentsOfFile: $0.path) }
        }
    }
}
