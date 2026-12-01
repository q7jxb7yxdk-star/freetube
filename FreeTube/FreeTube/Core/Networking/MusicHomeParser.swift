import Foundation

struct MusicHomeParser {
    typealias Object = [String: Any]

    enum Shelf: String, CaseIterable {
        case songs, newReleases, featuredPlaylists, freshAndPopular, albums, musicVideos, trendingSongs

        var displayTitle: String {
            switch self {
            case .songs: "Song mixes"
            case .newReleases: "New releases"
            case .featuredPlaylists: "Featured playlists for you"
            case .freshAndPopular: "Today's fresh & popular"
            case .albums: "Albums for you"
            case .musicVideos: "Music videos for you"
            case .trendingSongs: "Trending songs for you"
            }
        }

        init?(title: String, endpoint: String?) {
            if endpoint == "FEmusic_new_releases" {
                self = .newReleases
                return
            }
            let words = title.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            switch String(String.UnicodeScalarView(words)) {
            case "歌曲合輯", "歌曲合辑", "快速選曲", "快速選擇", "quickpicks", "songmixes", "songcollection": self = .songs
            case "為你推薦的精選播放清單", "为你推荐的精选播放列表", "推薦的精選播放清單",
                 "recommendedplaylists", "featuredplaylists", "playlistsforyou", "featuredplaylistsforyou",
                 "recommendedfeaturedplaylists": self = .featuredPlaylists
            case "最新發行", "最新发行", "newreleases", "newreleasesforyou": self = .newReleases
            case "todaysfreshpopular", "todaysfreshandpopular", "今日新歌與熱門歌曲", "今日新歌及熱門歌曲",
                 "今日新歌和熱門歌曲", "今日新歌與人氣歌曲", "今日新歌与热门歌曲", "今日新歌和热门歌曲": self = .freshAndPopular
            case "albumsforyou", "recommendedalbums", "為你推薦的專輯", "为你推荐的专辑", "推薦專輯": self = .albums
            case "為你推薦的音樂影片", "为你推荐的音乐视频", "推薦音樂影片", "musicvideosforyou",
                 "recommendedmusicvideos", "recommendedvideos", "videosforyou": self = .musicVideos
            case "trendingsongsforyou", "recommendedtrendingsongs", "為你推薦的流行歌曲", "為你推薦的熱搜歌曲",
                 "為你推薦的當紅歌曲", "为你推荐的流行歌曲", "为你推荐的热搜歌曲": self = .trendingSongs
            default: return nil
            }
        }
    }

    struct Page {
        let rows: [Object]
        let continuation: String?
    }

    private let search = MusicSearchService()

    func page(_ data: Data, home: Bool) throws -> Page {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw ParseFailure.invalidResponse
        }

        for key in ["sectionListContinuation", "musicPlaylistShelfContinuation", "musicShelfContinuation"] {
            if let list = object(root, "continuationContents", key), let rows = list["contents"] as? [Object] {
                return Page(rows: rows, continuation: continuation(in: list, rows: rows))
            }
        }
        for key in ["onResponseReceivedActions", "onResponseReceivedEndpoints", "onResponseReceivedCommands"] {
            let actions = root[key] as? [Object] ?? []
            for action in actions {
                if let append = action["appendContinuationItemsAction"] as? Object,
                   let rows = append["continuationItems"] as? [Object] {
                    return Page(rows: rows, continuation: continuation(in: append, rows: rows))
                }
            }
        }

