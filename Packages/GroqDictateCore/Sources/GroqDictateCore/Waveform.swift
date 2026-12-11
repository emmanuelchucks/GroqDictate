import Foundation

/// Mic loudness on the 0...1 scale every waveform draws: RMS over a 40 dB window.
public struct LoudnessScale: Sendable {
    /// The quietest level that still draws, in dBFS. The loudest is 40 dB above it.
    public let floor: Float

    /// A mic with the system's input processing: the Mac's AudioQueue and the iPhone app's recorder.
    public static let mic = LoudnessScale(floor: -50)
    /// WebKit's raw mic in the keyboard, which arrives with no gain control.
    public static let webKitMic = LoudnessScale(floor: -70)

    public func level(dBFS: Float) -> Float {
        min(max((dBFS - floor) / 40, 0), 1)
    }

    public func level(rms: Float) -> Float {
        level(dBFS: 20 * log10(max(rms, 1e-6)))
    }
}

/// The last few seconds of loudness, oldest first, one reading per
/// `interval`: what a waveform glides through live and holds still once the
/// take stops. Each reading is the average loudness over its interval, eased
/// (a rise shows at once, a fall settles over `fallTime`), and stamped with
/// the time its interval ended, so the bars can be placed by time.
public struct WaveformReadings: Equatable, Codable, Sendable {
    /// More than the widest waveform shows (about 300 pt is 90 bars), plus the
    /// readings still behind `displayLag` and a buffer's worth arriving at once,
    /// so the oldest drop out past the left edge rather than inside it.
    public static let count = 128
    /// 20 readings a second.
    public static let interval: TimeInterval = 0.05
    /// Live bars are drawn this far behind now, so there's always a reading to
    /// glide into: the Mac's audio arrives every 128 ms, the keyboard's every 85 ms.
    public static let displayLag: TimeInterval = 0.2
    static let fallTime: TimeInterval = 0.15

    public private(set) var values: [Float]
    /// When the newest reading's interval ended, on the system uptime clock.
    public private(set) var newestAt: TimeInterval
    private var eased: Float = 0
    private var partialPower: Double = 0
    private var partialFrames = 0

    private enum CodingKeys: String, CodingKey { case values, newestAt }

    /// Silence filling the whole span up to `time`, so a live waveform starts as a full baseline.
    public init(endingAt time: TimeInterval = 0) {
        values = Array(repeating: 0, count: Self.count)
        newestAt = time
    }

    /// Saved readings always come back as exactly `count`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try container.decode([Float].self, forKey: .values)
        values = Array(repeating: 0, count: max(0, Self.count - saved.count)) + saved.suffix(Self.count)
        newestAt = try container.decodeIfPresent(TimeInterval.self, forKey: .newestAt) ?? 0
    }

    /// One reading for the interval ending at `time`, already on the 0...1 scale.
    public mutating func append(_ level: Float, at time: TimeInterval) {
        let level = min(max(level, 0), 1)
        eased = level >= eased ? level : level + (eased - level) * Float(exp(-Self.interval / Self.fallTime))
        values.removeFirst()
        values.append(eased)
        newestAt = time
    }

    /// Raw audio ending at `time`: a reading for every whole `interval` of it,
    /// carrying the rest over to the next call.
    public mutating func append(
        samples: UnsafeBufferPointer<Int16>,
        sampleRate: Double,
        endingAt time: TimeInterval,
        scale: LoudnessScale
    ) {
        let perReading = max(1, Int(sampleRate * Self.interval))
        for (index, sample) in samples.enumerated() {
            let value = Double(sample) / 32768
            partialPower += value * value
            partialFrames += 1
            guard partialFrames == perReading else { continue }
            let rms = Float((partialPower / Double(perReading)).squareRoot())
            append(scale.level(rms: rms), at: time - Double(samples.count - 1 - index) / sampleRate)
            partialPower = 0
            partialFrames = 0
        }
    }
}

/// The hairline waveform's bars, shared by the Mac panel, the iPhone dock and
/// the keyboard. Each draws `bars` with its own colours.
public enum WaveformShape {
    public enum Mode: Equatable, Sendable {
        /// Nothing to show: a dotted line.
        case rest
        /// The mic is open: the bars glide left as time passes.
        case live
        /// Transcribing: the take held still, a light passing over it `elapsed` seconds into the sweep.
        case sweep(elapsed: TimeInterval)
        /// The take, held still.
        case held
    }

