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

/// The last few seconds of loudness, oldest first: what a waveform shows live
/// and holds still once the take stops.
public struct WaveformReadings: Equatable, Codable, Sendable {
    public static let count = 64
    /// Seconds between readings (about 12 a second), so 64 readings span about 5 seconds.
    public static let interval: TimeInterval = 0.085

    public private(set) var values: [Float]

    public init() {
        values = Array(repeating: 0, count: Self.count)
    }

    /// Saved readings always come back as exactly `count`.
    public init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self).decode([Float].self, forKey: .values)
        values = Array(repeating: 0, count: max(0, Self.count - saved.count)) + saved.suffix(Self.count)
    }

    public mutating func append(_ level: Float) {
        values.removeFirst()
        values.append(min(max(level, 0), 1))
    }
}

/// The hairline waveform's bars, shared by the Mac panel, the iPhone dock and
/// the keyboard. Each draws `bars` with its own colours.
public enum WaveformShape {
    public enum Mode: Equatable, Sendable {
        /// Nothing to show: a dotted line.
        case rest
        /// The mic is open.
        case live
        /// Transcribing: the take held still, a light passing over it `elapsed` seconds into the sweep.
        case sweep(elapsed: TimeInterval)
        /// The take, held still.
        case held
    }

    public struct Bar: Equatable, Sendable {
        /// Half the bar's height as a share of the space above the centre line; 0 draws a dot.
        public let height: Double
        public let opacity: Double
        /// Drawn in the live colour rather than ink.
        public let isLive: Bool
    }

    /// The least space from one bar to the next; a wide view spreads its 64 bars further apart.
    public static let pitch: Double = 3.4
    public static let strokeWidth: Double = 1.5

    /// Readings above this mean the mic heard something.
    static let heardThreshold: Float = 0.03

    public static func barCount(width: Double) -> Int {
        min(WaveformReadings.count, max(16, Int(width / pitch)))
    }

    /// One bar per reading, the most recent at the right.
    public static func bars(_ mode: Mode, readings: [Float], count: Int) -> [Bar] {
        guard count > 0 else { return [] }
        let recent = Array(readings.suffix(count))
        let samples = Array(repeating: Float(0), count: count - recent.count) + recent
        let heard = samples.contains { $0 > heardThreshold }

        return samples.indices.map { index in
            let level = Double(min(max(samples[index], 0), 1))
            let taper = pow(sin(Double.pi * (Double(index) + 0.5) / Double(count)), 0.6)
            switch mode {
            case .rest:
                return Bar(height: 0, opacity: 0.28, isLive: false)
            case .live:
                return Bar(height: (0.08 + 0.92 * level) * taper, opacity: level > 0.02 ? 0.55 + 0.45 * level : 0.38, isLive: true)
            case .held:
                return heard
                    ? Bar(height: (0.12 + 0.78 * level) * taper, opacity: 0.40, isLive: false)
                    : Bar(height: 0, opacity: 0.28, isLive: false)
            case .sweep(let elapsed):
                let position = count > 1 ? Double(index) / Double(count - 1) : 0.5
                let centre = (elapsed * 0.65).truncatingRemainder(dividingBy: 1.3) - 0.15
                let distance = (position - centre) / 0.18
                let glow = 0.22 + 0.74 * exp(-distance * distance)
                return Bar(height: heard ? (0.12 + 0.78 * level) * taper : 0, opacity: glow, isLive: false)
            }
        }
    }
}