        var lists: [Object] = []
        if let list = object(root, "contents", "sectionListRenderer") { lists.append(list) }
        for key in ["singleColumnBrowseResultsRenderer", "twoColumnBrowseResultsRenderer"] {
            guard let column = object(root, "contents", key) else { continue }
            let tabs = column["tabs"] as? [Object] ?? []
            if let primary = tabs.lazy.compactMap({ object($0, "tabRenderer", "content", "sectionListRenderer") }).first {
                lists.append(primary)
            }
            if let secondary = object(column, "secondaryContents", "sectionListRenderer") { lists.append(secondary) }
        }
        guard !lists.isEmpty else { throw ParseFailure.invalidResponse }
        let rows = lists.flatMap { $0["contents"] as? [Object] ?? [] }
        let trackToken = home ? nil : trackShelves(in: rows).lazy.compactMap { shelf in
            continuation(in: shelf, rows: shelf["contents"] as? [Object] ?? [])
        }.first
        let rowToken = lists.lazy.compactMap { continuation(in: $0, rows: $0["contents"] as? [Object] ?? []) }.first
        return Page(rows: rows, continuation: trackToken ?? rowToken)
    }

    func homeSections(in rows: [Object]) -> [Shelf: MusicHomeSection] {
        var result: [Shelf: MusicHomeSection] = [:]
        for row in rows {
            guard let shelf = (row["musicCarouselShelfRenderer"] ?? row["musicImmersiveCarouselShelfRenderer"]
                               ?? row["musicShelfRenderer"] ?? row["gridRenderer"]) as? Object,
                  let contents = (shelf["contents"] ?? shelf["items"]) as? [Object] else { continue }
            let header = object(shelf, "header", "musicCarouselShelfBasicHeaderRenderer")
                ?? object(shelf, "header", "gridHeaderRenderer") ?? shelf
            let titleRuns = runs(in: header["title"]) + runs(in: header["strapline"])
            let title = text(in: header["title"]) ?? text(in: header["strapline"])
            let endpoint = titleRuns.lazy.compactMap { object($0, "navigationEndpoint", "browseEndpoint")?["browseId"] as? String }.first
            guard let title, let kind = Shelf(title: title, endpoint: endpoint), result[kind] == nil else { continue }
            var ids: Set<String> = []
            let items = contents.compactMap { item(in: $0, videoShelf: kind == .musicVideos) }
                .filter { ids.insert($0.id).inserted }
            if !items.isEmpty { result[kind] = MusicHomeSection(id: kind.rawValue, title: kind.displayTitle, items: items) }
        }
        return result
    }

    func collectionTracks(in rows: [Object]) -> [MusicSearchTrack] {
        let shelfItems = trackShelves(in: rows).flatMap { $0["contents"] as? [Object] ?? [] }
        return (shelfItems.isEmpty ? rows : shelfItems).compactMap { row in
            guard let item = item(in: row, videoShelf: false) else { return nil }
            switch item.destination {
            case .song(let track), .video(let track): return track
            case .collection: return nil
            }
        }
    }

    private func trackShelves(in rows: [Object]) -> [Object] {
        rows.compactMap { ($0["musicPlaylistShelfRenderer"] ?? $0["musicShelfRenderer"]) as? Object }
    }

    private func item(in wrapper: Object, videoShelf: Bool) -> MusicHomeItem? {
        guard let row = (wrapper["musicResponsiveListItemRenderer"] ?? wrapper["musicTwoRowItemRenderer"]) as? Object else { return nil }
        let columns = row["flexColumns"] as? [Object] ?? []
        let titleRuns = columns.first.map(search.columnRuns) ?? runs(in: row["title"])
        let title = titleRuns.first?["text"] as? String ?? text(in: row["title"])
        guard let title, !title.isEmpty else { return nil }
        let subtitleRuns = columns.count > 1 ? columns.dropFirst().flatMap(search.columnRuns) : runs(in: row["subtitle"])
        let subtitle = subtitleRuns.compactMap { $0["text"] as? String }.joined()
        let thumbnail = row["thumbnail"].flatMap(search.findThumbnail(in:))
            ?? row["thumbnailRenderer"].flatMap(search.findThumbnail(in:))
        let overlay = (row["overlay"] ?? row["thumbnailOverlay"]) as? Object
        let play = overlay.flatMap { object($0, "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer", "playNavigationEndpoint") }
        let endpoints = [row["navigationEndpoint"], titleRuns.first?["navigationEndpoint"], play].compactMap { $0 as? Object }

        for navigation in endpoints {
            if let browseID = object(navigation, "browseEndpoint")?["browseId"] as? String,
               let id = collectionID(browseID) {
                return MusicHomeItem(id: id, title: title, subtitle: subtitle, thumbnailURL: thumbnail, destination: .collection(browseID: id))
            }
            if let playlist = object(navigation, "watchPlaylistEndpoint")?["playlistId"] as? String,
               let id = collectionID("VL" + playlist) {
                return MusicHomeItem(id: id, title: title, subtitle: subtitle, thumbnailURL: thumbnail, destination: .collection(browseID: id))
            }
        }

        let watch = endpoints.lazy.compactMap { object($0, "watchEndpoint") }.first { value in
            (value["videoId"] as? String).map(MusicSearchService.isValidVideoID) == true
        }
        let videoType = watch.flatMap {
            object($0, "watchEndpointMusicSupportedConfigs", "watchEndpointMusicConfig")?["musicVideoType"] as? String
        }
        guard videoType != "MUSIC_VIDEO_TYPE_PODCAST_EPISODE" else { return nil }
        let track: MusicSearchTrack
        if !columns.isEmpty, let parsed = search.parseTrack(row) {
            track = parsed
        } else {
            guard let videoID = watch?["videoId"] as? String else { return nil }
            let artists = subtitleRuns.compactMap { run -> (String, String)? in
                guard let channel = object(run, "navigationEndpoint", "browseEndpoint")?["browseId"] as? String,
                      channel.hasPrefix("UC"), let name = run["text"] as? String else { return nil }
                return (name, channel)
            }
            let duration = subtitleRuns.lazy.compactMap { ($0["text"] as? String).flatMap(search.parseDuration) }.first
            track = MusicSearchTrack(id: videoID, title: title, artist: artists.isEmpty ? subtitle : artists.map(\.0).joined(separator: ", "),
                                     artistChannelID: artists.first?.1, thumbnailURL: thumbnail, duration: duration)
        }
        let destination: MusicHomeItem.Destination = videoShelf || videoType == "MUSIC_VIDEO_TYPE_OMV" ? .video(track) : .song(track)
        return MusicHomeItem(id: track.id, title: track.title, subtitle: track.artist,
                             thumbnailURL: track.thumbnailURL ?? thumbnail, destination: destination)
    }

    private func collectionID(_ id: String) -> String? {
        guard id.hasPrefix("VL") || id.hasPrefix("MPRE"), id.utf8.count > 2, id.utf8.count < 200,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { return nil }
        return id
    }

    private func continuation(in list: Object, rows: [Object]) -> String? {
        if let entries = list["continuations"] as? [Object],
           let token = entries.lazy.compactMap({ object($0, "nextContinuationData")?["continuation"] as? String }).first {
            return token
        }
        return rows.reversed().lazy.compactMap {
            object($0, "continuationItemRenderer", "continuationEndpoint", "continuationCommand")?["token"] as? String
        }.first
    }

    private func runs(in value: Any?) -> [Object] {
        (value as? Object)?["runs"] as? [Object] ?? []
    }

    private func text(in value: Any?) -> String? {
        guard let field = value as? Object else { return nil }
        let text = (field["simpleText"] as? String ?? runs(in: field).compactMap { $0["text"] as? String }.joined())
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func object(_ root: Object, _ path: String...) -> Object? {
        path.reduce(Optional(root)) { parent, key in parent?[key] as? Object }
    }

    private enum ParseFailure: LocalizedError {
        case invalidResponse

        var errorDescription: String? { String(localized: "Could not read YouTube Music recommendations.") }
    }
}
