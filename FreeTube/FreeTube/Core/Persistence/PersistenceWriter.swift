import Foundation
import SwiftData

/// Background actor for every SwiftData write the app performs.
///
/// **Why an actor:** SwiftData `ModelContext` is not thread-safe — it must only be used from the
/// thread/actor that created it. The `@ModelActor` macro generates an initializer that constructs
/// a context bound to this actor's isolated executor, so all writes happen on a single dedicated
/// background queue and never block the main thread. `@Query` views observing the main context
/// still pick up changes automatically once `save()` lands (SwiftData propagates persistent-store
/// notifications back to the main context).
///
/// **What's serialized here:** WatchHistory, FavoriteVideo, SearchHistory writes. (Downloads
/// moved to file-system + xattr storage in `DownloadsStore` — no SwiftData involved.)
/// Reads (favorite lookup, recent history, etc.) still go through SwiftUI `@Query` or the main
/// context — those are reactive and indexed.
@available(iOS 17.0, *)
@ModelActor
actor PersistenceWriter {
    @MainActor private static let sharedTask: Task<PersistenceWriter, Never> = {
        let container = PersistenceController.sharedContainer
        return Task.detached {
            PersistenceWriter(modelContainer: container)
        }
    }()

    @MainActor static var shared: PersistenceWriter {
        get async { await sharedTask.value }
    }

    // MARK: - WatchHistoryEntry

    func watchResumePosition(for videoID: String) throws -> TimeInterval? {
        var descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoID == videoID })
        descriptor.fetchLimit = 1
        guard let entry = try modelContext.fetch(descriptor).first,
              entry.duration.isFinite, entry.lastPosition.isFinite,
              entry.lastPosition > 0, entry.lastPosition < entry.duration else { return nil }
        return entry.lastPosition
    }

    func loadWatchProgress() throws -> [String: Double] {
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.duration > 0 })
        var progress: [String: Double] = [:]
        for entry in try modelContext.fetch(descriptor) {
            guard entry.duration.isFinite, entry.lastPosition.isFinite, entry.lastPosition >= 0 else { continue }
            progress[entry.videoID] = min(entry.lastPosition / entry.duration, 1)
        }
        return progress
    }

    func upsertWatchHistory(
        videoID: String,
        title: String,
        channelName: String,
        thumbnailURL: URL?,
        progress: (position: TimeInterval, duration: TimeInterval)? = nil
    ) throws {
        let target = videoID
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoID == target })
        let entry: WatchHistoryEntry
        if let existing = try modelContext.fetch(descriptor).first {
            entry = existing
        } else {
            entry = WatchHistoryEntry(videoID: videoID, title: title, channelName: channelName, thumbnailURL: thumbnailURL)
            modelContext.insert(entry)
        }
        entry.watchedAt = .now
        entry.title = title
        entry.channelName = channelName
        if let thumbnailURL { entry.thumbnailURL = thumbnailURL }
        if let progress {
            entry.lastPosition = progress.position
            entry.duration = progress.duration
        }
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

}
