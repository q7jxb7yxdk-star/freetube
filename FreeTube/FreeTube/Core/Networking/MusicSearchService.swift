import Foundation

nonisolated struct MusicSearchTrack: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let artistChannelID: String?
    let thumbnailURL: URL?
    let duration: TimeInterval?
}

/// Searches the public YouTube Music catalog without using the app's signed-in session.
struct MusicSearchService {
    enum SearchError: LocalizedError {
        case invalidResponse
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "Could not read YouTube Music search results."
            case .httpStatus(let status): return "YouTube Music search failed (HTTP \(status))."
            }
        }
    }

    func search(query: String) async throws -> [MusicSearchTrack] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return try await search(query: query, using: session)
    }

    private func search(query: String, using session: URLSession) async throws -> [MusicSearchTrack] {
        let origin = "https://music.youtube.com"
        guard let url = URL(string: "\(origin)/youtubei/v1/search?alt=json") else {
            throw URLError(.badURL)
        }
        let clientVersion = Self.webRemixClientVersion

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": clientVersion, "hl": "en"]],
            "query": query,
            "params": "EgWKAQIIAWoKEAoQAxAEEAkQBQ=="
        ])
        let (data, response) = try await session.data(for: request)
        try checkResponse(response)
        return try parseSearchResponse(data)
    }

    static var webRemixClientVersion: String {
        let dateFormat = Date.ISO8601FormatStyle(dateSeparator: .omitted, timeZone: .gmt).year().month().day()
        return "1.\(Date().formatted(dateFormat)).01.00"
    }

    func parseSearchResponse(_ data: Data) throws -> [MusicSearchTrack] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let contents = root["contents"] as? [String: Any] else { throw SearchError.invalidResponse }

        var rows: [[String: Any]] = []
        collectRows(in: contents, into: &rows)
        var seen = Set<String>()
        let tracks = rows.compactMap { row -> MusicSearchTrack? in
            guard let track = parseTrack(row), seen.insert(track.id).inserted else { return nil }
            return track
        }
        if tracks.isEmpty, (!rows.isEmpty || !isEmptyResult(contents)) {
            throw SearchError.invalidResponse
        }
        return tracks
    }

    private func checkResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw SearchError.httpStatus(http.statusCode) }
    }

    private func collectRows(in value: Any, into rows: inout [[String: Any]]) {
        if let array = value as? [Any] {
            for item in array { collectRows(in: item, into: &rows) }
        } else if let object = value as? [String: Any] {
            if let row = object["musicResponsiveListItemRenderer"] as? [String: Any] {
                rows.append(row)
            } else {
                for child in object.values { collectRows(in: child, into: &rows) }
            }
        }
    }

    private func isEmptyResult(_ contents: [String: Any]) -> Bool {
        let tabbed = contents["tabbedSearchResultsRenderer"] as? [String: Any]
        let tabs = tabbed?["tabs"] as? [[String: Any]]
        let tab = tabs?.first?["tabRenderer"] as? [String: Any]
        let tabContent = tab?["content"] as? [String: Any]
        let sectionList = (tabContent ?? contents)["sectionListRenderer"] as? [String: Any]
        guard let sections = sectionList?["contents"] as? [[String: Any]] else { return false }
        return sections.allSatisfy { section in
            if let shelf = section["musicShelfRenderer"] as? [String: Any],
               let items = shelf["contents"] as? [[String: Any]] { return items.isEmpty }
            let itemSection = section["itemSectionRenderer"] as? [String: Any]
            guard let items = itemSection?["contents"] as? [[String: Any]] else { return false }
            return items.allSatisfy { $0["messageRenderer"] != nil }
        }
    }

    func parseTrack(_ row: [String: Any]) -> MusicSearchTrack? {
        let columns = row["flexColumns"] as? [[String: Any]] ?? []
        guard let first = columns.first,
              let title = columnRuns(first).first?["text"] as? String,
              !title.isEmpty,
              let videoID = videoID(in: row, titleColumn: first) else { return nil }

        let metadata = columns.dropFirst().flatMap { columnRuns($0) }
        let artists = metadata.compactMap { run -> (name: String, channelID: String)? in
            guard let endpoint = run["navigationEndpoint"] as? [String: Any],
                  let browse = endpoint["browseEndpoint"] as? [String: Any],
                  let id = browse["browseId"] as? String, id.hasPrefix("UC"),
                  let name = run["text"] as? String, !name.isEmpty else { return nil }
            return (name, id)
        }
        let artist = artists.map(\.name).joined(separator: ", ")
        let fallbackArtist = metadata.compactMap { $0["text"] as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.contains("•") && $0 != "Song" }
        let fixed = row["fixedColumns"] as? [[String: Any]] ?? []
        let durationText = (fixed.flatMap { columnRuns($0) } + metadata)
            .compactMap { $0["text"] as? String }.first { parseDuration($0) != nil }
        return MusicSearchTrack(
            id: videoID,
            title: title,
            artist: artist.isEmpty ? (fallbackArtist ?? "") : artist,
            artistChannelID: artists.first?.channelID,
            thumbnailURL: findThumbnail(in: row["thumbnail"] as Any),
            duration: durationText.flatMap(parseDuration)
        )
    }

    func columnRuns(_ column: [String: Any]) -> [[String: Any]] {
        let renderer = (column["musicResponsiveListItemFlexColumnRenderer"] ?? column["musicResponsiveListItemFixedColumnRenderer"]) as? [String: Any]
        let text = renderer?["text"] as? [String: Any]
        return text?["runs"] as? [[String: Any]] ?? []
    }

    private func videoID(in row: [String: Any], titleColumn: [String: Any]) -> String? {
        let item = row["playlistItemData"] as? [String: Any]
        let overlay = (row["overlay"] ?? row["thumbnailOverlay"]) as? [String: Any]
        let overlayRenderer = overlay?["musicItemThumbnailOverlayRenderer"] as? [String: Any]
        let content = overlayRenderer?["content"] as? [String: Any]
        let playButton = content?["musicPlayButtonRenderer"] as? [String: Any]
        let endpoints = [
            row["navigationEndpoint"],
            columnRuns(titleColumn).first?["navigationEndpoint"],
            playButton?["playNavigationEndpoint"]
        ]
        let ids = [item?["videoId"] as? String] + endpoints.map { endpoint in
            let navigation = endpoint as? [String: Any]
            let watch = navigation?["watchEndpoint"] as? [String: Any]
            return watch?["videoId"] as? String
        }
        return ids.compactMap { $0 }.first(where: Self.isValidVideoID)
    }

    nonisolated static func isValidVideoID(_ id: String) -> Bool {
        id.utf8.count == 11 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func findThumbnail(in value: Any) -> URL? {
        if let object = value as? [String: Any] {
            if let thumbnails = object["thumbnails"] as? [[String: Any]],
               let value = thumbnails.last?["url"] as? String, let url = URL(string: value),
               url.scheme == "https" { return url }
            for child in object.values {
                if let url = findThumbnail(in: child) { return url }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let url = findThumbnail(in: child) { return url }
            }
        }
        return nil
    }

    func parseDuration(_ value: String) -> TimeInterval? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let seconds = Int(parts.last ?? ""), seconds < 60,
              let minutes = Int(parts[parts.count - 2]), minutes < 60 || parts.count == 2 else { return nil }
        let hours = parts.count == 3 ? Int(parts[0]) : 0
        guard let hours, hours < 10_000, minutes < 600_000 else { return nil }
        return TimeInterval(hours * 3600 + minutes * 60 + seconds)
    }
}
