import Foundation
#if canImport(CoreML)
import AVFoundation
import CoreML
#endif

/// One window of the voice detector: how sure it is that someone speaks.
public struct SpeechWindow: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let confidence: Double

    public init(start: Double, end: Double, confidence: Double) {
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

public enum SpeechCheck {
    /// Silero's probability that a window holds speech. Calibrated on the
    /// user's recordings (docs/transcript-cleanup.md).
    public static let threshold = 0.5

    /// Seconds Silero hears before a stretch starts. With less, it
    /// answered differently from a whole-file pass on more of the user's
    /// recordings (docs/transcript-cleanup.md).
    public static let preroll = 10.0

    /// Seconds of voice in the range; with no windows there (a range past
    /// the audio's end), all of it counts, erring toward keeping and
    /// resending text.
    public static func voicedSeconds(
        in range: ClosedRange<Double>,
        windows: [SpeechWindow],
        threshold: Double = threshold
    ) -> Double {
        let lower = range.lowerBound, upper = range.upperBound
        guard !windows.isEmpty else { return upper - lower }
        return windows
            .filter { $0.confidence >= threshold }
            .map { max(0, min($0.end, upper) - max($0.start, lower)) }
            .reduce(0, +)
    }

    #if canImport(CoreML)
    /// True when the bundled Silero Core ML model loaded cleanly.
    public static var isModelLoaded: Bool { Silero.model != nil }

    /// For each range, seconds of voice in it; nil when the audio or the
    /// model can't be read, and then nothing is removed.
    public static func voicedSeconds(in ranges: [ClosedRange<Double>], fileURL: URL) async -> [Double]? {
        await Task.detached(priority: .userInitiated) {
            guard let file = try? AVAudioFile(forReading: fileURL) else { return nil }
            let duration = Double(file.length) / file.processingFormat.sampleRate
            var answers: [Double] = []
            for range in ranges {
                let lower = Silero.gridStart(at: max(0, range.lowerBound - preroll))
                let upper = max(lower, min(duration, range.upperBound + 1))
                guard let windows = await windows(in: file, from: lower, to: upper) else { return nil }
                answers.append(voicedSeconds(in: range, windows: windows))
            }
            return answers
        }.value
    }

    /// Seconds of voice in the whole file; nil when the audio or the model
    /// can't be read.
    public static func voicedSeconds(in fileURL: URL) async -> Double? {
        let check = Task.detached(priority: .userInitiated) { () -> Double? in
            guard let file = try? AVAudioFile(forReading: fileURL) else { return nil }
            let duration = Double(file.length) / file.processingFormat.sampleRate
            guard let windows = await windows(in: file, from: 0, to: duration) else { return nil }
            return voicedSeconds(in: 0...duration, windows: windows)
        }
        return await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
    }

    /// Runs Silero over part of a file in 256 ms windows. Window times are
    /// seconds into the file.
    public static func windows(in file: AVAudioFile, from start: Double, to end: Double) async -> [SpeechWindow]? {
        guard let model = Silero.model,
              let chunks = Silero.Chunks(of: file, from: start, to: end)
        else { return nil }
        var detector = Silero(model: model)
        var windows: [SpeechWindow] = []
        var offset = 0
        do {
            while let chunk = try chunks.next() {
                if Task.isCancelled { return nil }
                guard let probability = await detector.probability(of: chunk[...]) else { return nil }
                let windowStart = start + Double(offset) / Silero.sampleRate
                windows.append(SpeechWindow(
                    start: windowStart,
                    end: windowStart + Double(chunk.count) / Silero.sampleRate,
                    confidence: probability
                ))
                offset += chunk.count
            }
        } catch {
            return nil
        }
        return windows
    }
    #endif
}

#if canImport(CoreML)
/// Silero VAD v6.2.1 as Core ML (CPU-only: iOS refuses GPU work in background).
public struct Silero {
    public static let sampleRate = 16_000.0
    public static let chunkSize = 4096
    private static let contextSize = 64
    private static let stateSize = 128

    public static func gridStart(at seconds: Double) -> Double {
        let window = Double(chunkSize) / sampleRate
        return (seconds / window).rounded(.down) * window
    }

    public static let model: MLModel? = {
        let url = Bundle.module.url(forResource: "silero-vad", withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: "silero-vad", withExtension: "mlmodelc")
        guard let url else { return nil }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        return try? MLModel(contentsOf: url, configuration: configuration)
    }()

    private let model: MLModel
    private var context = [Float](repeating: 0, count: contextSize)
    private var hidden = [Float](repeating: 0, count: stateSize)
    private var cell = [Float](repeating: 0, count: stateSize)

    public init(model: MLModel) {
        self.model = model
    }

    public mutating func probability(of chunk: ArraySlice<Float>) async -> Double? {
        do {
            let audio = try MLMultiArray(shape: [1, NSNumber(value: Self.contextSize + Self.chunkSize)], dataType: .float32)
            let padded = Array(chunk) + [Float](repeating: 0, count: Self.chunkSize - chunk.count)
            Self.fill(audio, with: context + padded)
            let hiddenInput = try MLMultiArray(shape: [1, NSNumber(value: Self.stateSize)], dataType: .float32)
            let cellInput = try MLMultiArray(shape: [1, NSNumber(value: Self.stateSize)], dataType: .float32)
            Self.fill(hiddenInput, with: hidden)
            Self.fill(cellInput, with: cell)
            let output = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "audio_input": audio, "hidden_state": hiddenInput, "cell_state": cellInput,
            ]))
            guard let probability = output.featureValue(for: "vad_output")?.multiArrayValue,
                  let newHidden = output.featureValue(for: "new_hidden_state")?.multiArrayValue,
                  let newCell = output.featureValue(for: "new_cell_state")?.multiArrayValue
            else { return nil }
            hidden = Self.values(of: newHidden)
            cell = Self.values(of: newCell)
            context = Array(padded.suffix(Self.contextSize))
            return probability[0].doubleValue
        } catch {
            return nil
        }
    }

    /// A stretch of a file as 16 kHz mono samples, one `chunkSize` at a time,
    /// so memory stays the same however long it is (iOS ends the keyboard
    /// extension past 77 MB on the XR).
    final class Chunks {
        private static let blockSize = AVAudioFrameCount(16_384)
        private let file: AVAudioFile
        private let converter: AVAudioConverter
        private let target: AVAudioFormat
        private var remaining: AVAudioFrameCount
        private var pending: [Float] = []
        private var ended = false

        init?(of file: AVAudioFile, from start: Double, to end: Double) {
            let format = file.processingFormat
            guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Silero.sampleRate, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: format, to: target)
            else { return nil }
            self.file = file
            self.converter = converter
            self.target = target
            file.framePosition = AVAudioFramePosition(start * format.sampleRate)
            remaining = AVAudioFrameCount(max(0, end - start) * format.sampleRate)
        }

        /// The next `chunkSize` samples (fewer for the last), or nil at the end.
        func next() throws -> [Float]? {
            while pending.count < Silero.chunkSize, !ended { try decodeBlock() }
            guard !pending.isEmpty else { return nil }
            let chunk = Array(pending.prefix(Silero.chunkSize))
            pending.removeFirst(chunk.count)
            return chunk
        }

        private func decodeBlock() throws {
            let format = file.processingFormat
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: Self.blockSize) else {
                throw CocoaError(.fileReadUnknown)
            }
            var readFailed = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { [self] _, inputStatus in
                let count = min(remaining, Self.blockSize)
                guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: count)
                } catch {
                    readFailed = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                guard input.frameLength > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                remaining -= min(remaining, input.frameLength)
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error, !readFailed, let channel = output.floatChannelData else {
                throw error ?? CocoaError(.fileReadCorruptFile)
            }
            pending.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
            if status == .endOfStream || output.frameLength == 0 { ended = true }
        }
    }

    private static func fill(_ array: MLMultiArray, with values: [Float]) {
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: values.count)
        for index in values.indices { pointer[index] = values[index] }
    }

    private static func values(of array: MLMultiArray) -> [Float] {
        (0..<array.count).map { array[$0].floatValue }
    }
}
#endif
