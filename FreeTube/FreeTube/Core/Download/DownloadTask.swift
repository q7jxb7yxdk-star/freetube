import Foundation

/// Where a download falls in the manager's queue.
///
/// `.userInitiated` is for the case where the user is **actively waiting** — e.g. they just
/// tapped a video in search results expecting playback to start. Such requests jump ahead of
/// any pending `.background` items (playlist Download All, queue prefetch) inside
/// `PythonRunner`. The currently-running yt-dlp can't be preempted (Python doesn't have a safe
/// interrupt point), but the high-priority item runs immediately after it.
///
/// `.background` is the default for batch downloads and prefetch.
enum DownloadPriority: Sendable {
    case userInitiated
    case background
}

/// Public-facing snapshot of a download. The download manager surfaces these to UI via `AsyncStream`.
struct DownloadTaskSnapshot: Identifiable, Sendable {
    enum State: Sendable, Equatable {
        case queued
        case downloading(progress: Double)
        case paused
        case completed(URL)
        case failed(String)
    }

    nonisolated enum TransferStage: String, Sendable {
        case video
        case audio
        case merging
        case processing
    }

    nonisolated struct TransferDetails: Sendable {
        let completedFragments: Int?
        let totalFragments: Int?
        let bytesPerSecond: Int64?
    }

    let id: String
    let videoID: String
    let title: String
    let state: State
    let createdAt: Date
    var videoHeight: Int? = nil
    var transferStage: TransferStage? = nil
    var isProgressIndeterminate = false
    var transferDetails: TransferDetails? = nil
}
