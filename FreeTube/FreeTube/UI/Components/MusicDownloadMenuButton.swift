import SwiftUI

/// The audio download action shared by Music search and playlist menus.
struct MusicDownloadMenuButton: View {
    let track: MusicSearchTrack
    let onError: (ErrorState) -> Void

    var body: some View {
        let downloads = MusicDownloadManager.shared
        let isDownloaded = downloads.isDownloaded(track.id)
        let isDownloading = downloads.isDownloading(track.id)

        Button {
            Task {
                do { try await downloads.download(track) }
                catch is CancellationError { }
                catch { onError(ErrorState(from: error)) }
            }
        } label: {
            if isDownloaded {
                Label("Downloaded", systemImage: "checkmark.circle")
            } else if isDownloading {
                Label("Downloading Song…", systemImage: "arrow.down.circle")
            } else {
                Label("Download Song", systemImage: "arrow.down.circle")
            }
        }
        .disabled(isDownloaded || isDownloading)
    }
}
