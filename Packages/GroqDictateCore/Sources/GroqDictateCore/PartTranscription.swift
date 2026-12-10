import Foundation

#if canImport(AVFoundation) && canImport(CoreML)
/// One recording (a part, or the keyboard's take) to text: Groq's answer, then
/// cleanup (`docs/transcript-cleanup.md`), which checks doubtful stretches for
/// voice and re-sends the voiced ones on their own.
public enum PartTranscription {
    public typealias Transcribe = @Sendable (_ fileURL: URL, _ prompt: String) async throws -> GroqTranscript

    /// Groq's transcript and the cleaned text.
    public static func run(
        _ fileURL: URL,
        prompt: String = "",
        transcribe: @escaping Transcribe,
        onSpeechChecked: (@Sendable (_ elapsedSeconds: TimeInterval, _ voicedSeconds: [Double]?) -> Void)? = nil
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