    public struct Bar: Equatable, Sendable {
        /// Centre of the bar, in points from the left edge.
        public let x: Double
        /// Half the bar's height as a share of the space above the centre line; 0 draws a dot.
        public let height: Double
        public let opacity: Double
        /// Drawn in the live colour rather than ink.
        public let isLive: Bool
    }

    /// Points from one bar to the next.
    public static let pitch: Double = 3.4

    /// `pitch` rounded to whole pixels on a screen of `scale` (3 on the Mac's
    /// 1x monitor), so gliding bars stay evenly spaced once snapped to pixels.
    public static func pitch(onScale scale: Double) -> Double {
        guard scale > 0 else { return pitch }
        return max(1, (pitch * scale).rounded()) / scale
    }
    public static let strokeWidth: Double = 1.5

    /// Readings above this mean the mic heard something.
    static let heardThreshold: Float = 0.03

    /// The bars across `width` at `time`: each reading sits as far left of the
    /// right edge as the time since it, so as `time` moves on they glide.
    /// Draw live bars at `now - WaveformReadings.displayLag`, and a held take
    /// at the moment it stopped (or its newest reading).
    public static func bars(
        _ mode: Mode,
        readings: WaveformReadings,
        at time: TimeInterval,
        width: Double,
        pitch: Double = WaveformShape.pitch
    ) -> [Bar] {
        let left = strokeWidth / 2
        let right = width - strokeWidth / 2
        guard right > left else { return [] }
        let span = right - left

        func taper(_ x: Double) -> Double {
            pow(max(0, sin(Double.pi * (x - left) / span)), 0.6)
        }
        func glow(_ x: Double, _ elapsed: TimeInterval) -> Double {
            let centre = (elapsed * 0.65).truncatingRemainder(dividingBy: 1.3) - 0.15
            let distance = ((x - left) / span - centre) / 0.18
            return 0.22 + 0.74 * exp(-distance * distance)
        }

        func dots(_ opacity: (Double) -> Double) -> [Bar] {
            stride(from: right, through: left, by: -pitch).reversed().map {
                Bar(x: $0, height: 0, opacity: opacity($0), isLive: false)
            }
        }

        let values = readings.values
        let heard = values.contains { $0 > heardThreshold }
        switch mode {
        case .rest:
            return dots { _ in 0.28 }
        case .held where !heard:
            return dots { _ in 0.28 }
        case .sweep(let elapsed) where !heard:
            return dots { glow($0, elapsed) }
        case .live, .held, .sweep:
            break
        }

        var bars: [Bar] = []
        for (index, value) in values.enumerated() {
            let readingAt = readings.newestAt - Double(values.count - 1 - index) * WaveformReadings.interval
            let x = right - (time - readingAt) / WaveformReadings.interval * pitch
            guard x >= left, x <= right else { continue }
            let level = Double(min(max(value, 0), 1))
            switch mode {
            case .rest:
                break
            case .live:
                bars.append(Bar(x: x, height: (0.08 + 0.92 * level) * taper(x), opacity: level > 0.02 ? 0.55 + 0.45 * level : 0.38, isLive: true))
            case .held:
                bars.append(Bar(x: x, height: (0.12 + 0.78 * level) * taper(x), opacity: 0.40, isLive: false))
            case .sweep(let elapsed):
                bars.append(Bar(x: x, height: (0.12 + 0.78 * level) * taper(x), opacity: glow(x, elapsed), isLive: false))
            }
        }
        if case .live = mode {
            // Audio that stopped arriving glides by as baseline, rather than leaving the line empty.
            let stepsBehind = (time - readings.newestAt) / WaveformReadings.interval
            let first = max(1, Int((stepsBehind - span / pitch).rounded(.up)))
            let last = Int((stepsBehind + 1e-9).rounded(.down))
            if first <= last {
                for step in first...last {
                    let x = right - (stepsBehind - Double(step)) * pitch
                    guard x >= left else { continue }
                    bars.append(Bar(x: x, height: 0.08 * taper(x), opacity: 0.38, isLive: true))
                }
            }
        }
        return bars
    }
}
