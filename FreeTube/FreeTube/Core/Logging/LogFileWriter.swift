import Foundation
import Observation
import OSLog
import UIKit

/// Optional file mirror of the app's `os.Logger` output. Toggled from Settings; on TestFlight
/// or sideload installs (where the user can't run `Console.app` against a real device easily)
/// this is the only practical way to capture a diagnostic trail.
///
/// **How it works.** Each launch with the feature enabled opens a new file under
/// `Documents/Logs/` and writes a
/// header (app version, build, iOS version, device model, launch timestamp). Then it polls
/// the OSLogStore every 5 seconds, filters by `subsystem == "com.leshko.freetube"`, and
/// appends new entries to the file.
///
/// **Why poll instead of intercept**: there's no public API to attach a sink to
/// `os.Logger` — the Logger writes straight to the unified log facility (`os_log`). The
/// `OSLogStore` API (iOS 15+) lets us read back our own process's entries by timestamp,
/// which gives us the file mirror without touching the 257-call-site `AppLog(...)` wrapper.
///
/// **Storage location.** Documents root → visible in the Files app under "On My iPhone"
/// (gated by Info.plist's `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`).
/// Users can grab logs out without going through a Share sheet.
@available(iOS 17.0, *)
@Observable
@MainActor
final class LogFileWriter {
    static let shared = LogFileWriter()

    /// xattr / Settings-visible state. Mutates only on the main actor.
    private(set) var isEnabled: Bool
    /// Path of the active log file when `isEnabled == true`. nil when disabled or when the
    /// file couldn't be opened.
    private(set) var currentLogFileURL: URL?

    private final class LogFile {
        let handle: FileHandle
        var lastEntryDate = Date(timeIntervalSinceNow: -60)
        var pendingFlush: Task<Void, Never>?
        var isOpen = true

        init(handle: FileHandle) {
            self.handle = handle
        }

        func close() {
            isOpen = false
            try? handle.close()
        }
    }

    @ObservationIgnored private var currentFile: LogFile?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var closingTask: Task<Void, Never>?
    @ObservationIgnored private let preferences = UserPreferences()
    @ObservationIgnored private let log = AppLog(subsystem: "com.leshko.freetube", category: "LogFileWriter")

    /// Subsystem we filter the OSLogStore by. The app uses one subsystem; keeping the
    /// filter to it avoids dumping iOS system noise into the user's log files.
    nonisolated static let subsystem = "com.leshko.freetube"
    /// Poll interval. 5s is a compromise: short enough that logs land near the event,
    /// long enough that the OSLogStore query doesn't run constantly.
    nonisolated static let flushInterval: Duration = .seconds(5)

    private init() {
        // Read the persisted flag synchronously so the writer starts immediately on first
        // launch if the user had it enabled previously.
        isEnabled = UserPreferences().logToFile
        if isEnabled {
            start()
        }
    }

    // MARK: - Public

