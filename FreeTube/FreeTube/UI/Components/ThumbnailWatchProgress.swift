import SwiftUI

@available(iOS 17.0, *)
struct ThumbnailWatchProgress: View {
    @Environment(PlayerStateManager.self) private var player

    private let id: String?
    private let historyPosition: TimeInterval
    private let duration: TimeInterval?

    init(id: String?, historyPosition: TimeInterval = 0, duration: TimeInterval? = nil) {
        self.id = id
        self.historyPosition = historyPosition
        self.duration = duration
    }

    init(video: Video?, historyPosition: TimeInterval = 0) {
        self.init(id: video?.isLive == false ? video?.id : nil,
                  historyPosition: historyPosition > 0 ? historyPosition : video?.thumbnailWatchPosition ?? 0,
                  duration: video?.duration)
    }

    private var fraction: Double {
        guard let id else { return 0 }
        if let saved = player.thumbnailProgress(for: id), saved.isFinite, saved > 0 {
            return min(saved, 1)
        }
        if let duration, duration.isFinite, duration > 0,
           historyPosition.isFinite, historyPosition > 0 {
            return min(historyPosition / duration, 1)
        }
        return AccountThumbnailProgress.shared.fraction(for: id) ?? 0
    }

    var body: some View {
        let progress = fraction
        if progress > 0 {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.45)
                    Color.red.frame(width: geometry.size.width * progress)
                }
            }
            .frame(height: 3)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
