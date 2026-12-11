import Foundation

/// What became of Gemini's answer for one part (`docs/gemini.md`).
public enum GeminiOutcome: Equatable, Sendable {
    case kept
    /// More words than the voice under them could carry: text over silence.
    case tooDense
    /// Few words for a lot of voice: speech Gemini skipped.
    case tooSparse
    case failed(GroqError)

    public var diagnosticCode: String {
        switch self {
        case .kept: return "kept"
        case .tooDense: return "too_dense"
        case .tooSparse: return "too_sparse"
        case .failed(let error): return "failed:\(error.diagnosticCode)"
        }
    }

    /// Whether Gemini's text fits the voice `SpeechCheck` heard. On his 179
    /// bench parts his speech ran 0.8 to 4.2 words per second of voice, never
    /// more than 6 a second plus 2; a sentence Gemini invented had no voice
    /// under it, and every part it left empty had under 1.3 s.
    public static func judging(words: Int, voicedSeconds: Double) -> GeminiOutcome {
        let words = Double(words)
        if words > 0, voicedSeconds == 0 || words > 6 * voicedSeconds + 2 { return .tooDense }
        if voicedSeconds >= 1, words < 0.5 * voicedSeconds { return .tooSparse }
        return .kept
    }
}

public struct GeminiReport: Sendable {
    public let outcome: GeminiOutcome
    public let elapsedSeconds: TimeInterval
    public let words: Int?
    public let voicedSeconds: Double?
}

#if canImport(AVFoundation) && canImport(CoreML)
/// One recording (a part, or the keyboard's take) to text. With Groq: its
/// answer, then cleanup (`docs/transcript-cleanup.md`), which checks doubtful
/// stretches for voice and re-sends the voiced ones on their own. With Gemini
/// (`docs/gemini.md`): its answer if it fits the voice heard, else Groq's.
public enum PartTranscription {
    public typealias Transcribe = @Sendable (_ fileURL: URL, _ prompt: String) async throws -> GroqTranscript
    public typealias TranscribeWithGemini = @Sendable (_ fileURL: URL) async throws -> String

    /// The part's transcript and the cleaned text. A Gemini answer comes back
    /// as a transcript without segments, its text unchanged.
    public static func run(
        _ fileURL: URL,
        prompt: String = "",
        gemini: TranscribeWithGemini? = nil,
        transcribe: @escaping Transcribe,
        onGemini: (@Sendable (GeminiReport) -> Void)? = nil,
        onSpeechChecked: (@Sendable (_ elapsedSeconds: TimeInterval, _ voicedSeconds: [Double]?) -> Void)? = nil
    ) async throws -> (transcript: GroqTranscript, text: String) {
        if let gemini {
            let started = ProcessInfo.processInfo.systemUptime
            async let voice = SpeechCheck.voicedSeconds(in: fileURL)
            var outcome: GeminiOutcome
            var text = ""
            var voiced: Double?
            do {
                text = try await gemini(fileURL)
                voiced = await voice
                outcome = voiced.map { GeminiOutcome.judging(words: TranscriptCleanup.wordCount(text), voicedSeconds: $0) } ?? .kept
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                outcome = .failed((error as? GroqError) ?? .other(error.localizedDescription))
            }
            try Task.checkCancellation()
            onGemini?(GeminiReport(
                outcome: outcome,
                elapsedSeconds: ProcessInfo.processInfo.systemUptime - started,
                words: outcome.isFailure ? nil : TranscriptCleanup.wordCount(text),
                voicedSeconds: voiced
            ))
            if outcome == .kept {
                return (GroqTranscript(text: text, segments: [], duration: 0), text)
            }
        }
        return try await runGroq(fileURL, prompt: prompt, transcribe: transcribe, onSpeechChecked: onSpeechChecked)
    }

    private static func runGroq(
        _ fileURL: URL,
        prompt: String,
        transcribe: @escaping Transcribe,
        onSpeechChecked: (@Sendable (_ elapsedSeconds: TimeInterval, _ voicedSeconds: [Double]?) -> Void)?
    ) async throws -> (transcript: GroqTranscript, text: String) {
        let transcript = try await transcribe(fileURL, prompt)
        try Task.checkCancellation()
        let text = await TranscriptCleanup.cleaned(
            transcript,
            prompt: prompt,
            voicedSeconds: { ranges in
                let started = ProcessInfo.processInfo.systemUptime
                let voice = await SpeechCheck.voicedSeconds(in: ranges, fileURL: fileURL)
                onSpeechChecked?(ProcessInfo.processInfo.systemUptime - started, voice)
                return voice
            },
            retranscribe: { range in
                guard !Task.isCancelled, let clip = await AudioClip.m4a(from: fileURL, range: range) else { return nil }
                defer { try? FileManager.default.removeItem(at: clip) }
                return try? await transcribe(clip, "").text
            }
        )
        try Task.checkCancellation()
        return (transcript, text)
    }
}
#endif

private extension GeminiOutcome {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
