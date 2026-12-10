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

    func testUploadAudioIsAACAtAQuarterOfLosslessAndKeepsTheSound() throws {
        let sampleRate = 16_000.0
        let frames = AVAudioFrameCount(sampleRate * 10)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) {
            samples[index] = Float(sin(2.0 * .pi * 300.0 * Double(index) / sampleRate)) * 0.5
        }
        let directory = FileManager.default.temporaryDirectory
        let wavURL = directory.appendingPathComponent("upload-\(UUID().uuidString).wav")
        let m4aURL = directory.appendingPathComponent("upload-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: wavURL)
            try? FileManager.default.removeItem(at: m4aURL)
        }
        do {
            let writer = try AVAudioFile(
                forWriting: wavURL,
                settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try writer.write(from: buffer)
        }

        try UploadAudio.encode(wavURL, to: m4aURL)

        let reader = try AVAudioFile(forReading: m4aURL)
        XCTAssertEqual(reader.fileFormat.settings[AVFormatIDKey] as? UInt32, kAudioFormatMPEG4AAC)
        XCTAssertEqual(Double(reader.length) / reader.processingFormat.sampleRate, 10, accuracy: 0.1)
        let wavBytes = try XCTUnwrap(try wavURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let m4aBytes = try XCTUnwrap(try m4aURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertLessThan(m4aBytes, wavBytes / 6, "32 kbps plus the container, against 256 kbps")
        let decoded = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(reader.length)))
        try reader.read(into: decoded)
        let channel = try XCTUnwrap(decoded.floatChannelData?[0])
        let middle = Int(decoded.frameLength) / 2
        let rms = sqrt((middle..<middle + 1600).reduce(Float(0)) { $0 + channel[$1] * channel[$1] } / 1600)
        XCTAssertEqual(rms, 0.35, accuracy: 0.05, "the tone survives")
    }

    func testUploadAudioEncodesTheKeyboardsFLAC() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
        buffer.frameLength = 32_000
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<32_000 { samples[index] = Float(sin(Double(index) * 0.1)) * 0.4 }
        let flacURL = FileManager.default.temporaryDirectory.appendingPathComponent("take-\(UUID().uuidString).flac")
        let m4aURL = flacURL.deletingPathExtension().appendingPathExtension("m4a")
        defer {
            try? FileManager.default.removeItem(at: flacURL)
            try? FileManager.default.removeItem(at: m4aURL)
        }
        do {
            let writer = try AVAudioFile(
                forWriting: flacURL,
                settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try writer.write(from: buffer)
        }

        try UploadAudio.encode(flacURL, to: m4aURL)

        let reader = try AVAudioFile(forReading: m4aURL)
        XCTAssertEqual(Double(reader.length) / reader.processingFormat.sampleRate, 2, accuracy: 0.1)
    }

    func testUploadAudioRefusesAnEmptyRecording() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try AVAudioFile(
                forWriting: url,
                settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16]
            )
        }
        XCTAssertThrowsError(try UploadAudio.encode(url, to: url.deletingPathExtension().appendingPathExtension("m4a")))
    }
}
#endif
