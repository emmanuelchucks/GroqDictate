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
#endif
