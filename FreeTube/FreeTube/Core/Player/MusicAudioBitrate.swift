import Foundation

/// Bitrate for the selected audio rendition, including where the number came from.
nonisolated struct MusicAudioBitrate: Equatable, Sendable {
    enum Source: String, Sendable {
        case directTrackMetadata = "direct track metadata"
        case audioTrackAverage = "AVPlayer audio track average"
        case localTrackEstimate = "local audio track estimated data rate"
        case hlsFormatMetadata = "HLS format metadata"
        case hlsAverageBandwidth = "HLS advertised average bandwidth"
        case hlsDownloadedMedia = "HLS downloaded bytes per media second"
    }

    let kilobitsPerSecond: Int
    let source: Source

    var isEstimated: Bool {
        source != .directTrackMetadata && source != .audioTrackAverage
    }

    init?(kilobitsPerSecond value: Double, source: Source) {
        guard let rounded = Int(exactly: value.rounded()), rounded > 0 else { return nil }
        kilobitsPerSecond = rounded
        self.source = source
    }

    static func hls(
        audioAverageBps: Double, formatEstimate: Self?, advertisedAverageBps: Double,
        downloadedBytes: Int64, downloadedDuration: TimeInterval
    ) -> Self? {
        if let average = Self(kilobitsPerSecond: audioAverageBps / 1_000, source: .audioTrackAverage) { return average }
        if let formatEstimate { return formatEstimate }
        if let advertised = Self(kilobitsPerSecond: advertisedAverageBps / 1_000, source: .hlsAverageBandwidth) {
            return advertised
        }
        // A short sample can be dominated by playlist and container overhead.
        guard downloadedBytes > 0, downloadedDuration.isFinite, downloadedDuration >= 5 else { return nil }
        let rate = Double(downloadedBytes) * 8 / downloadedDuration / 1_000
        return Self(kilobitsPerSecond: rate, source: .hlsDownloadedMedia)
    }
}