    /// Toggle file logging on or off. Persists the flag and starts/stops the writer.
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        preferences.logToFile = enabled
        if enabled {
            start()
        } else {
            stop()
        }
    }

    /// All log files in `Documents/Logs/`, newest first by filename (which sorts
    /// chronologically since names start with ISO date).
    nonisolated static func allLogFiles() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: logsDirectory(), includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "log" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Where the writer keeps log files. Exposed for the "Reveal in Finder" button.
    nonisolated static func logsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("Logs", isDirectory: true)
    }

    /// Drain entries queued since the last poll before handing the log to the share sheet.
    func latestLogForSharing() async -> URL? {
        if let file = currentFile, let url = currentLogFileURL {
            await enqueueFlush(for: file).value
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        await closingTask?.value
        return Self.allLogFiles().first
    }

    /// Removes every log file (current + historical). If logging is still enabled, opens
    /// a fresh file so the next entries have somewhere to land.
    func clearAllLogs() {
        stop(drain: false)
        for url in Self.allLogFiles() {
            try? FileManager.default.removeItem(at: url)
        }
        if isEnabled {
            start()
        }
    }

    // MARK: - Lifecycle

    private func start() {
        stop()
        do {
            let dir = Self.logsDirectory()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = Self.makeFilename()
            var url = dir.appendingPathComponent(name + ".log")
            if FileManager.default.fileExists(atPath: url.path) {
                url = dir.appendingPathComponent(name + "_" + UUID().uuidString + ".log")
            }
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: url)
            // Capture recent pre-start entries, including the app's early bootstrap logs.
            let file = LogFile(handle: handle)
            currentFile = file
            currentLogFileURL = url
            writeHeader(to: handle)
            log.info("file logging started: \(url.lastPathComponent, privacy: .public)")

            pollTask = Task { [weak self] in
                // First flush comes near-immediately so the user doesn't stare at a
                // header-only file for 5 seconds wondering whether logging is working.
                // Subsequent flushes settle into the regular `flushInterval` cadence.
                try? await Task.sleep(for: .milliseconds(500))
                while !Task.isCancelled {
                    await self?.enqueueFlush(for: file).value
                    try? await Task.sleep(for: Self.flushInterval)
                }
            }
        } catch {
            log.error("failed to start file logging: \(String(describing: error), privacy: .public)")
            currentLogFileURL = nil
            currentFile = nil
        }
    }

    private func stop(drain: Bool = true) {
        pollTask?.cancel()
        pollTask = nil
        guard let file = currentFile else { return }
        currentFile = nil
        currentLogFileURL = nil
        if drain {
            let flush = enqueueFlush(for: file)
            closingTask = Task {
                await flush.value
                file.close()
            }
        } else {
            file.close()
        }
    }

    // MARK: - Flush

    /// Serialize polling, sharing and closing for each file. Each pass captures the file
    /// it started with, so reopening logging cannot redirect a pending write or close.
    private func enqueueFlush(for file: LogFile) -> Task<Void, Never> {
        let previous = file.pendingFlush
        let flush = Task {
            await previous?.value
            guard file.isOpen else { return }
            let since = file.lastEntryDate
            let result = await Task.detached(priority: .utility) {
                Self.queryAndFormat(since: since)
            }.value
            guard file.isOpen, let last = result.lastDate else { return }
            do {
                try file.handle.write(contentsOf: Data(result.text.utf8))
                file.lastEntryDate = last
            } catch {
                log.error("Could not write diagnostic log: \(error.localizedDescription, privacy: .private)")
            }
        }
        file.pendingFlush = flush
        return flush
    }

    /// Pure function over the OSLogStore — runs on the detached task. Returns the
    /// formatted text plus the timestamp of the last entry seen, so the caller can
    /// advance `lastEntryDate` exactly to that point (avoids re-fetching the same entry
    /// on the next pass).
    private nonisolated static func queryAndFormat(since: Date) -> (text: String, lastDate: Date?) {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let position = store.position(date: since)
            let entries = try store.getEntries(
                at: position,
                matching: NSPredicate(format: "subsystem == %@", subsystem)
            )
            var lines = ""
            var lastDate: Date?
            for entry in entries {
                guard let log = entry as? OSLogEntryLog else { continue }
                // OSLogStore is inclusive of the boundary timestamp; skip anything we
                // already wrote on the previous pass.
                if log.date <= since { continue }
                lines += format(entry: log)
                lastDate = log.date
            }
            return (lines, lastDate)
        } catch {
            return ("", nil)
        }
    }

    private nonisolated static func format(entry: OSLogEntryLog) -> String {
        let level: String
        switch entry.level {
        case .undefined: level = "?"
        case .debug: level = "DEBUG"
        case .info: level = "INFO"
        case .notice: level = "NOTICE"
        case .error: level = "ERROR"
        case .fault: level = "FAULT"
        @unknown default: level = "?"
        }
        let ts = entry.date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return "[\(ts)] [\(level)] [\(entry.category)] \(entry.composedMessage)\n"
    }

    // MARK: - File header

    private nonisolated static func makeFilename() -> String {
        let dateStr = filenameDateFormatter.string(from: Date())
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "flux-\(dateStr)-v\(version)-b\(build)"
    }

    private nonisolated static let filenameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd'T'HHmmss.SSS"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private func writeHeader(to handle: FileHandle) {
        let device = UIDevice.current
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let launch = Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let header = """
        =============================================
         FreeTube log
         App version:   \(version) (build \(build))
         iOS:           \(device.systemVersion)
         Device:        \(device.model)
         Launch:        \(launch)
         Subsystem:     \(Self.subsystem)
        =============================================

        """
        if let data = header.data(using: .utf8) {
            try? handle.write(contentsOf: data)
        }
    }
}
