import Foundation

/// Metrics for one download attempt. HLS reports FFmpeg output, so those readings are estimates.
nonisolated struct MusicTransferProgress: Equatable, Sendable {
    let fraction: Double?
    let bytesPerSecond: Int64?
    let isEstimated: Bool
    let isSpeedEstimated: Bool

    struct Sample: Sendable {
        let bytes: Int64?
        let fraction: Double?

        static func hls(log: String, duration: TimeInterval?) -> Self? {
            var bytes: Int64?
            var seconds: TimeInterval?
            var latest: Self?
            let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
            for line in lines.dropLast() {
                let fields = line.split(separator: "=", maxSplits: 1)
                guard fields.count == 2 else { continue }
                switch fields[0] {
                case "total_size": bytes = Int64(fields[1]).flatMap { $0 > 0 ? $0 : nil }
                case "out_time_us": seconds = Double(fields[1]).flatMap { $0.isFinite ? max(0, $0) / 1_000_000 : nil }
                case "progress" where fields[1] == "continue" || fields[1] == "end":
                    let fraction = duration.flatMap { total in
                        total.isFinite && total > 0 ? seconds.map { $0 / total } : nil
                    }
                    if bytes != nil || fraction != nil { latest = Self(bytes: bytes, fraction: fraction) }
                    bytes = nil
                    seconds = nil
                default: break
                }
            }
            return latest
        }
    }

    struct Meter {
        private var lastIncrease: (bytes: Int64, at: ContinuousClock.Instant)
        private var rate: Int64?

        init(at start: ContinuousClock.Instant = .now) {
            lastIncrease = (0, start)
        }

        mutating func progress(
            for sample: Sample, estimated: Bool, speedEstimated: Bool? = nil, at now: ContinuousClock.Instant = .now
        ) -> MusicTransferProgress {
            if let bytes = sample.bytes, bytes > lastIncrease.bytes {
                let elapsed = lastIncrease.at.duration(to: now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                if seconds > 0 {
                    rate = Int64(exactly: (Double(bytes - lastIncrease.bytes) / seconds).rounded())
                        .flatMap { $0 > 0 ? $0 : nil }
                    lastIncrease = (bytes, now)
                }
            } else if lastIncrease.at.duration(to: now) >= .seconds(2) {
                rate = nil
            }
            let fraction = sample.fraction.flatMap { $0.isFinite ? min(max(0, $0), 0.99) : nil }
            return MusicTransferProgress(fraction: fraction, bytesPerSecond: rate, isEstimated: estimated,
                                         isSpeedEstimated: speedEstimated ?? estimated)
        }
    }
}
