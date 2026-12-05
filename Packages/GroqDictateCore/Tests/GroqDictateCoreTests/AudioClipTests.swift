#if canImport(AVFoundation)
import AVFoundation
import XCTest
@testable import GroqDictateCore

final class AudioClipTests: XCTestCase {
    func testSlicesVariableBitrateFLACAtExactTimeRange() async throws {
        let sampleRate = 16_000.0
        let totalFrames = AVAudioFrameCount(Int(sampleRate) * 12)
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])

        // High-bitrate noise (0-8s), low-bitrate silence (8-10s), then a tone (10-12s)
        // so average-bitrate seeking lands in silence instead of the tone.
        var seed: UInt64 = 12_345
        for index in 0..<Int(totalFrames) {
            let t = Double(index) / sampleRate
            if t < 8.0 {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                samples[index] = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: seed >> 32))) / Float(Int32.max) * 0.8
            } else if t < 10.0 {
                samples[index] = 0
            } else {
                samples[index] = Float(sin(2.0 * .pi * 440.0 * t)) * 0.5
            }
        }

        let flacURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-clip-vbr-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: flacURL) }
        do {
            let writer = try AVAudioFile(
                forWriting: flacURL,
                settings: [
                    AVFormatIDKey: kAudioFormatFLAC,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try writer.write(from: buffer)
        }

        let exportedURL = await AudioClip.m4a(from: flacURL, range: 10.0...12.5)
        let clipURL = try XCTUnwrap(exportedURL)
        defer { try? FileManager.default.removeItem(at: clipURL) }

        let reader = try AVAudioFile(forReading: clipURL)
        let duration = Double(reader.length) / reader.processingFormat.sampleRate
        XCTAssertEqual(duration, 2.0, accuracy: 0.1, "clip past EOF should end at the 12s file boundary")

        let readBuffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(reader.length))
        )
        try reader.read(into: readBuffer)
        let channel = try XCTUnwrap(readBuffer.floatChannelData?[0])
        let headCount = min(Int(readBuffer.frameLength), Int(sampleRate * 0.5))
        let sumSquares = (0..<headCount).reduce(Float(0)) { $0 + channel[$1] * channel[$1] }
        let headRMS = sqrt(sumSquares / Float(max(1, headCount)))
        XCTAssertGreaterThan(headRMS, 0.25, "slice at 10.0s must start on the tone (RMS ~0.35), not the preceding silence")
    }
}
#endif
