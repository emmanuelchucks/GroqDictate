import Foundation
#if canImport(AVFoundation)
import AVFoundation

public enum AudioClip {
    /// A temporary M4A of one stretch of a recording, so that stretch can be
    /// sent to Groq on its own. The recording itself is never changed; the
    /// caller deletes the clip.
    public static func m4a(from fileURL: URL, range: ClosedRange<Double>) async -> URL? {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("groqdictate-clip-\(UUID().uuidString).m4a")
        // Precise timing scans VBR frames (FLAC, ADTS AAC) instead of estimating
        // byte offsets from average bitrate.
        let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
        else { return nil }
        export.outputURL = output
        export.outputFileType = .m4a
        export.timeRange = CMTimeRange(
            start: CMTime(seconds: range.lowerBound, preferredTimescale: 1000),
            end: CMTime(seconds: range.upperBound, preferredTimescale: 1000)
        )
        await export.export()
        guard export.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        return output
    }

    /// Rewraps a raw AAC (ADTS) take into an M4A container without re-encoding
    /// (passthrough). If `source` is already not `.aac`, copies it to `destination`.
    public static func rewrapToM4A(from source: URL, to destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)
        guard source.pathExtension.lowercased() == "aac" else {
            try FileManager.default.copyItem(at: source, to: destination)
            return
        }
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough)
        else { throw CocoaError(.fileReadCorruptFile) }
        export.outputURL = destination
        export.outputFileType = .m4a
        await export.export()
        guard export.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

/// What every surface uploads to Groq: 32 kbps AAC in an M4A at the recording's
/// own sample rate, as the iPhone app records. It is a quarter of FLAC's size,
/// and the wait after Stop is mostly the upload.
public enum UploadAudio {
    public static let bitRate = 32_000

    /// Every surface uploads 32 kbps AAC in an M4A: an ADTS take
    /// is rewrapped without re-encoding, an M4A goes as it is, and anything else
    /// is encoded. If encoding fails, the original goes up instead.
    static func prepared(_ fileURL: URL) async throws -> URL {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("groqdictate-upload-\(UUID().uuidString).m4a")
        switch fileURL.pathExtension.lowercased() {
        case "m4a", "mp4":
            return fileURL
        case "aac":
            do {
                try await AudioClip.rewrapToM4A(from: fileURL, to: output)
                return output
            } catch {
                throw GroqError.unreadableAudio
            }
        default:
            do {
                try encode(fileURL, to: output)
                return output
            } catch {
                try? FileManager.default.removeItem(at: output)
                return fileURL
            }
        }
    }

    public static func encode(_ source: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        do {
            try write(source, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func write(_ source: URL, to destination: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        guard input.length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderBitRateKey: bitRate,
        ]
        do {
            // AVAudioFile finishes the M4A only when it's released, without reporting failure.
            let output = try AVAudioFile(
                forWriting: destination,
                settings: settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
            while input.framePosition < input.length {
                try input.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                try output.write(from: buffer)
            }
        }
        // So a half-written file never replaces the recording it came from.
        guard try AVAudioFile(forReading: destination).length > 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
#endif
