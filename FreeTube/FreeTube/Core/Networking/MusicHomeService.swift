import CryptoKit
import Foundation

nonisolated struct MusicHomeSection: Identifiable, Sendable {
    let id: String
    let title: String
    let items: [MusicHomeItem]
}

nonisolated struct MusicHomeItem: Identifiable, Sendable {
    enum Destination: Sendable {
        case song(MusicSearchTrack)
        case video(MusicSearchTrack)
        case collection(browseID: String)
    }

    let id: String
    let title: String
    let subtitle: String
    let thumbnailURL: URL?
    let destination: Destination
}

@MainActor
struct MusicHomeService {
    private static let origin = "https://music.youtube.com"
    private let parser = MusicHomeParser()

    func loadHome() async throws -> [MusicHomeSection] {
        try await browseWithGuestFallback { session, cookies in
            let language = Self.browseLanguage
            var sections = try await loadHomeSections(
                Set(MusicHomeParser.Shelf.allCases), language: language, session: session, cookies: cookies
            )
            let missing = Set<MusicHomeParser.Shelf>([.freshAndPopular, .albums, .trendingSongs]).subtracting(sections.keys)
            if language != "zh-HK", !missing.isEmpty {
                do {
                    let translated = try await loadHomeSections(
                        missing, language: "zh-HK", session: session, cookies: cookies
                    )
                    sections.merge(translated, uniquingKeysWith: { current, _ in current })
                } catch {
                    try Task.checkCancellation()
                }
            }
            return MusicHomeParser.Shelf.allCases.compactMap { sections[$0] }
        }
    }

    private func loadHomeSections(
        _ wanted: Set<MusicHomeParser.Shelf>, language: String, session: URLSession, cookies: String
    ) async throws -> [MusicHomeParser.Shelf: MusicHomeSection] {
        let browseID = "FEmusic_home"
        var page = try await browse(browseID, language: language, session: session, cookies: cookies)
        var sections: [MusicHomeParser.Shelf: MusicHomeSection] = [:]
        var visited: Set<String> = []
        while true {
            for (kind, section) in parser.homeSections(in: page.rows) where wanted.contains(kind) && sections[kind] == nil {
                sections[kind] = section
            }
            // Search up to six pages in this language, preserving usable rows if a later page fails.
            guard sections.count < wanted.count, visited.count < 5,
                  let token = page.continuation, visited.insert(token).inserted else { return sections }
            do {
                page = try await browse(browseID, continuation: token, language: language, session: session, cookies: cookies)
            } catch {
                try Task.checkCancellation()
                guard !sections.isEmpty else { throw error }
                return sections
            }
        }
    }

    func loadCollection(_ item: MusicHomeItem) async throws -> [MusicSearchTrack] {
        guard case .collection(let browseID) = item.destination else { return [] }
        let language = Self.browseLanguage
        return try await browseWithGuestFallback { session, cookies in
            var page = try await browse(browseID, language: language, session: session, cookies: cookies)
            var tracks = parser.collectionTracks(in: page.rows)
            var visited: Set<String> = []
            while let continuation = page.continuation, visited.insert(continuation).inserted {
                page = try await browse(browseID, continuation: continuation, language: language, session: session, cookies: cookies)
                tracks.append(contentsOf: parser.collectionTracks(in: page.rows))
            }
            return tracks
        }
    }

    private func browseWithGuestFallback<Item>(
        _ load: (URLSession, String) async throws -> [Item]
    ) async throws -> [Item] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: BrowseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        if case .loggedIn = AuthState.shared.status {
            let cookies = Self.browseCookies(from: YouTubeKitClient.shared.cookies)
            if !cookies.isEmpty {
                do {
                    let results = try await load(session, cookies)
                    try Task.checkCancellation()
                    if !results.isEmpty { return results }
                } catch {
                    try Task.checkCancellation()
                }
            }
        }
        return try await load(session, "")
    }

    private func browse(
        _ browseID: String, continuation: String? = nil, language: String,
        session: URLSession, cookies: String
    ) async throws -> MusicHomeParser.Page {
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "https"
        components.host = "music.youtube.com"
        components.path = "/youtubei/v1/browse"
        var items = [URLQueryItem(name: "alt", value: "json")]
        if let continuation {
            items += [URLQueryItem(name: "continuation", value: continuation), URLQueryItem(name: "ctoken", value: continuation)]
        }
        components.queryItems = items
        guard let url = components.url else { throw URLError(.badURL) }
        let version = MusicSearchService.webRemixClientVersion
        let region = Locale.current.region?.identifier ?? "US"

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(language, forHTTPHeaderField: "Accept-Language")
        request.setValue(Self.origin, forHTTPHeaderField: "Origin")
        request.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
        if let authorization = Self.authorization(for: cookies) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
            request.setValue(Self.origin, forHTTPHeaderField: "X-Origin")
            request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": version, "hl": language, "gl": region]],
            "browseId": browseID
        ])
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(response.statusCode) else { throw BrowseFailure.httpStatus(response.statusCode) }
        return try parser.page(data, home: browseID == "FEmusic_home")
    }

    private static var browseLanguage: String {
        guard Locale.preferredLanguages.first?.hasPrefix("zh") == true else { return "en" }
        let region = Locale.current.region?.identifier
        return region == "HK" || region == "MO" ? "zh-HK" : "zh-TW"
    }

    private static func browseCookies(from cookies: String) -> String {
        // The existing store merges cookies from login redirects. Only send YouTube session fields.
        let names = CookieStore.requiredCookieNames.union([
            "__Secure-1PAPISID", "__Secure-1PSID", "__Secure-3PSID", "__Secure-1PSIDTS", "__Secure-3PSIDTS",
            "SIDCC", "__Secure-1PSIDCC", "__Secure-3PSIDCC"
        ])
        return cookies.split(separator: ";").compactMap { entry -> String? in
            let pair = entry.trimmingCharacters(in: .whitespaces)
            guard let equals = pair.firstIndex(of: "="), names.contains(String(pair[..<equals])) else { return nil }
            return pair
        }.joined(separator: "; ")
    }

    static func authorization(for cookies: String, now: Date = .now) -> String? {
        let pairs = cookies.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        for name in ["__Secure-3PAPISID=", "SAPISID="] {
            guard let pair = pairs.first(where: { $0.hasPrefix(name) }), pair.count > name.count else { continue }
            let value = pair.dropFirst(name.count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard !value.isEmpty else { continue }
            let timestamp = Int(now.timeIntervalSince1970)
            let digest = Insecure.SHA1.hash(data: Data("\(timestamp) \(value) \(origin)".utf8))
            return "SAPISIDHASH \(timestamp)_" + digest.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    private nonisolated final class BrowseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            // Browse uses a fixed HTTPS endpoint. Never forward the session headers on a redirect.
            completionHandler(nil)
        }
    }

    private enum BrowseFailure: LocalizedError {
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .httpStatus(let status): String(localized: "YouTube Music browse failed (HTTP \(status)).")
            }
        }
    }
}
