import Foundation
import OSLog

/// Runs individual media transfers in the system's background URL session.
@MainActor
final class BackgroundDownloadCoordinator: NSObject {
    static let shared = BackgroundDownloadCoordinator()

    private static let sessionIdentifier = "com.leshko.freetube.downloads"

    private struct Transfer {
        let destination: URL
        let continuation: CheckedContinuation<Void, Error>
        let progress: @MainActor (Int, Int) -> Void
        var fileResult: Result<Void, Error>?
    }

    private var transfers: [Int: Transfer] = [:]
    private var backgroundCompletionHandlers: [() -> Void] = []
    private let log = Logger(subsystem: "com.leshko.freetube", category: "BGDownloads")

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        // Each request can further restrict cellular access.
        configuration.allowsCellularAccess = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()

    private override init() {
        super.init()
    }

    func restoreSession() {
        _ = session
    }

    func setBackgroundEventsCompletionHandler(_ handler: @escaping () -> Void, identifier: String) {
        guard identifier == Self.sessionIdentifier else {
            handler()
            return
        }
        backgroundCompletionHandlers.append(handler)
        restoreSession()
    }

    func download(
        _ request: URLRequest,
        to destination: URL,
        progress: @escaping @MainActor (Int, Int) -> Void
    ) async throws {
        try Task.checkCancellation()
        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfers[task.taskIdentifier] = Transfer(
                    destination: destination,
                    continuation: continuation,
                    progress: progress
                )
                log.info("Starting background transfer \(task.taskIdentifier, privacy: .public)")
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }

        // A successful delegate completion can race with cancellation before this task resumes.
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        }
    }

    private func moveDownload(_ location: URL, from task: URLSessionDownloadTask, to destination: URL) throws {
        guard let response = task.response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard response.statusCode == 200 else {
            log.error("Background transfer \(task.taskIdentifier, privacy: .public) received HTTP \(response.statusCode, privacy: .public) from \(response.url?.host ?? "unknown host", privacy: .public)")
            throw URLError(.badServerResponse)
        }
        if let mimeType = response.mimeType?.lowercased(),
           mimeType.hasPrefix("text/") || mimeType == "application/json" || mimeType.hasSuffix("+json") {
            throw URLError(.cannotDecodeContentData)
        }

        let written = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let expected = response.expectedContentLength >= 0
            ? response.expectedContentLength
            : task.countOfBytesExpectedToReceive
        guard written > 0, expected < 0 || Int64(written) == expected else {
            throw URLError(.cannotDecodeContentData)
        }
        try FileManager.default.moveItem(at: location, to: destination)
        log.info("Background transfer \(task.taskIdentifier, privacy: .public) saved \(written, privacy: .public) bytes")
    }
}

extension BackgroundDownloadCoordinator: URLSessionDownloadDelegate {
    // The session delivers its delegate callbacks in order on OperationQueue.main.
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { return }
        MainActor.assumeIsolated {
            transfers[downloadTask.taskIdentifier]?.progress(
                Int(clamping: totalBytesWritten),
                Int(clamping: max(0, totalBytesExpectedToWrite))
            )
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        MainActor.assumeIsolated {
            let id = downloadTask.taskIdentifier
            // A transfer restored after process termination has no in-memory destination.
            guard let destination = transfers[id]?.destination else { return }
            // URLSession removes its temporary file as soon as this callback returns.
            transfers[id]?.fileResult = Result {
                try moveDownload(location, from: downloadTask, to: destination)
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        MainActor.assumeIsolated {
            guard let transfer = transfers.removeValue(forKey: task.taskIdentifier) else { return }
            if let error {
                if case .success? = transfer.fileResult {
                    try? FileManager.default.removeItem(at: transfer.destination)
                }
                transfer.continuation.resume(throwing: error)
                return
            }
            transfer.continuation.resume(with: transfer.fileResult ?? .failure(URLError(.cannotCreateFile)))
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            let handlers = self.backgroundCompletionHandlers
            self.backgroundCompletionHandlers.removeAll()
            for handler in handlers {
                handler()
            }
        }
    }
}
