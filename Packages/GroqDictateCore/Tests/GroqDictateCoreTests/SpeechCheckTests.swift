#if canImport(AVFoundation) && canImport(CoreML)
import AVFoundation
import XCTest
@testable import GroqDictateCore

final class SpeechCheckTests: XCTestCase {
    func testChunksAreTheFilesSamplesInDetectorSizedPieces() throws {
        let sampleRate = 16_000.0
        let frames = AVAudioFrameCount(sampleRate * 20.3)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let written = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) {
            written[index] = Float(sin(2.0 * .pi * 220.0 * Double(index) / sampleRate)) * 0.5
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chunks-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let writer = try AVAudioFile(
                forWriting: url,
                settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try writer.write(from: buffer)
        }
        let whole = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        try AVAudioFile(forReading: url).read(into: whole)
        let samples = Array(UnsafeBufferPointer(start: try XCTUnwrap(whole.floatChannelData?[0]), count: Int(whole.frameLength)))

        func chunks(from start: Double, to end: Double) throws -> [[Float]] {
            let reader = try XCTUnwrap(Silero.Chunks(of: AVAudioFile(forReading: url), from: start, to: end))
            var chunks: [[Float]] = []
            while let chunk = try reader.next() { chunks.append(chunk) }
            return chunks
        }

        let all = try chunks(from: 0, to: 20.3)
        XCTAssertEqual(all.dropLast().map(\.count), Array(repeating: Silero.chunkSize, count: all.count - 1))
        XCTAssertEqual(all.flatMap { $0 }, samples, "every sample, in order, once")

        let middle = try chunks(from: 5, to: 10)
        XCTAssertEqual(middle.flatMap { $0 }, Array(samples[80_000..<160_000]))
    }
}
#endif
