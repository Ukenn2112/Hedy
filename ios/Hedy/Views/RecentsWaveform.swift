import Accelerate
import AVFoundation
import SwiftUI

/// Peak levels of a recording, read once off the main thread and cached.
@MainActor
enum WaveformPeaks {
    /// Buckets per file; views resample to the bars that fit their width.
    nonisolated static let resolution = 240
    private static var cache: [URL: [Float]] = [:]

    static func cached(_ url: URL) -> [Float]? { cache[url] }

    static func load(_ url: URL) async -> [Float] {
        if let peaks = cache[url] { return peaks }
        let peaks = await Task.detached(priority: .userInitiated) { compute(url, buckets: resolution) }.value
        cache[url] = peaks
        return peaks
    }

    /// The loudest sample of each bucket across all channels, scaled so the
    /// loudest bucket is 1 and lifted a little so quiet speech stays visible.
    nonisolated static func compute(_ url: URL, buckets: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return [] }
        let total = file.length
        let chunk: AVAudioFrameCount = 1 << 16
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { return [] }
        let perBucket = Double(total) / Double(buckets)
        var peaks = [Float](repeating: 0, count: buckets)
        var position: AVAudioFramePosition = 0
        while position < total {
            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(chunk), total - position)))
            } catch { break }
            let n = Int(buffer.frameLength)
            guard n > 0, let channels = buffer.floatChannelData else { break }
            var i = 0
            while i < n {
                let bucket = min(buckets - 1, Int(Double(position + Int64(i)) / perBucket))
                let end = min(n, Int((Double(bucket + 1) * perBucket).rounded(.up)) - Int(position))
                let count = max(1, end - i)
                for c in 0..<Int(buffer.format.channelCount) {
                    var m: Float = 0
                    vDSP_maxmgv(channels[c] + i, 1, &m, vDSP_Length(count))
                    peaks[bucket] = max(peaks[bucket], m)
                }
                i += count
            }
            position += Int64(n)
        }
        guard let loudest = peaks.max(), loudest > 0 else { return peaks }
        return peaks.map { pow($0 / loudest, 0.7) }
    }
}

/// A recording's waveform as rounded bars. With `progress`, bars before it
/// use `played` and the rest `rest`; without, every bar uses `played`. The bars
/// grow from the centre line, left to right, once the levels are read.
struct RecordingWaveform: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let url: URL
    var progress: Double?
    var barWidth: CGFloat = 3
    var barSpacing: CGFloat = 3
    /// The tallest bar as a fraction of the height.
    var fill: CGFloat = 0.8
    var played: Color = .primary
    var rest: Color = Color(.systemGray3)
    @State private var peaks: [Float]?
    @State private var grown = false

    init(url: URL, progress: Double? = nil, barWidth: CGFloat = 3, barSpacing: CGFloat = 3, fill: CGFloat = 0.8,
         played: Color = .primary, rest: Color = Color(.systemGray3), grows: Bool = true) {
        self.url = url
        self.progress = progress
        self.barWidth = barWidth
        self.barSpacing = barSpacing
        self.fill = fill
        self.played = played
        self.rest = rest
        _peaks = State(initialValue: WaveformPeaks.cached(url))
        _grown = State(initialValue: !grows)
    }

    var body: some View {
        WaveformBars(peaks: peaks ?? [], growth: grown ? 1 : 0, split: progress ?? 1, splits: progress != nil,
                     barWidth: barWidth, barSpacing: barSpacing, fill: fill, played: played, rest: rest)
            .accessibilityHidden(true)
            .task(id: url) {
                if peaks == nil { peaks = await WaveformPeaks.load(url) }
                guard !grown else { return }
                if reduceMotion {
                    grown = true
                } else {
                    withAnimation(.smooth(duration: 0.9).delay(0.1)) { grown = true }
                }
            }
    }
}

/// The bars themselves; `growth` and `split` animate (the bars rising in, the
/// played colour sliding on a seek).
private struct WaveformBars: View, Animatable {
    let peaks: [Float]
    var growth: Double
    var split: Double
    let splits: Bool
    let barWidth: CGFloat
    let barSpacing: CGFloat
    let fill: CGFloat
    let played: Color
    let rest: Color

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(growth, split) }
        set { (growth, split) = (newValue.first, newValue.second) }
    }

    /// How far behind the first bar the last one starts, as a share of the animation.
    private static let stagger = 0.5

    var body: some View {
        Canvas { context, size in
            let count = max(1, Int((size.width + barSpacing) / (barWidth + barSpacing)))
            let gap = count > 1 ? (size.width - CGFloat(count) * barWidth) / CGFloat(count - 1) : 0
            let splitX = split * size.width
            for i in 0..<count {
                // Each bar's own 0…1, starting a little after the one before it.
                let start = Double(i) / Double(count) * Self.stagger
                let t = min(max((growth - start) / (1 - Self.stagger), 0), 1)
                let eased = 1 - pow(1 - t, 3)
                let level = CGFloat(level(i, of: count)) * CGFloat(eased)
                let height = max(barWidth, level * size.height * fill)
                let x = CGFloat(i) * (barWidth + gap)
                let rect = CGRect(x: x, y: (size.height - height) / 2, width: barWidth, height: height)
                let color = !splits || x + barWidth / 2 <= splitX ? played : rest
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
            }
        }
    }

    /// The loudest peak in bar `i`'s share of the buckets.
    private func level(_ i: Int, of count: Int) -> Float {
        guard !peaks.isEmpty else { return 0 }
        let lo = i * peaks.count / count
        let hi = max(lo + 1, (i + 1) * peaks.count / count)
        return peaks[lo..<min(hi, peaks.count)].max() ?? 0
    }
}

/// Recording and call durations as the Phone app writes them.
enum RecordingTime {
    /// "4:12", "1:02:09".
    static func clock(_ t: TimeInterval) -> String {
        let d = Duration.seconds(Int(max(0, t).rounded(.down)))
        return d.formatted(.time(pattern: t >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    /// "12 min, 48 sec" (zh "12分钟48秒").
    static func spoken(_ t: TimeInterval) -> String {
        Duration.seconds(Int(max(0, t).rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}
