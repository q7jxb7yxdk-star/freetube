import Foundation

/// A Music song is published by moving its audio and metadata together into a folder keyed by song ID.
nonisolated struct MusicDownloadStore: Sendable {
    struct Entry: Codable, Identifiable, Sendable {
        let track: MusicSearchTrack
        let downloadedAt: Date
        var fileSize: Int64?
        var audioDuration: TimeInterval?
        var artworkFileURL: URL? = nil

        private enum CodingKeys: String, CodingKey {
            case track, downloadedAt, fileSize, audioDuration
        }

        var id: String { track.id }
    }

    private let directory: URL

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "MusicDownloads", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    static func isValidID(_ id: String) -> Bool {
        let bytes = id.utf8
        return bytes.count == 11 && bytes.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func entries() throws -> [String: Entry] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.path) else { return [:] }
        var results: [String: Entry] = [:]
        for folder in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let id = folder.lastPathComponent
            guard let entry = entry(for: id) else { continue }
            results[id] = entry
        }
        return results
    }

    private func entry(for id: String) -> Entry? {
        guard let file = audioFile(for: id) else { return nil }
        let folder = directory.appending(path: id, directoryHint: .isDirectory)
        guard let data = try? Data(contentsOf: folder.appending(path: "track.json")),
              var entry = try? JSONDecoder().decode(Entry.self, from: data), entry.id == id else { return nil }
        if let previousSize = entry.fileSize, previousSize != file.size { entry.audioDuration = nil }
        entry.fileSize = file.size
        let artwork = folder.appending(path: "cover.jpg")
        if let values = try? artwork.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           values.isRegularFile == true, let size = values.fileSize, size > 0 {
            entry.artworkFileURL = artwork
        }
        return entry
    }

    func saveArtwork(_ data: Data, for id: String) throws -> URL {
        guard let audio = audioFile(for: id), !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        let artwork = audio.url.deletingLastPathComponent().appending(path: "cover.jpg")
        try data.write(to: artwork, options: .atomic)
        return artwork
    }

    func localFile(for id: String) -> URL? {
        audioFile(for: id)?.url
    }

    private func audioFile(for id: String) -> (url: URL, size: Int64)? {
        guard Self.isValidID(id) else { return nil }
        let file = directory.appending(path: id, directoryHint: .isDirectory).appending(path: "audio.m4a")
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0 else { return nil }
        return (file, Int64(size))
    }

    func makeStagingDirectory() throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var backupExcludedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? backupExcludedDirectory.setResourceValues(values)
        let staging = directory.appending(path: ".partial-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        return staging
    }

    func save(_ entry: Entry, from staging: URL) throws -> Entry {
        let audio = staging.appending(path: "audio.m4a")
        guard Self.isValidID(entry.id),
              let values = try? audio.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        var entry = entry
        entry.fileSize = Int64(size)
        let metadata = try JSONEncoder().encode(entry)
        try metadata.write(to: staging.appending(path: "track.json"), options: .atomic)
        let destination = directory.appending(path: entry.id, directoryHint: .isDirectory)
        let fileManager = FileManager.default
        // An incomplete or orphaned directory is hidden from the library and can be retried.
        if fileManager.fileExists(atPath: destination.path), self.entry(for: entry.id) == nil {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: staging, to: destination)
        return entry
    }

    func removeAbandonedStagingDirectories() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let prefix = ".partial-"
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            try? fileManager.removeItem(at: file)
        }
    }

    func remove(_ id: String) throws {
        guard Self.isValidID(id) else { return }
        let folder = directory.appending(path: id, directoryHint: .isDirectory)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: folder.path) { try fileManager.removeItem(at: folder) }
    }
}
