import Foundation

/// A pure-audio source that can be handed to the native Music player.
nonisolated struct MusicAudioCandidate: Sendable {
    enum Kind: String, Sendable {
        case directAAC = "AAC"
        case hlsAudio = "HLS audio"
    }

    let url: URL
    let formatID: String
    let kind: Kind
    let bitrate: MusicAudioBitrate?

    static func directAAC(from formats: [VideoFormat]) -> [Self] {
        formats.sorted { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) }.compactMap { format in
            let mimeType = format.mimeType.lowercased()
            guard format.isAudioOnly, !format.containsBothTracks,
                  mimeType.hasPrefix("audio/mp4"),
                  !mimeType.contains("codecs=") || mimeType.contains("mp4a.40."),
                  let url = httpsURL(format.url) else { return nil }
            let bitrate = format.bitrate.flatMap {
                MusicAudioBitrate(kilobitsPerSecond: Double($0) / 1_000, source: .directTrackMetadata)
            }
            return Self(url: url, formatID: format.id, kind: .directAAC, bitrate: bitrate)
        }
    }

    static func fromProbe(_ formats: [RemoteFormat]) -> [Self] {
        var direct: [Self] = []
        var hls: [Self] = []
        for format in formats.reversed() {
            guard !format.hasVideo, format.width == nil, format.height == nil,
                  let url = httpsURL(format.url) else { continue }
            let codec = format.acodec?.lowercased()
            let isAAC = codec == "aac" || codec?.hasPrefix("mp4a.40.") == true
            if format.protocolKind == .https, format.rawProtocol == "https", format.isAudioOnly, isAAC {
                let bitrate = format.abr.flatMap { MusicAudioBitrate(kilobitsPerSecond: $0, source: .directTrackMetadata) }
                direct.append(Self(url: url, formatID: format.id, kind: .directAAC, bitrate: bitrate))
            } else if format.protocolKind == .hls, format.isHLSAudioRendition,
                      (codec == nil || isAAC), url != format.manifestURL {
                let bitrate = (format.abr ?? format.tbr).flatMap {
                    MusicAudioBitrate(kilobitsPerSecond: $0, source: .hlsFormatMetadata)
                }
                hls.append(Self(url: url, formatID: format.id, kind: .hlsAudio, bitrate: bitrate))
            }
        }
        return direct + hls
    }

    private static func httpsURL(_ url: URL?) -> URL? {
        guard let url, url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }
}
