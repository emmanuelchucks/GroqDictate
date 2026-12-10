import Foundation
import GroqDictateCore

protocol AudioPreprocessor {
    func processRecording(wavURL: URL, compressedOutputURL: URL) -> URL
}

/// Turns a finished WAV part into the AAC M4A every surface stores and uploads
/// (`UploadAudio`). If encoding fails, the WAV stays and is sent as it is.
struct DefaultAudioPreprocessor: AudioPreprocessor {
    typealias Encode = (URL, URL) throws -> Void

    private let encode: Encode

    init(encode: @escaping Encode = UploadAudio.encode) {
        self.encode = encode
    }

    func processRecording(wavURL: URL, compressedOutputURL: URL) -> URL {
        let originalSize = fileSize(at: wavURL)
        do {
            try encode(wavURL, compressedOutputURL)
        } catch {
            try? FileManager.default.removeItem(at: compressedOutputURL)
            log(originalSize: originalSize, output: wavURL, failed: true)
            return wavURL
        }
        try? FileManager.default.removeItem(at: wavURL)
        log(originalSize: originalSize, output: compressedOutputURL, failed: false)
        return compressedOutputURL
    }

    private func fileSize(at url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    private func log(originalSize: Int, output: URL, failed: Bool) {
        AppLog.metric(
            "audio_preprocess",
            category: .audio,
            level: .debug,
            values: [
                "compression_failed": failed ? "true" : "false",
                "original_bytes": String(originalSize),
                "output_bytes": String(fileSize(at: output)),
                "output_format": output.pathExtension
            ]
        )
    }
}
